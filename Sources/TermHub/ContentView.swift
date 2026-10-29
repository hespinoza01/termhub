import GhosttyTerminal
import SwiftUI

/// Raíz: barra de pestañas + contenido. Las terminales viven siempre montadas aquí
/// con identidad estable, para que cambiar de pestaña nunca mate ni relance `ssh`.
struct ContentView: View {
    @EnvironmentObject private var store: SessionStore

    var body: some View {
        VStack(spacing: 0) {
            TitlebarTabs()
            ZStack {
                HomeView()
                    .opacity(store.selectedTab == .hosts ? 1 : 0)
                    .allowsHitTesting(store.selectedTab == .hosts)
                ForEach(store.sessions) { session in
                    TerminalPane(session: session, isSelected: store.selectedTab == .session(session.id))
                }
            }
        }
        .background(Theme.window)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: store.selectedTab) { _, tab in
            if tab == .hosts { store.focusSearch() }
        }
        .alert("TermHub", isPresented: Binding(
            get: { store.lastError != nil },
            set: { if !$0 { store.lastError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(store.lastError ?? "")
        }
    }
}

private struct TerminalPane: View {
    let session: TerminalSession
    let isSelected: Bool

    var body: some View {
        TerminalSurfaceView(context: session.terminal)
            .opacity(isSelected ? 1 : 0)
            .allowsHitTesting(isSelected)
            .onAppear { activate(isSelected) }
            .onChange(of: isSelected) { _, visible in activate(visible) }
    }

    private func activate(_ visible: Bool) {
        session.terminal.isSurfaceVisible = visible
        guard visible else {
            // Una terminal oculta no puede seguir recibiendo teclas: lo escrito en otra
            // pestaña terminaría ejecutándose en el servidor remoto sin verse.
            if let view = session.terminal.attachedPlatformView,
               let window = view.window, window.firstResponder === view {
                window.makeFirstResponder(nil)
            }
            return
        }
        // La vista de AppKit se adjunta después del primer layout.
        DispatchQueue.main.async {
            _ = session.terminal.attachedPlatformView?.acquireProgrammaticFocus()
        }
    }
}
