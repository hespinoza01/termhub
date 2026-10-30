import Foundation

/// Sistema operativo del host, solo para el ícono de la tarjeta.
public enum HostOS: String, Codable, CaseIterable, Sendable {
    case ubuntu, debian, centos, redhat, alpine, linux, windows, macos
}

public struct HostGroup: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String

    public init(id: UUID = UUID(), name: String) {
        self.id = id
        self.name = name
    }
}

public struct HostMetadata: Codable, Hashable, Sendable {
    public var groupID: UUID?
    public var os: HostOS?

    public init(groupID: UUID? = nil, os: HostOS? = nil) {
        self.groupID = groupID
        self.os = os
    }
}

/// Metadatos propios de TermHub que `ssh_config` no tiene. Nunca guarda secretos.
/// La llave de `hosts` es el alias de `~/.ssh/config`.
public struct Library: Codable, Equatable, Sendable {
    public var groups: [HostGroup] = []
    public var hosts: [String: HostMetadata] = [:]

    public init(groups: [HostGroup] = [], hosts: [String: HostMetadata] = [:]) {
        self.groups = groups
        self.hosts = hosts
    }

    public func metadata(for alias: String) -> HostMetadata {
        hosts[alias] ?? HostMetadata()
    }

    public func hostCount(in group: HostGroup, among aliases: [String]) -> Int {
        aliases.filter { hosts[$0]?.groupID == group.id }.count
    }

    /// Borra un grupo y desasigna sus hosts.
    public mutating func removeGroup(_ id: UUID) {
        groups.removeAll { $0.id == id }
        for (alias, meta) in hosts where meta.groupID == id {
            hosts[alias]?.groupID = nil
        }
    }

    public static func load(from url: URL) throws -> Library {
        guard FileManager.default.fileExists(atPath: url.path) else { return Library() }
        return try JSONDecoder().decode(Library.self, from: Data(contentsOf: url))
    }

    /// Como `load`, pero un JSON ilegible se aparta como `<nombre>.corrupt-<fecha>`
    /// y se devuelve una biblioteca vacía, para que el siguiente guardado no lo pise.
    /// Lanza si no se puede leer ni apartar: en ese caso no hay que escribir.
    public static func loadOrQuarantine(from url: URL, now: Date = Date()) throws -> (library: Library, quarantinedTo: URL?) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (Library(), nil) }
        let data = try Data(contentsOf: url)
        do {
            return (try JSONDecoder().decode(Library.self, from: data), nil)
        } catch {
            return (Library(), try quarantine(url, now: now))
        }
    }

    /// Aparta un archivo ilegible como `<nombre>.corrupt-<fecha>[-N]` y devuelve el destino.
    public static func quarantine(_ url: URL, now: Date = Date()) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: now).replacingOccurrences(of: ":", with: "-")
        let base = "\(url.lastPathComponent).corrupt-\(stamp)"
        var target = url.deletingLastPathComponent().appendingPathComponent(base)
        // Dos cuarentenas en el mismo segundo no deben chocar.
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = url.deletingLastPathComponent().appendingPathComponent("\(base)-\(suffix)")
            suffix += 1
        }
        try FileManager.default.moveItem(at: url, to: target)
        return target
    }

    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}
