import Foundation
import GRDB

/// Una línea del registro de actividad (sección Logs).
public struct ActivityEntry: Identifiable, Equatable, Sendable {
    public enum Category: String, CaseIterable, Sendable {
        case connection, transfer, tunnel, agent, files, git
    }

    public enum Level: String, CaseIterable, Comparable, Sendable {
        case info, warning, error

        public static func < (a: Level, b: Level) -> Bool {
            allCases.firstIndex(of: a)! < allCases.firstIndex(of: b)!
        }
    }

    public let id: Int64
    public let at: Date
    public let category: Category
    public let level: Level
    /// Host, cuenta o túnel al que se refiere.
    public let subject: String?
    public let message: String
    /// Error completo, ruta o comando; puede tener varias líneas.
    public let detail: String?

    public init(id: Int64, at: Date, category: Category, level: Level, subject: String?, message: String,
                detail: String?) {
        (self.id, self.at, self.category, self.level) = (id, at, category, level)
        (self.subject, self.message, self.detail) = (subject, message, detail)
    }
}

/// Qué entradas mostrar. Conjuntos vacíos = todas.
public struct ActivityFilter: Equatable, Sendable {
    public var categories: Set<ActivityEntry.Category>
    public var levels: Set<ActivityEntry.Level>
    /// Subcadena en el mensaje, el sujeto o el detalle, sin distinguir mayúsculas ni acentos.
    public var search: String

    public init(categories: Set<ActivityEntry.Category> = [], levels: Set<ActivityEntry.Level> = [], search: String = "") {
        (self.categories, self.levels, self.search) = (categories, levels, search)
    }
}

/// Registro de actividad sobre la tabla `activity_log`. Escribe fuera del hilo principal.
///
/// Quien registra no debe pasar secretos (contraseñas, llaves, tokens, URL firmadas) ni
/// contenido de archivos: rutas, nombres de host y mensajes de error sí. Igual se recorta
/// el largo de cada campo para que una salida enorme no infle la BD.
public struct ActivityLog: Sendable {
    public static let maxAge: TimeInterval = 30 * 86_400
    public static let maxRows = 20_000
    static let subjectLimit = 255
    static let messageLimit = 1_000
    static let detailLimit = 8_000

    let database: TermHubDatabase

    public init(database: TermHubDatabase) {
        self.database = database
    }

    public func append(_ category: ActivityEntry.Category, _ level: ActivityEntry.Level, subject: String? = nil,
                       message: String, detail: String? = nil, at date: Date = Date()) async throws {
        try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO activity_log (at, category, level, subject, message, detail) VALUES (?, ?, ?, ?, ?, ?)
                """, arguments: [TermHubDatabase.timestamp(date), category.rawValue, level.rawValue,
                                 subject.map { Self.clip(Self.oneLine(Self.redacted($0)), Self.subjectLimit) },
                                 Self.clip(Self.oneLine(Self.redacted(message)), Self.messageLimit),
                                 detail.map { Self.clip(Self.redacted($0), Self.detailLimit) }])
        }
    }

    /// Las más recientes primero.
    public func entries(_ filter: ActivityFilter = ActivityFilter(), limit: Int = 1_000) async throws -> [ActivityEntry] {
        var conditions: [String] = []
        var arguments: [(any DatabaseValueConvertible)?] = []
        if !filter.categories.isEmpty {
            conditions.append("category IN (\(Array(repeating: "?", count: filter.categories.count).joined(separator: ", ")))")
            arguments += filter.categories.map(\.rawValue).sorted().map { $0 }
        }
        if !filter.levels.isEmpty {
            conditions.append("level IN (\(Array(repeating: "?", count: filter.levels.count).joined(separator: ", ")))")
            arguments += filter.levels.map(\.rawValue).sorted().map { $0 }
        }
        let search = filter.search.trimmingCharacters(in: .whitespacesAndNewlines)
        if !search.isEmpty {
            let needle = TermHubDatabase.fold(search)
            conditions.append("(instr(th_fold(message), ?) > 0 OR instr(th_fold(subject), ?) > 0 OR instr(th_fold(detail), ?) > 0)")
            arguments += [needle, needle, needle]
        }
        arguments.append(max(0, limit))
        let whereClause = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        let sql = """
            SELECT id, at, category, level, subject, message, detail FROM activity_log
            \(whereClause) ORDER BY at DESC, id DESC LIMIT ?
            """
        let statementArguments = StatementArguments(arguments)
        return try await database.writer.read { db in
            try Row.fetchAll(db, sql: sql, arguments: statementArguments).compactMap { row -> ActivityEntry? in
                guard let category = ActivityEntry.Category(rawValue: row["category"]),
                      let level = ActivityEntry.Level(rawValue: row["level"]),
                      let at = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(row["at"])
                else { return nil }
                return ActivityEntry(id: row["id"], at: at, category: category, level: level, subject: row["subject"],
                                     message: row["message"], detail: row["detail"])
            }
        }
    }

    /// Borra lo de más de `maxAge` y, de lo que queda, todo menos las `maxRows` más nuevas.
    /// Devuelve cuántas filas borró.
    @discardableResult
    public func prune(now: Date = Date(), maxAge: TimeInterval = maxAge, maxRows: Int = maxRows) async throws -> Int {
        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM activity_log WHERE at < ?",
                           arguments: [TermHubDatabase.timestamp(now.addingTimeInterval(-maxAge))])
            var removed = db.changesCount
            try db.execute(sql: """
                DELETE FROM activity_log WHERE id IN (
                    SELECT id FROM activity_log ORDER BY at DESC, id DESC LIMIT -1 OFFSET ?)
                """, arguments: [max(0, maxRows)])
            removed += db.changesCount
            return removed
        }
    }

    public func clear() async throws {
        try await database.writer.write { db in try db.execute(sql: "DELETE FROM activity_log") }
    }

    // MARK: - Ayudas

    /// Red de seguridad para textos que vienen de otros programas (stderr de git o ssh):
    /// tapa el usuario y la contraseña de una URL (`https://user:token@host`) y las firmas
    /// y credenciales de una URL prefirmada de S3.
    static func redacted(_ text: String) -> String {
        var result = text
        for (pattern, template) in redactions {
            result = pattern.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                      withTemplate: template)
        }
        return result
    }

    private nonisolated(unsafe) static let redactions: [(NSRegularExpression, String)] = [
        (try! NSRegularExpression(pattern: #"([A-Za-z][A-Za-z0-9+.-]*://)[^/@\s]+@"#), "$1***@"),
        (try! NSRegularExpression(pattern: #"(?i)(X-Amz-(?:Signature|Credential|Security-Token)=)[^&\s]+"#), "$1***"),
    ]

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

    /// Mensaje y sujeto van en una línea: los saltos y controles pasan a espacios.
    static func oneLine(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            $0.properties.generalCategory == .control ? " " : $0
        })).trimmingCharacters(in: .whitespaces)
    }
}
