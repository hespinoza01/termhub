import CryptoKit
import Foundation

/// Cliente S3 mínimo sobre URLSession (AWS, Cloudflare R2, DigitalOcean Spaces y
/// compatibles). Solo HTTPS. Los errores salen como `FileSystemError` con la ruta
/// `/<bucket>/<clave>`, nunca con las llaves.
public final class S3Client: Sendable {
    /// Tamaño de cada parte de una subida multipart (S3 pide al menos 5 MB salvo la última).
    public static let partSize = 16 * 1024 * 1024
    /// Máximo de partes que acepta S3.
    static let maxParts = 10_000

    /// `host` o `host:puerto`.
    let host: String
    let pathStyle: Bool
    let signer: S3Signer
    let session: URLSession

    /// Sin caché ni cookies: cada respuesta llega tal cual del servidor.
    public static let defaultSession = URLSession(configuration: .ephemeral)

    public init(endpoint: URL, region: String, pathStyle: Bool, key: S3AccessKey,
                session: URLSession = S3Client.defaultSession) throws {
        guard endpoint.scheme?.lowercased() == "https" else {
            throw FileSystemError.failed("El endpoint de S3 debe usar https.")
        }
        guard let host = endpoint.host(percentEncoded: false), !host.isEmpty, endpoint.user == nil,
              endpoint.query == nil, ["", "/"].contains(endpoint.path(percentEncoded: true)) else {
            throw FileSystemError.failed("Endpoint de S3 no válido: usa solo https://host[:puerto].")
        }
        // El puerto por defecto no va en el `Host` que manda CFNetwork: tampoco en la firma.
        let port = endpoint.port.flatMap { $0 == 443 ? nil : $0 }
        self.host = port.map { "\(host.lowercased()):\($0)" } ?? host.lowercased()
        self.pathStyle = pathStyle
        self.signer = S3Signer(key: key, region: region.isEmpty ? "us-east-1" : region)
        self.session = session
    }

    // MARK: - Buckets y listados

    public func listBuckets() async throws -> [S3Bucket] {
        let (data, _) = try await send("GET", bucket: nil, key: nil)
        return try S3XML.buckets(data)
    }

    /// Una página. Con `delimiter` "/" las subcarpetas llegan en `prefixes`.
    public func listObjects(bucket: String, prefix: String, delimiter: String?, token: String? = nil,
                            maxKeys: Int = 1000) async throws -> S3ListPage {
        var query = [("list-type", "2"), ("max-keys", String(maxKeys))]
        if !prefix.isEmpty { query.append(("prefix", prefix)) }
        if let delimiter { query.append(("delimiter", delimiter)) }
        if let token { query.append(("continuation-token", token)) }
        let (data, _) = try await send("GET", bucket: bucket, key: nil, query: query)
        return try S3XML.listPage(data)
    }

    /// Todas las páginas hasta `limit` objetos + prefijos; `truncated` si había más.
    public func listAll(bucket: String, prefix: String, delimiter: String?,
                        limit: Int = .max) async throws -> (objects: [S3Object], prefixes: [String], truncated: Bool) {
        var objects: [S3Object] = [], prefixes: [String] = []
        var token: String?
        repeat {
            try Task.checkCancellation()
            let page = try await listObjects(bucket: bucket, prefix: prefix, delimiter: delimiter, token: token)
            objects += page.objects
            prefixes += page.prefixes
            if objects.count + prefixes.count > limit {
                let keep = max(0, limit - prefixes.count)
                return (Array(objects.prefix(keep)), Array(prefixes.prefix(limit)), true)
            }
            token = page.nextToken
        } while token != nil
        return (objects, prefixes, false)
    }

    // MARK: - Objetos

    /// `nil` si no existe.
    public func head(bucket: String, key: String) async throws -> S3Object? {
        do {
            let (_, response) = try await send("HEAD", bucket: bucket, key: key)
            let size = Int64(response.value(forHTTPHeaderField: "Content-Length") ?? "") ?? 0
            let modified = response.value(forHTTPHeaderField: "Last-Modified").flatMap(Self.httpDate)
            return S3Object(key: key, size: size, modified: modified, etag: response.value(forHTTPHeaderField: "ETag"))
        } catch FileSystemError.notFound {
            return nil
        }
    }

    /// Objeto completo en memoria (para el editor; quien llama acota el tamaño antes).
    public func getData(bucket: String, key: String) async throws -> Data {
        try await send("GET", bucket: bucket, key: key, headers: Self.identity).0
    }

    /// Descarga por trozos: `chunk` recibe los datos en orden; `progress`, los bytes de cada uno.
    public func download(bucket: String, key: String, progress: @Sendable (Int64) -> Void = { _ in },
                         chunk: (Data) async throws -> Void) async throws {
        let request = urlRequest("GET", bucket: bucket, key: key, query: [], headers: Self.identity, body: nil)
        let path = Self.displayPath(bucket, key)
        let (bytes, response) = try await perform { try await self.session.bytes(for: request) }
        guard let http = response as? HTTPURLResponse else { throw FileSystemError.failed("Respuesta de S3 no válida.") }
        var buffer = Data()
        let bufferSize = 256 * 1024
        buffer.reserveCapacity(bufferSize)
        if !(200..<300).contains(http.statusCode) {
            // El cuerpo de un error es corto: se lee acotado para sacar el código.
            for try await byte in bytes where buffer.count < 64 * 1024 { buffer.append(byte) }
            throw Self.failure(S3XML.error(buffer), status: http.statusCode, path: path)
        }
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count >= bufferSize {
                    try await chunk(buffer)
                    progress(Int64(buffer.count))
                    buffer.removeAll(keepingCapacity: true)
                }
            }
        } catch let error as URLError {
            throw Self.translate(error)
        }
        if !buffer.isEmpty {
            try await chunk(buffer)
            progress(Int64(buffer.count))
        }
    }

    /// Descarga a un archivo local (que se crea o se trunca).
    public func download(bucket: String, key: String, to file: URL,
                         progress: @Sendable (Int64) -> Void = { _ in }) async throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else {
            throw FileSystemError.failed("No se pudo crear \(file.path).")
        }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try await download(bucket: bucket, key: key, progress: progress) { try handle.write(contentsOf: $0) }
    }

    /// Un `PUT` simple. Con `ifNoneMatch` falla con `alreadyExists` si la clave ya existe
    /// (en proveedores que lo soportan).
    public func put(bucket: String, key: String, data: Data, ifNoneMatch: Bool = false) async throws {
        var headers: [String: String] = [:]
        if ifNoneMatch { headers["If-None-Match"] = "*" }
        _ = try await send("PUT", bucket: bucket, key: key, headers: headers, body: data)
    }

    /// Sube lo que entregue `read` (hasta `n` bytes por llamada; vacío = fin). Si cabe en
    /// una parte va en un `PUT`; si no, multipart de `partSize`. Si algo falla o se cancela,
    /// la subida multipart se aborta: S3 no conserva partes sueltas ni un objeto a medias.
    public func upload(bucket: String, key: String, progress: @Sendable (Int64) -> Void = { _ in },
                       read: (Int) async throws -> Data) async throws {
        let first = try await fill(Self.partSize, read)
        if first.count < Self.partSize {
            try await put(bucket: bucket, key: key, data: first)
            progress(Int64(first.count))
            return
        }
        let uploadId = try S3XML.uploadId(try await send("POST", bucket: bucket, key: key,
                                                         query: [("uploads", "")]).0)
        do {
            var parts: [(Int, String)] = []
            var part = first
            while !part.isEmpty {
                try Task.checkCancellation()
                let number = parts.count + 1
                guard number <= Self.maxParts else { throw FileSystemError.failed("El archivo es demasiado grande para S3.") }
                let (_, response) = try await send("PUT", bucket: bucket, key: key,
                                                   query: [("partNumber", String(number)), ("uploadId", uploadId)],
                                                   body: part)
                guard let etag = response.value(forHTTPHeaderField: "ETag") else {
                    throw FileSystemError.failed("S3 no devolvió el ETag de la parte \(number).")
                }
                parts.append((number, etag))
                progress(Int64(part.count))
                part = try await fill(Self.partSize, read)
            }
            try Task.checkCancellation()
            let body = "<CompleteMultipartUpload>" + parts.map {
                "<Part><PartNumber>\($0.0)</PartNumber><ETag>\(S3XML.escape($0.1))</ETag></Part>"
            }.joined() + "</CompleteMultipartUpload>"
            let (data, _) = try await send("POST", bucket: bucket, key: key, query: [("uploadId", uploadId)],
                                           body: Data(body.utf8))
            try S3XML.checkSuccess(data, "CompleteMultipartUploadResult")
        } catch {
            // Tarea aparte: la actual puede estar cancelada y URLSession no correría el abort.
            await Task.detached { [self] in
                _ = try? await send("DELETE", bucket: bucket, key: key, query: [("uploadId", uploadId)])
            }.value
            throw error
        }
    }

    /// Sube un archivo local.
    public func upload(bucket: String, key: String, from file: URL,
                       progress: @Sendable (Int64) -> Void = { _ in }) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try await upload(bucket: bucket, key: key, progress: progress) { try handle.read(upToCount: $0) ?? Data() }
    }

    /// Copia dentro del servidor (hasta 5 GB, límite de S3 para una copia simple).
    public func copy(bucket: String, key: String, from sourceBucket: String, sourceKey: String) async throws {
        let source = "/" + sourceBucket + "/" + S3Signer.encode(sourceKey, keepSlash: true)
        let (data, _) = try await send("PUT", bucket: bucket, key: key, headers: ["x-amz-copy-source": source],
                                       displayPath: Self.displayPath(sourceBucket, sourceKey))
        try S3XML.checkSuccess(data, "CopyObjectResult")
    }

    public func delete(bucket: String, key: String) async throws {
        _ = try await send("DELETE", bucket: bucket, key: key)
    }

    /// Borra en lotes de 1000. Falla con el primer error que reporte S3.
    public func deleteObjects(bucket: String, keys: [String]) async throws {
        var start = 0
        while start < keys.count {
            try Task.checkCancellation()
            let batch = keys[start..<min(start + 1000, keys.count)]
            start += batch.count
            let body = Data(("<Delete><Quiet>true</Quiet>" + batch.map {
                "<Object><Key>\(S3XML.escape($0))</Key></Object>"
            }.joined() + "</Delete>").utf8)
            let md5 = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
            let (data, _) = try await send("POST", bucket: bucket, key: nil, query: [("delete", "")],
                                           headers: ["Content-MD5": md5, "Content-Type": "application/xml"], body: body)
            if let failed = try S3XML.deleteErrors(data).first {
                throw Self.failure(failed.error, status: 200, path: Self.displayPath(bucket, failed.key))
            }
        }
    }

    /// Enlace firmado para descargar sin credenciales durante `expires` segundos (máx. 7 días).
    public func presignedURL(bucket: String, key: String, expires: Int, date: Date = Date()) -> URL {
        let (host, path) = location(bucket: bucket, key: key)
        return signer.presign(S3Signer.Request(method: "GET", host: host, path: path), expires: expires, date: date)
    }

    // MARK: - Peticiones

    /// Los bytes tal cual están guardados: sin esto URLSession descomprime los objetos con
    /// `Content-Encoding: gzip` y cambian el contenido y el tamaño.
    static let identity = ["Accept-Encoding": "identity"]

    /// Host y ruta. Virtual-host (`bucket.host/clave`) salvo con `pathStyle` o si el nombre
    /// no sirve como subdominio (con puntos rompería el certificado).
    func location(bucket: String?, key: String?) -> (host: String, path: String) {
        guard let bucket else { return (host, "/") }
        let dnsSafe = bucket.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "-" } && bucket.allSatisfy(\.isASCII)
        if pathStyle || !dnsSafe {
            return (host, "/" + bucket + (key.map { "/" + $0 } ?? ""))
        }
        return (bucket + "." + host, "/" + (key ?? ""))
    }

    func urlRequest(_ method: String, bucket: String?, key: String?, query: [(String, String)],
                    headers: [String: String], body: Data?) -> URLRequest {
        let (host, path) = location(bucket: bucket, key: key)
        let request = S3Signer.Request(method: method, host: host, path: path, query: query, headers: headers)
        let hash = body.map(S3Signer.sha256Hex) ?? S3Signer.emptyPayloadHash
        var result = URLRequest(url: request.url)
        result.httpMethod = method
        result.httpBody = body
        for (name, value) in signer.sign(request, payloadHash: hash) {
            result.setValue(value, forHTTPHeaderField: name)
        }
        return result
    }

    @discardableResult
    func send(_ method: String, bucket: String?, key: String?, query: [(String, String)] = [],
              headers: [String: String] = [:], body: Data? = nil,
              displayPath: String? = nil) async throws -> (Data, HTTPURLResponse) {
        let request = urlRequest(method, bucket: bucket, key: key, query: query, headers: headers, body: body)
        let (data, response) = try await perform { try await self.session.data(for: request) }
        guard let http = response as? HTTPURLResponse else { throw FileSystemError.failed("Respuesta de S3 no válida.") }
        guard (200..<300).contains(http.statusCode) else {
            let path = displayPath ?? bucket.map { Self.displayPath($0, key ?? "") } ?? "/"
            throw Self.failure(S3XML.error(data), status: http.statusCode, path: path)
        }
        return (data, http)
    }

    private func perform<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError {
            throw Self.translate(error)
        }
    }

    /// Junta lecturas hasta tener `count` bytes o llegar al fin.
    private func fill(_ count: Int, _ read: (Int) async throws -> Data) async throws -> Data {
        var data = Data()
        while data.count < count {
            try Task.checkCancellation()
            let piece = try await read(count - data.count)
            if piece.isEmpty { break }
            data.append(piece)
        }
        return data
    }

    // MARK: - Errores

    static func displayPath(_ bucket: String, _ key: String) -> String {
        "/" + bucket + (key.isEmpty ? "" : "/" + key)
    }

    static func translate(_ error: URLError) -> Error {
        if error.code == .cancelled { return CancellationError() }
        return FileSystemError.failed("No se pudo conectar con S3: \(error.localizedDescription)")
    }

    static func failure(_ body: S3ErrorBody?, status: Int, path: String?) -> FileSystemError {
        let code = body?.code ?? ""
        let detail = body.map { $0.message.isEmpty ? $0.code : "\($0.code): \($0.message)" } ?? "HTTP \(status)"
        switch code {
        case "NoSuchKey", "NoSuchBucket", "NoSuchUpload": return .notFound(path ?? "/")
        case "PreconditionFailed": return .alreadyExists(path ?? "/")
        case "AccessDenied", "SignatureDoesNotMatch", "InvalidAccessKeyId", "AllAccessDisabled":
            return .failed("S3 rechazó el acceso (\(detail)). Revisa las llaves y sus permisos.")
        default: break
        }
        switch status {
        case 404: return .notFound(path ?? "/")
        case 412: return .alreadyExists(path ?? "/")
        case 401, 403: return .failed("S3 rechazó el acceso (\(detail)). Revisa las llaves y sus permisos.")
        default: return .failed("S3 respondió con un error (\(detail)).")
        }
    }

    /// Fecha de `Last-Modified` (RFC 7231, siempre GMT).
    static func httpDate(_ text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }
}
