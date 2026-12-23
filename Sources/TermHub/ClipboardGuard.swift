import AppKit
import GhosttyTerminal

/// Servidores cuyas sesiones de Claude pueden escribir el portapapeles sin preguntar.
/// La lectura (OSC 52) siempre pregunta.
enum ClipboardTrust {
    private static let key = "clipboardTrustedHosts"
    private static var hosts: [String] { UserDefaults.standard.stringArray(forKey: key) ?? [] }

    static func isTrusted(_ host: String) -> Bool { hosts.contains(host) }

    static func set(_ trusted: Bool, for host: String) {
        UserDefaults.standard.set(hosts.filter { $0 != host } + (trusted ? [host] : []), forKey: key)
    }
}

/// Decide lo que Ghostty no decide solo sobre el portapapeles de una pestaña: un
/// programa que lo lee o escribe por OSC 52 (`clipboard-write = ask`) y un pegado
/// que la protección de pegado marcó como peligroso. Sin esto, la librería aprueba
/// cualquier pegado marcado sin preguntar.
@MainActor
final class ClipboardGuard {
    private let tabTitle: String
    /// "Permitir siempre en esta pestaña" para OSC 52 (p. ej. copiar desde vim/tmux remoto).
    private var allowsWrites = false
    /// En las pestañas de Claude, el alias del servidor: «Permitir siempre» se recuerda para él.
    var trustedHost: String?
    /// Un alert a la vez: el runloop modal sigue atendiendo la terminal, y una salida
    /// que repite OSC 52 apilaría alerts. Lo que llegue mientras tanto se rechaza.
    private var isAsking = false

    init(tabTitle: String) {
        self.tabTitle = tabTitle
    }

    func handle(_ request: TerminalClipboardConfirmationRequest) {
        if request.kind == .osc52Write, allowsWrites || trustedHost.map(ClipboardTrust.isTrusted) == true {
            request.respond(allow: true)
            return
        }
        guard !isAsking else {
            request.respond(allow: false)
            return
        }
        isAsking = true
        // Llega dentro del callback de Ghostty: el modal va en la siguiente vuelta del runloop.
        Task { @MainActor in self.ask(request) }
    }

    private func ask(_ request: TerminalClipboardConfirmationRequest) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch request.kind {
        case .paste:
            alert.messageText = "¿Pegar este texto en \(tabTitle)?"
            alert.informativeText = "Tiene saltos de línea o caracteres de control: podría ejecutar comandos al pegarse."
            alert.addButton(withTitle: "Cancelar")
            alert.addButton(withTitle: "Pegar")
        case .osc52Write:
            alert.messageText = "Un programa en \(tabTitle) quiere reemplazar tu portapapeles"
            alert.informativeText = "Lo pidió la salida de la terminal (OSC 52), por ejemplo un vim o tmux remoto."
            alert.addButton(withTitle: "Rechazar")
            alert.addButton(withTitle: "Permitir")
            alert.addButton(withTitle: trustedHost.map { "Permitir siempre en Claude Code (\($0))" }
                ?? "Permitir siempre en esta pestaña")
        case .osc52Read:
            alert.messageText = "Un programa en \(tabTitle) quiere leer tu portapapeles"
            alert.informativeText = "Lo pidió la salida de la terminal (OSC 52). Recibiría este contenido:"
            alert.addButton(withTitle: "Rechazar")
            alert.addButton(withTitle: "Permitir")
        }
        alert.accessoryView = preview(request.contents)
        let response = alert.runModal()
        isAsking = false
        if response == .alertThirdButtonReturn {
            allowsWrites = true
            if let trustedHost { ClipboardTrust.set(true, for: trustedHost) }
        }
        request.respond(allow: response != .alertFirstButtonReturn)
    }

    /// Contenido con los caracteres de control visibles (␛[201~ y similares no se ven en texto plano).
    private func preview(_ contents: String) -> NSView {
        let visible = String(String.UnicodeScalarView(contents.unicodeScalars.prefix(2000).map { scalar in
            switch scalar.value {
            case 0x0A: scalar
            case 0x00..<0x20: Unicode.Scalar(0x2400 + scalar.value)!
            case 0x7F: "\u{2421}"
            // C1 (p. ej. CSI de 8 bits): sin símbolo propio, se marca como reemplazo.
            case 0x80..<0xA0: "\u{FFFD}"
            default: scalar
            }
        }))
        let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
        text.string = visible + (contents.unicodeScalars.count > 2000 ? "\n…" : "")
        text.isEditable = false
        text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        let scroll = NSScrollView(frame: text.frame)
        scroll.documentView = text
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        return scroll
    }
}
