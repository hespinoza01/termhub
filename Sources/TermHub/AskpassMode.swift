import AppKit
import Foundation
import TermHubCore

/// TermHub corriendo como `SSH_ASKPASS` de una pestaña: ssh lo lanza con el prompt
/// como único argumento y lee la respuesta de stdout (código ≠ 0 = cancelado).
///
/// Es el mismo binario que la app para que el ítem del Keychain lo lea quien lo
/// guardó: con un binario aparte macOS pediría permiso en cada conexión.
@MainActor
enum AskpassMode {
    /// ssh no pone variables propias al lanzar el askpass: lo que distingue este modo
    /// es la que SessionStore deja solo en el entorno de las pestañas con contraseña.
    /// Además, ssh lo llama con exactamente un argumento (el prompt) y a través de
    /// `SSH_ASKPASS`: un hijo de ssh que herede el entorno (`LocalCommand`) y lance
    /// TermHub de otra forma abre la app normal.
    static var isRequested: Bool {
        let environment = ProcessInfo.processInfo.environment
        guard environment[Askpass.hostVariable] != nil, CommandLine.arguments.count == 2,
              let askpass = environment["SSH_ASKPASS"], let executable = Bundle.main.executableURL else { return false }
        return URL(fileURLWithPath: askpass).resolvingSymlinksInPath() == executable.resolvingSymlinksInPath()
    }

    static func run() -> Never {
        let environment = ProcessInfo.processInfo.environment
        let prompt = CommandLine.arguments.dropFirst().first ?? ""
        let alias = environment[Askpass.hostVariable] ?? ""
        let hostName = environment[Askpass.hostNameVariable] ?? ""
        let user = environment[Askpass.userVariable]
        let kind = environment[Askpass.kindVariable].flatMap(Askpass.Kind.init(rawValue:))

        if kind == nil, Askpass.isStoredPasswordPrompt(prompt, user: user, hostName: hostName),
           Askpass.consumeStoredPasswordAttempt(parent: getppid(), directory: FileManager.default.temporaryDirectory),
           // La escrita en "Probar conexión" antes de guardar; si no, la del Keychain.
           let password = environment[ConnectionTest.secretVariable] ?? (try? KeychainStore().password(for: alias)) {
            answer(password)
        }

        // "Probar conexión": nada de diálogos, solo la contraseña de arriba.
        if environment[ConnectionTest.noUIVariable] != nil { exit(1) }
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApp.finishLaunching()
        NSApp.activate()
        // Confirmaciones y lo demás nunca se contestan solos: el texto lo puede poner el servidor.
        switch kind {
        case .confirm:
            // Solo cuenta el código de salida; stdout se ignora.
            exit(confirm(prompt, alias: alias) ? 0 : 1)
        case .notice:
            notify(prompt, alias: alias)
            exit(0)
        case nil:
            break
        }
        switch Askpass.classify(prompt) {
        case .confirmation:
            answer(confirm(prompt, alias: alias) ? "yes" : "no")
        case .password, .other:
            guard let text = askSecret(prompt, alias: alias) else { exit(1) }
            answer(text)
        }
    }

    private static func answer(_ text: String) -> Never {
        FileHandle.standardOutput.write(Data((text + "\n").utf8))
        exit(0)
    }

    private static func confirm(_ prompt: String, alias: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "ssh pregunta (\(alias))"
        alert.informativeText = prompt
        alert.addButton(withTitle: "No")
        alert.addButton(withTitle: "Sí")
        return alert.runModal() == .alertSecondButtonReturn
    }

    private static func notify(_ prompt: String, alias: String) {
        let alert = NSAlert()
        alert.messageText = "ssh (\(alias))"
        alert.informativeText = prompt
        alert.addButton(withTitle: "Aceptar")
        alert.runModal()
    }

    /// Contraseña rechazada, passphrase u OTP: lo escribe el usuario y no se guarda.
    private static func askSecret(_ prompt: String, alias: String) -> String? {
        let alert = NSAlert()
        alert.messageText = "ssh pide un dato (\(alias))"
        alert.informativeText = prompt
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: "Aceptar")
        alert.addButton(withTitle: "Cancelar")
        alert.window.initialFirstResponder = field
        return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
    }
}
