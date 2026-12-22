import AppKit
import SwiftUI

/// Punto de entrada: el mismo binario es la app o el askpass de ssh (ver `AskpassMode`).
@main
enum Entry {
    @MainActor static func main() {
        if AskpassMode.isRequested { AskpassMode.run() }
        TermHubApp.main()
    }
}

struct TermHubApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = SessionStore()

    var body: some Scene {
        // Una sola ventana: cada TerminalViewState solo puede montarse en una vista.
        Window("TermHub", id: "main") {
            ContentView()
                .environmentObject(store)
                .frame(minWidth: 960, minHeight: 600)
                .preferredColorScheme(.dark)
                .onAppear {
                    appDelegate.store = store
                    store.openStartupTerminal()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Nueva pestaña") { store.newTab() }
                    .keyboardShortcut("t", modifiers: .command)
                Button("Nueva terminal local") { store.newLocalTab() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                Button("Claude Code en el servidor") { store.openClaude() }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("Ajustes de Claude Code…") { store.isClaudeSettingsOpen = true }
            }
            CommandGroup(replacing: .saveItem) {
                Button("Guardar archivo") { store.currentSession?.explorer.editor.save() }
                    .keyboardShortcut("s", modifiers: .command)
                Button("Cerrar pestaña") { store.closeCurrent() }
                    .keyboardShortcut("w", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button(store.isExplorerVisible ? "Ocultar archivos" : "Mostrar archivos") { store.toggleExplorer() }
                    .keyboardShortcut("b", modifiers: .command)
            }
            CommandMenu("Pestañas") {
                Button("Pestaña anterior") { store.selectAdjacentTab(-1) }
                    .keyboardShortcut("[", modifiers: [.command, .shift])
                Button("Pestaña siguiente") { store.selectAdjacentTab(1) }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Pestaña anterior") { store.selectAdjacentTab(-1) }
                    .keyboardShortcut(.tab, modifiers: [.control, .shift])
                Button("Pestaña siguiente") { store.selectAdjacentTab(1) }
                    .keyboardShortcut(.tab, modifiers: .control)
                Divider()
                ForEach(1...9, id: \.self) { number in
                    Button("Ir a pestaña \(number)") { store.selectTab(at: number - 1) }
                        .keyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command)
                }
            }
        }
    }
}

/// Lanzado con `swift run` no hay bundle .app: forzamos política regular para
/// que la ventana tome foco y reciba teclado.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: SessionStore?
    /// Ya se confirmó la salida desde el botón rojo: no volver a preguntar.
    private var quitConfirmed = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        // La ventana de SwiftUI aparece después; se engancha su botón rojo cuando toma foco.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated { self?.interceptCloseButton(of: window) }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Cierra el socket del agente para que `~/.termhub/agent.sock` no quede huérfano.
    func applicationWillTerminate(_ notification: Notification) {
        // Los túneles no sobreviven a la app.
        store?.tunnels.stopAll()
        store?.sftp.closeAll()
        store?.agent.stop()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitConfirmed || store?.confirmQuit() != false { return .terminateNow }
        return .terminateCancel
    }

    /// Cerrar la única ventana sale de la app: el botón rojo pide la misma
    /// confirmación que Cmd+Q en vez de cerrar las sesiones sin avisar.
    private func interceptCloseButton(of window: NSWindow) {
        guard let button = window.standardWindowButton(.closeButton), button.action != #selector(closeClicked) else { return }
        button.target = self
        button.action = #selector(closeClicked)
    }

    @objc private func closeClicked() {
        guard store?.confirmQuit() != false else { return }
        quitConfirmed = true
        NSApp.terminate(nil)
    }
}
