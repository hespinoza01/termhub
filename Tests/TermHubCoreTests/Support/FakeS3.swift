import CryptoKit
import Foundation
@testable import TermHubCore

/// Servidor S3 en memoria para las pruebas, atendido por un `URLProtocol`. Cada instancia
/// tiene su propio host (`fake-<id>.test`) y acepta path-style y virtual-host.
final class FakeS3: @unchecked Sendable {
    struct Object {
        var data: Data
        var modified: Date
    }

    let host = "fake-\(UUID().uuidString.prefix(8).lowercased()).test"
    let key = S3AccessKey(id: "AKIDPRUEBA", secret: "secreto-de-prueba")

    private let lock = NSLock()
    private var buckets: [String: [String: Object]] = [:]
    private var uploads: [String: (bucket: String, key: String, parts: [Int: Data])] = [:]
    private var _partsReceived = 0
    private var _requests: [String] = []
    /// Responde 500 al subir esta parte.
    var failPart: Int? {
        get { lock.withLock { _failPart } }
        set { lock.withLock { _failPart = newValue } }
    }
    private var _failPart: Int?
    /// Responde 403 a todo.
    var denyAll: Bool {
        get { lock.withLock { _denyAll } }
        set { lock.withLock { _denyAll = newValue } }
    }
    private var _denyAll = false
    /// Responde 501 a `If-None-Match`, como algunos compatibles.
    var rejectConditionalPut = false

    private static let registryLock = NSLock()
    nonisolated(unsafe) private static var registry: [String: FakeS3] = [:]

    init(buckets names: [String] = []) {
        for name in names { buckets[name] = [:] }
        Self.registryLock.withLock { Self.registry[host] = self }
    }

    deinit {
        Self.registryLock.withLock { _ = Self.registry.removeValue(forKey: host) }
    }

    static func server(for host: String?) -> FakeS3? {
        guard let host else { return nil }
        return registryLock.withLock {
            registry[host] ?? registry.first { host.hasSuffix("." + $0.key) }?.value
        }
    }

    var endpoint: URL { URL(string: "https://\(host)")! }

    lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeS3Protocol.self]
        return URLSession(configuration: configuration)
    }()

    func client(pathStyle: Bool = true, key: S3AccessKey? = nil) throws -> S3Client {
        try S3Client(endpoint: endpoint, region: "us-east-1", pathStyle: pathStyle, key: key ?? self.key,
                     session: session)
    }

    // MARK: - Estado para las pruebas

    func put(_ bucket: String, _ key: String, _ data: Data) {
        lock.withLock { buckets[bucket, default: [:]][key] = Object(data: data, modified: Date()) }
    }

    func object(_ bucket: String, _ key: String) -> Data? {
        lock.withLock { buckets[bucket]?[key]?.data }
    }

    func keys(_ bucket: String) -> [String] {
        lock.withLock { (buckets[bucket] ?? [:]).keys.sorted() }
    }

    var pendingUploads: Int { lock.withLock { uploads.count } }
    var partsReceived: Int { lock.withLock { _partsReceived } }
    var requests: [String] { lock.withLock { _requests } }

    // MARK: - Atención de peticiones

    struct Response {
        var status: Int
        var headers: [String: String] = [:]
        var body = Data()
    }

    func handle(_ request: URLRequest, body: Data) -> Response {
        lock.withLock { handleLocked(request, body: body) }
    }

    private func handleLocked(_ request: URLRequest, body: Data) -> Response {
        guard let url = request.url, let requestHost = url.host(percentEncoded: false) else { return error(400, "BadRequest") }
        let method = request.httpMethod ?? "GET"
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var query: [String: String] = [:]
        for item in items { query[item.name] = item.value ?? "" }

        // Autorización: la llave correcta y el hash del cuerpo que se envió.
        guard !_denyAll else { return error(403, "AccessDenied", "Access Denied") }
        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        guard auth.contains("Credential=\(key.id)/") else { return error(403, "InvalidAccessKeyId") }
        guard request.value(forHTTPHeaderField: "x-amz-content-sha256") == S3Signer.sha256Hex(body) else {
            return error(400, "XAmzContentSHA256Mismatch")
        }

        // Bucket y clave según el estilo de dirección.
        var path = url.path(percentEncoded: false)
        var bucket: String?
        if requestHost != host {
            bucket = String(requestHost.dropLast(host.count + 1))
        } else if path != "/" {
            path.removeFirst()
            let slash = path.firstIndex(of: "/")
            bucket = String(path[..<(slash ?? path.endIndex)])
            path = slash.map { String(path[$0...]) } ?? "/"
        }
        let key = path.hasPrefix("/") ? String(path.dropFirst()) : path
        _requests.append("\(method) \(bucket ?? "-") \(key)")

        guard let bucket else {
            let list = buckets.keys.sorted().map { "<Bucket><Name>\($0)</Name><CreationDate>2024-01-02T03:04:05.000Z</CreationDate></Bucket>" }
            return xml("<ListAllMyBucketsResult><Buckets>\(list.joined())</Buckets></ListAllMyBucketsResult>")
        }
        guard buckets[bucket] != nil else { return error(404, "NoSuchBucket") }

        switch method {
        case "GET" where key.isEmpty:
            return list(bucket, query)
        case "GET", "HEAD":
            guard let object = buckets[bucket]?[key] else { return method == "HEAD" ? Response(status: 404) : error(404, "NoSuchKey") }
            var response = Response(status: 200, headers: [
                "Content-Length": String(object.data.count), "ETag": etag(object.data),
                "Last-Modified": "Wed, 21 Oct 2015 07:28:00 GMT",
            ])
            if method == "GET" { response.body = object.data }
            return response
        case "PUT":
            if let source = request.value(forHTTPHeaderField: "x-amz-copy-source") {
                let parts = source.dropFirst().split(separator: "/", maxSplits: 1).map(String.init)
                guard parts.count == 2, let sourceKey = parts[1].removingPercentEncoding,
                      let object = buckets[parts[0]]?[sourceKey] else { return error(404, "NoSuchKey") }
                buckets[bucket]?[key] = Object(data: object.data, modified: Date())
                return xml("<CopyObjectResult><ETag>\(etag(object.data))</ETag></CopyObjectResult>")
            }
            if let number = query["partNumber"].flatMap(Int.init), let id = query["uploadId"] {
                guard uploads[id] != nil else { return error(404, "NoSuchUpload") }
                if _failPart == number { return error(500, "InternalError", "falla simulada") }
                uploads[id]?.parts[number] = body
                _partsReceived += 1
                return Response(status: 200, headers: ["ETag": etag(body)])
            }
            if request.value(forHTTPHeaderField: "If-None-Match") == "*" {
                if rejectConditionalPut { return error(501, "NotImplemented") }
                if buckets[bucket]?[key] != nil { return error(412, "PreconditionFailed") }
            }
            buckets[bucket]?[key] = Object(data: body, modified: Date())
            return Response(status: 200, headers: ["ETag": etag(body)])
        case "POST" where query["uploads"] != nil:
            let id = UUID().uuidString
            uploads[id] = (bucket, key, [:])
            return xml("<InitiateMultipartUploadResult><UploadId>\(id)</UploadId></InitiateMultipartUploadResult>")
        case "POST" where query["uploadId"] != nil:
            guard let id = query["uploadId"], let upload = uploads.removeValue(forKey: id),
                  let root = S3XML.parse(body) else { return error(404, "NoSuchUpload") }
            var data = Data()
            for part in root.all("Part") {
                guard let number = part.value("PartNumber").flatMap(Int.init), let chunk = upload.parts[number],
                      part.value("ETag") == etag(chunk) else { return error(400, "InvalidPart") }
                data.append(chunk)
            }
            buckets[bucket]?[key] = Object(data: data, modified: Date())
            return xml("<CompleteMultipartUploadResult><Key>\(S3XML.escape(key))</Key></CompleteMultipartUploadResult>")
        case "POST" where query["delete"] != nil:
            let md5 = Data(Insecure.MD5.hash(data: body)).base64EncodedString()
            guard request.value(forHTTPHeaderField: "Content-MD5") == md5, let root = S3XML.parse(body) else {
                return error(400, "InvalidDigest")
            }
            let objects = root.all("Object")
            guard objects.count <= 1000 else { return error(400, "MalformedXML") }
            for object in objects { buckets[bucket]?[object.value("Key") ?? ""] = nil }
            return xml("<DeleteResult></DeleteResult>")
        case "DELETE" where query["uploadId"] != nil:
            uploads[query["uploadId"]!] = nil
            return Response(status: 204)
        case "DELETE":
            buckets[bucket]?[key] = nil
            return Response(status: 204)
        default:
            return error(405, "MethodNotAllowed")
        }
    }

    private func list(_ bucket: String, _ query: [String: String]) -> Response {
        let prefix = query["prefix"] ?? ""
        let delimiter = query["delimiter"]
        let maxKeys = Int(query["max-keys"] ?? "") ?? 1000
        // Entradas en orden: objetos y prefijos comunes mezclados, como en S3.
        var entries: [(name: String, isPrefix: Bool)] = []
        var seen = Set<String>()
        for key in (buckets[bucket] ?? [:]).keys.sorted() where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count)
            if let delimiter, let range = rest.range(of: delimiter) {
                let common = prefix + rest[..<range.upperBound]
                if seen.insert(common).inserted { entries.append((common, true)) }
            } else {
                entries.append((key, false))
            }
        }
        let start = Int(query["continuation-token"] ?? "") ?? 0
        let page = entries.dropFirst(start).prefix(maxKeys)
        let end = start + page.count
        var xml = "<ListBucketResult><IsTruncated>\(end < entries.count)</IsTruncated>"
        if end < entries.count { xml += "<NextContinuationToken>\(end)</NextContinuationToken>" }
        for entry in page {
            if entry.isPrefix {
                xml += "<CommonPrefixes><Prefix>\(S3XML.escape(entry.name))</Prefix></CommonPrefixes>"
            } else if let object = buckets[bucket]?[entry.name] {
                xml += "<Contents><Key>\(S3XML.escape(entry.name))</Key><LastModified>2024-05-06T07:08:09.000Z</LastModified>"
                    + "<ETag>\(etag(object.data))</ETag><Size>\(object.data.count)</Size></Contents>"
            }
        }
        return self.xml(xml + "</ListBucketResult>")
    }

    private func etag(_ data: Data) -> String {
        "\"" + Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
    }

    private func xml(_ text: String) -> Response {
        Response(status: 200, headers: ["Content-Type": "application/xml"], body: Data(text.utf8))
    }

    private func error(_ status: Int, _ code: String, _ message: String = "") -> Response {
        Response(status: status, headers: ["Content-Type": "application/xml"],
                 body: Data("<Error><Code>\(code)</Code><Message>\(message)</Message></Error>".utf8))
    }
}

final class FakeS3Protocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        FakeS3.server(for: request.url?.host(percentEncoded: false)) != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let server = FakeS3.server(for: request.url?.host(percentEncoded: false)) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let response = server.handle(request, body: Self.body(of: request))
        let http = HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1",
                                   headerFields: response.headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        if !response.body.isEmpty { client?.urlProtocol(self, didLoad: response.body) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    /// URLSession entrega el cuerpo como stream al `URLProtocol`.
    private static func body(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}
