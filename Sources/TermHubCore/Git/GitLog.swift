import Foundation

public struct GitCommit: Equatable, Sendable, Identifiable {
    public let hash: String
    public let parents: [String]
    public let author: String
    public let date: Date
    /// Decoraciones (`HEAD -> main`, `origin/main`, `tag: v1`).
    public let refs: [String]
    public let subject: String

    public var id: String { hash }
    public var shortHash: String { String(hash.prefix(7)) }
}

public enum GitLog {
    /// Campos separados por 0x1F; con `-z`, commits separados por NUL.
    public static let format = "--format=%H%x1f%P%x1f%an%x1f%at%x1f%D%x1f%s"

    public static func parse(_ data: Data) -> [GitCommit] {
        data.split(separator: 0).compactMap { record in
            let text = String(decoding: record, as: UTF8.self).trimmingCharacters(in: .newlines)
            let fields = text.split(separator: "\u{1F}", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 6, !fields[0].isEmpty else { return nil }
            return GitCommit(hash: fields[0],
                             parents: fields[1].split(separator: " ").map(String.init),
                             author: fields[2],
                             date: Date(timeIntervalSince1970: TimeInterval(fields[3]) ?? 0),
                             refs: fields[4].isEmpty ? [] : fields[4].components(separatedBy: ", "),
                             subject: fields[5])
        }
    }
}

/// Una fila del grafo: el nodo del commit en `column`, las líneas que llegan a él desde
/// arriba (`incoming`), las que salen hacia sus padres abajo (`outgoing`) y las que solo
/// pasan de largo (`passing`). Columnas en unidades de carril.
public struct GitGraphRow: Equatable, Sendable {
    public let column: Int
    public let incoming: [Int]
    public let outgoing: [Int]
    public let passing: [Int]
    public let width: Int
}

public enum GitGraph {
    /// Carriles para dibujar el historial (orden topológico, como lo da `git log --topo-order`).
    public static func rows(_ commits: [GitCommit]) -> [GitGraphRow] {
        var lanes: [String?] = []
        var rows: [GitGraphRow] = []
        rows.reserveCapacity(commits.count)
        for commit in commits {
            let incoming = lanes.indices.filter { lanes[$0] == commit.hash }
            let column = incoming.first ?? lanes.firstIndex(where: { $0 == nil }) ?? lanes.count
            if column == lanes.count { lanes.append(nil) }
            let passing = lanes.indices.filter { lanes[$0] != nil && lanes[$0] != commit.hash }
            for lane in incoming { lanes[lane] = nil }

            var outgoing: [Int] = []
            for (offset, parent) in commit.parents.enumerated() {
                if let existing = lanes.firstIndex(where: { $0 == parent }) {
                    // Otra rama ya espera a este padre: se une a su carril.
                    outgoing.append(existing)
                } else if offset == 0 {
                    lanes[column] = parent
                    outgoing.append(column)
                } else {
                    let free = lanes.firstIndex(where: { $0 == nil }) ?? lanes.count
                    if free == lanes.count { lanes.append(nil) }
                    lanes[free] = parent
                    outgoing.append(free)
                }
            }
            while let last = lanes.last, last == nil { lanes.removeLast() }
            let width = max([column, lanes.count - 1].max() ?? 0, (outgoing + passing + incoming).max() ?? 0) + 1
            rows.append(GitGraphRow(column: column, incoming: incoming, outgoing: outgoing, passing: passing, width: width))
        }
        return rows
    }
}
