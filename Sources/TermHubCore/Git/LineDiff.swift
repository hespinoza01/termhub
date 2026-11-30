import Foundation

public struct DiffLine: Equatable, Sendable {
    public enum Kind: Sendable { case context, added, removed }
    public let kind: Kind
    public let oldNumber: Int?
    public let newNumber: Int?
    public let text: String
}

public struct DiffHunk: Equatable, Sendable {
    public let oldStart: Int
    public let newStart: Int
    public let lines: [DiffLine]
}

public enum DiffResult: Equatable, Sendable {
    case text([DiffHunk])
    /// Bytes idénticos (puede cambiar solo el modo del archivo).
    case identical
    /// Mismas líneas, distintos finales (CRLF ↔ LF o el salto del final).
    case lineEndingsOnly
    case binary
    case tooLarge
}

/// Diff de líneas en formato unificado (hunks con contexto), para mostrar cambios de git.
public enum LineDiff {
    public static let sizeLimit = TextDocument.sizeLimit

    public static func unified(old: Data, new: Data, context: Int = 3) -> DiffResult {
        if old.count > sizeLimit || new.count > sizeLimit { return .tooLarge }
        if isBinary(old) || isBinary(new) { return .binary }
        let oldLines = lines(old), newLines = lines(new)
        if oldLines == newLines { return old == new ? .identical : .lineEndingsOnly }
        return .text(hunks(diff(oldLines, newLines), context: context))
    }

    static func isBinary(_ data: Data) -> Bool {
        data.prefix(8192).contains(0)
    }

    /// UTF-8 o, si no lo es, Latin-1 (igual que el editor). Sin el último salto de línea.
    static func lines(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) ?? ""
        // `components` y no `split`: en Swift "\r\n" es un solo Character y no se partiría.
        var result = text.components(separatedBy: "\n").map { line in
            line.hasSuffix("\r") ? String(line.dropLast()) : line
        }
        if result.last == "" { result.removeLast() }
        return result
    }

    /// Todas las líneas en orden, con números de línea viejos y nuevos.
    static func diff(_ old: [String], _ new: [String]) -> [DiffLine] {
        let difference = new.difference(from: old)
        var removed = Set<Int>(), inserted = Set<Int>()
        for change in difference {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var result: [DiffLine] = []
        result.reserveCapacity(old.count + inserted.count)
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removed.contains(i) {
                result.append(DiffLine(kind: .removed, oldNumber: i + 1, newNumber: nil, text: old[i]))
                i += 1
            } else if j < new.count, inserted.contains(j) {
                result.append(DiffLine(kind: .added, oldNumber: nil, newNumber: j + 1, text: new[j]))
                j += 1
            } else if i < old.count, j < new.count {
                result.append(DiffLine(kind: .context, oldNumber: i + 1, newNumber: j + 1, text: new[j]))
                i += 1
                j += 1
            } else {
                break
            }
        }
        return result
    }

    /// Agrupa los cambios con `context` líneas alrededor; cambios cercanos van en el mismo hunk.
    static func hunks(_ lines: [DiffLine], context: Int) -> [DiffHunk] {
        let changed = lines.indices.filter { lines[$0].kind != .context }
        guard !changed.isEmpty else { return [] }
        var ranges: [ClosedRange<Int>] = []
        for index in changed {
            let range = max(0, index - context)...min(lines.count - 1, index + context)
            if let last = ranges.last, range.lowerBound <= last.upperBound + 1 {
                ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                ranges.append(range)
            }
        }
        return ranges.map { range in
            let slice = Array(lines[range])
            // Inicio = primer número de cada lado presente en el hunk (o el anterior, si no hay).
            let oldStart = slice.first(where: { $0.oldNumber != nil })?.oldNumber
                ?? (lines[..<range.lowerBound].last(where: { $0.oldNumber != nil })?.oldNumber).map { $0 + 1 } ?? 1
            let newStart = slice.first(where: { $0.newNumber != nil })?.newNumber
                ?? (lines[..<range.lowerBound].last(where: { $0.newNumber != nil })?.newNumber).map { $0 + 1 } ?? 1
            return DiffHunk(oldStart: oldStart, newStart: newStart, lines: slice)
        }
    }
}
