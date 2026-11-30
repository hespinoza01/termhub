import Foundation

/// Un archivo con cambios según `git status --porcelain=v2`.
public struct GitFileChange: Equatable, Sendable, Identifiable {
    /// Ruta relativa a la raíz del repo.
    public let path: String
    /// Ruta anterior de un renombrado o copia.
    public let originalPath: String?
    /// Estado en el índice (X) y en el árbol de trabajo (Y); `.` = sin cambios.
    public let index: Character
    public let worktree: Character
    public let isUntracked: Bool
    public let isConflicted: Bool

    public init(path: String, originalPath: String? = nil, index: Character = ".", worktree: Character = ".",
                isUntracked: Bool = false, isConflicted: Bool = false) {
        self.path = path
        self.originalPath = originalPath
        self.index = index
        self.worktree = worktree
        self.isUntracked = isUntracked
        self.isConflicted = isConflicted
    }

    public var id: String { path }
    public var isStaged: Bool { !isUntracked && !isConflicted && index != "." }
    public var isModifiedInWorktree: Bool { isUntracked || (!isConflicted && worktree != ".") }
    public var name: String { FilePaths.components(path).last ?? path }
    public var folder: String {
        let parts = FilePaths.components(path)
        return parts.dropLast().joined(separator: "/")
    }

    /// Letra a mostrar: la del índice para la sección "preparados", la del árbol si no.
    public func letter(staged: Bool) -> Character {
        if isConflicted { return "!" }
        if isUntracked { return "U" }
        return staged ? index : worktree
    }
}

public struct GitStatus: Equatable, Sendable {
    /// Rama actual; `nil` si HEAD está desacoplado.
    public var branch: String?
    /// Commit de HEAD; `nil` en un repo sin commits.
    public var head: String?
    public var upstream: String?
    public var ahead = 0
    public var behind = 0
    public var files: [GitFileChange] = []

    public init() {}

    public var conflicts: [GitFileChange] { files.filter(\.isConflicted) }
    public var staged: [GitFileChange] { files.filter(\.isStaged) }
    public var unstaged: [GitFileChange] { files.filter(\.isModifiedInWorktree) }
    /// Archivos distintos con algún cambio (lo que cuenta el badge).
    public var changeCount: Int { files.count }

    /// Parsea la salida de `git status --porcelain=v2 --branch -z`. Registros que no se
    /// entienden se omiten.
    public static func parse(_ data: Data) -> GitStatus {
        var status = GitStatus()
        let records = data.split(separator: 0, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            guard let kind = record.first else { continue }
            switch kind {
            case "#":
                parseHeader(record, into: &status)
            case "1":
                let fields = record.split(separator: " ", maxSplits: 8, omittingEmptySubsequences: false)
                guard fields.count == 9, let xy = xy(fields[1]) else { continue }
                status.files.append(GitFileChange(path: String(fields[8]), index: xy.0, worktree: xy.1))
            case "2":
                let fields = record.split(separator: " ", maxSplits: 9, omittingEmptySubsequences: false)
                // El origen del renombrado va en el registro siguiente.
                let original = index < records.count ? records[index] : nil
                index += 1
                guard fields.count == 10, let xy = xy(fields[1]) else { continue }
                status.files.append(GitFileChange(path: String(fields[9]), originalPath: original,
                                                  index: xy.0, worktree: xy.1))
            case "u":
                let fields = record.split(separator: " ", maxSplits: 10, omittingEmptySubsequences: false)
                guard fields.count == 11, let xy = xy(fields[1]) else { continue }
                status.files.append(GitFileChange(path: String(fields[10]), index: xy.0, worktree: xy.1,
                                                  isConflicted: true))
            case "?":
                let path = String(record.dropFirst(2))
                guard !path.isEmpty else { continue }
                status.files.append(GitFileChange(path: path, index: "?", worktree: "?", isUntracked: true))
            default:
                continue
            }
        }
        return status
    }

    private static func xy(_ field: Substring) -> (Character, Character)? {
        guard field.count == 2 else { return nil }
        return (field.first!, field.last!)
    }

    private static func parseHeader(_ record: String, into status: inout GitStatus) {
        let parts = record.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count == 3 else { return }
        switch parts[1] {
        case "branch.oid": status.head = parts[2] == "(initial)" ? nil : parts[2]
        case "branch.head": status.branch = parts[2] == "(detached)" ? nil : parts[2]
        case "branch.upstream": status.upstream = parts[2]
        case "branch.ab":
            let counts = parts[2].split(separator: " ")
            if counts.count == 2 {
                status.ahead = Int(counts[0].dropFirst()) ?? 0
                status.behind = Int(counts[1].dropFirst()) ?? 0
            }
        default: break
        }
    }
}
