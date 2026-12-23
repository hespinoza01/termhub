import Foundation

/// Un proyecto del servidor donde se abre Claude Code. Puede tener varias sesiones de tmux.
public struct ClaudeProject: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var directory: String
    /// Números de las sesiones creadas; la 1 usa el nombre de tmux sin sufijo.
    public var sessions: [Int]
    /// Último número usado; no baja al quitar sesiones (la de tmux sigue viva en el servidor).
    private var lastNumber: Int?

    public init(id: UUID = UUID(), name: String, directory: String, sessions: [Int] = [1]) {
        self.id = id
        self.name = name
        self.directory = directory
        self.sessions = sessions
    }

    /// Ajustes globales (servidor, conexión, comando) con el directorio de este proyecto.
    public func config(from base: ClaudeRemoteConfig) -> ClaudeRemoteConfig {
        var config = base
        config.directory = directory
        return config
    }

    /// Si ya hubo sesiones con este nombre de tmux (pueden seguir vivas en el servidor, quizá
    /// en otra carpeta), empieza en el número siguiente en vez de engancharse a ellas.
    public mutating func start(after number: Int) {
        guard number > 0 else { return }
        sessions = [number + 1]
        lastNumber = number + 1
    }

    public func hasSameFolder(as other: ClaudeProject) -> Bool {
        Self.folder(directory) == Self.folder(other.directory)
    }

    /// Carpeta sin barras de más, para comparar «/a/api/» con «/a/api».
    private static func folder(_ path: String) -> String {
        path == "~" ? "" : path.split(separator: "/").joined(separator: "/")
    }

    /// La «Sesión general» de los ajustes usa la misma sesión de tmux pero otra carpeta:
    /// abrir una acabaría trabajando en la carpeta de la otra.
    public func clashesWithGeneralSession(_ base: ClaudeRemoteConfig) -> Bool {
        tmuxName(1, base: base) == base.effectiveSessionName
            && Self.folder(directory) != Self.folder(base.directory)
    }

    /// Nombre de tmux de la sesión `number`. El «_» no sale nunca del nombre de una carpeta,
    /// así que la sesión 2 de «api» no choca con la carpeta «api-2».
    public func tmuxName(_ number: Int, base: ClaudeRemoteConfig) -> String {
        let name = config(from: base).effectiveSessionName
        return number <= 1 ? name : "\(name)_\(number)"
    }

    public var nextSessionNumber: Int { max(lastNumber ?? 0, sessions.max() ?? 0) + 1 }

    @discardableResult
    public mutating func addSession() -> Int {
        let number = nextSessionNumber
        sessions.append(number)
        lastNumber = number
        return number
    }

    public mutating func removeSession(_ number: Int) {
        lastNumber = nextSessionNumber - 1
        sessions.removeAll { $0 == number }
    }

    /// Por qué no se puede guardar, o `nil`. Dos proyectos con la misma carpeta final
    /// compartirían las sesiones de tmux.
    public func problem(among others: [ClaudeProject], base: ClaudeRemoteConfig) -> String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "Ponle un nombre al proyecto." }
        if !ClaudeRemoteConfig.isValidDirectory(directory) { return ClaudeRemoteConfig.Issue.badDirectory.message }
        let session = tmuxName(1, base: base)
        if let other = others.first(where: { $0.id != id && $0.tmuxName(1, base: base) == session }) {
            return "«\(other.name)» ya usa la sesión tmux \(session): cambia de carpeta."
        }
        if clashesWithGeneralSession(base) {
            return "La sesión general de los ajustes ya usa la sesión tmux \(session) en otra carpeta."
        }
        return nil
    }

    public static let countersKey = "claudeSessionCounters"
    public static let defaultsKey = "claudeProjects"

    public static func load(from defaults: UserDefaults = .standard) -> [ClaudeProject] {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([Self].self, from: $0) } ?? []
    }

    public static func save(_ projects: [ClaudeProject], to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(projects) { defaults.set(data, forKey: defaultsKey) }
    }
}

/// Nombre y color que el usuario le puso a una pestaña. El color es un valor de `TabColor`.
public struct TabStyle: Codable, Equatable, Sendable {
    public var title: String?
    public var color: TabColor?

    public init(title: String? = nil, color: TabColor? = nil) {
        self.title = title
        self.color = color
    }

    public var isEmpty: Bool { title == nil && color == nil }

    public static let defaultsKey = "tabStyles"

    public static func load(from defaults: UserDefaults = .standard) -> [String: TabStyle] {
        defaults.data(forKey: defaultsKey).flatMap { try? JSONDecoder().decode([String: Self].self, from: $0) } ?? [:]
    }

    public static func save(_ styles: [String: TabStyle], to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(styles) { defaults.set(data, forKey: defaultsKey) }
    }
}

public enum TabColor: String, Codable, CaseIterable, Sendable {
    case red, orange, yellow, green, blue, purple, pink

    public var displayName: String {
        switch self {
        case .red: "Rojo"
        case .orange: "Naranja"
        case .yellow: "Amarillo"
        case .green: "Verde"
        case .blue: "Azul"
        case .purple: "Morado"
        case .pink: "Rosa"
        }
    }
}
