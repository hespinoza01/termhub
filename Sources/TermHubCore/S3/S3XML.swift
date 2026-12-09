import Foundation

/// Un bucket de `ListBuckets`.
public struct S3Bucket: Equatable, Sendable {
    public let name: String
    public let created: Date?
}

/// Un objeto de un listado o de `HEAD`.
public struct S3Object: Equatable, Sendable {
    public let key: String
    public let size: Int64
    public let modified: Date?
    public let etag: String?

    public init(key: String, size: Int64, modified: Date?, etag: String?) {
        self.key = key
        self.size = size
        self.modified = modified
        self.etag = etag
    }
}

/// Una página de `ListObjectsV2`.
public struct S3ListPage: Equatable, Sendable {
    public let objects: [S3Object]
    /// Prefijos comunes (las "carpetas") cuando se lista con delimitador, con su `/` final.
    public let prefixes: [String]
    public let nextToken: String?
}

/// Un error de S3 (`<Error><Code>…</Code><Message>…</Message></Error>`).
public struct S3ErrorBody: Equatable, Sendable {
    public let code: String
    public let message: String
}

/// Árbol mínimo de un documento XML de S3 y la lectura de cada respuesta.
struct S3XML {
    final class Node {
        let name: String
        var text = ""
        var children: [Node] = []

        init(name: String) { self.name = name }

        func child(_ name: String) -> Node? { children.first { $0.name == name } }
        func all(_ name: String) -> [Node] { children.filter { $0.name == name } }
        func value(_ name: String) -> String? { child(name)?.text }
    }

    /// `nil` si no es XML válido.
    static func parse(_ data: Data) -> Node? {
        let delegate = TreeBuilder()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else { return nil }
        return root
    }

    static func buckets(_ data: Data) throws -> [S3Bucket] {
        let root = try document(data, "ListAllMyBucketsResult")
        return (root.child("Buckets")?.all("Bucket") ?? []).compactMap { node in
            guard let name = node.value("Name"), !name.isEmpty else { return nil }
            return S3Bucket(name: name, created: node.value("CreationDate").flatMap(date))
        }
    }

    static func listPage(_ data: Data) throws -> S3ListPage {
        let root = try document(data, "ListBucketResult")
        let objects = root.all("Contents").compactMap { node -> S3Object? in
            guard let key = node.value("Key") else { return nil }
            return S3Object(key: key, size: Int64(node.value("Size") ?? "") ?? 0,
                            modified: node.value("LastModified").flatMap(date), etag: node.value("ETag"))
        }
        let prefixes = root.all("CommonPrefixes").compactMap { $0.value("Prefix") }
        let truncated = root.value("IsTruncated") == "true"
        let token = root.value("NextContinuationToken").flatMap { $0.isEmpty ? nil : $0 }
        return S3ListPage(objects: objects, prefixes: prefixes, nextToken: truncated ? token : nil)
    }

    static func uploadId(_ data: Data) throws -> String {
        guard let id = try document(data, "InitiateMultipartUploadResult").value("UploadId"), !id.isEmpty else {
            throw FileSystemError.failed("S3 no devolvió el identificador de la subida.")
        }
        return id
    }

    /// `CopyObjectResult` o `CompleteMultipartUploadResult`: S3 puede responder 200 con un
    /// `<Error>` en el cuerpo, que hay que tratar como fallo.
    static func checkSuccess(_ data: Data, _ expected: String) throws {
        _ = try document(data, expected)
    }

    /// Las claves que no se pudieron borrar, con su error.
    static func deleteErrors(_ data: Data) throws -> [(key: String, error: S3ErrorBody)] {
        try document(data, "DeleteResult").all("Error").map { node in
            (node.value("Key") ?? "", S3ErrorBody(code: node.value("Code") ?? "", message: node.value("Message") ?? ""))
        }
    }

    static func error(_ data: Data) -> S3ErrorBody? {
        guard let root = parse(data), root.name == "Error" else { return nil }
        return S3ErrorBody(code: root.value("Code") ?? "", message: root.value("Message") ?? "")
    }

    private static func document(_ data: Data, _ expected: String) throws -> Node {
        guard let root = parse(data) else { throw FileSystemError.failed("Respuesta de S3 no válida.") }
        if root.name == "Error" {
            throw S3Client.failure(S3ErrorBody(code: root.value("Code") ?? "", message: root.value("Message") ?? ""),
                                   status: 200, path: nil)
        }
        guard root.name == expected else { throw FileSystemError.failed("Respuesta de S3 inesperada (\(root.name)).") }
        return root
    }

    static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            ?? (try? Date(text, strategy: .iso8601))
    }

    /// Texto para un elemento de un cuerpo XML que armamos (`Delete`, `CompleteMultipartUpload`).
    static func escape(_ text: String) -> String {
        var result = ""
        for character in text {
            switch character {
            case "&": result += "&amp;"
            case "<": result += "&lt;"
            case ">": result += "&gt;"
            case "\"": result += "&quot;"
            case "'": result += "&apos;"
            default: result.append(character)
            }
        }
        return result
    }

    private final class TreeBuilder: NSObject, XMLParserDelegate {
        var root: Node?
        private var stack: [Node] = []

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            let node = Node(name: name)
            stack.last?.children.append(node)
            if root == nil { root = node }
            stack.append(node)
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            stack.last?.text += string
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            stack.removeLast()
        }
    }
}
