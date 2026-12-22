import GhosttyTerminal
import SwiftUI
import TermHubCore
import UniformTypeIdentifiers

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
                    TerminalPane(session: session, isSelected: store.selectedTab == .session(session.id),
                                 showsExplorer: store.isExplorerVisible)
                }
                if store.selectedTab == .launcher {
                    NewTabView()
                }
            }
        }
        .background(Theme.window)
        .ignoresSafeArea(.container, edges: .top)
        .onChange(of: store.selectedTab) { _, tab in
            if tab == .hosts { store.focusSearch() }
        }
        // Conflictos de transferencias: desde la sección SFTP o desde el panel de una pestaña.
        .modifier(ConflictPresenter(sftp: store.sftp))
        .sheet(isPresented: $store.isClaudeSettingsOpen) { ClaudeSettingsView() }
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

private struct ConflictPresenter: ViewModifier {
    @ObservedObject var sftp: SFTPService

    func body(content: Content) -> some View {
        // Binding propio: si la hoja se cierra sin responder (Esc), SwiftUI pone `nil` y eso
        // se traduce en "saltar"; así la pregunta pendiente se responde y la cola sigue.
        content.sheet(item: Binding(get: { sftp.pendingConflict }, set: { value in
            if value == nil, sftp.pendingConflict != nil { sftp.resolveConflict(.init(choice: .skip, applyToAll: false)) }
        })) { pending in
            ConflictSheet(job: pending.job) { sftp.resolveConflict($0) }
        }
    }
}

private struct TerminalPane: View {
    let session: TerminalSession
    let isSelected: Bool
    let showsExplorer: Bool
    @AppStorage("explorerWidth") private var explorerWidth = 260.0
    @State private var isDropTarget = false

    var body: some View {
        HStack(spacing: 0) {
            if showsExplorer {
                FileExplorerView(model: session.explorer, isActive: isSelected)
                    .frame(width: explorerWidth)
                ResizeHandle(width: $explorerWidth)
            }
            terminal
            EditorSlot(model: session.explorer.editor)
        }
        .opacity(isSelected ? 1 : 0)
        .allowsHitTesting(isSelected)
        .onAppear { activate(isSelected) }
        .onChange(of: isSelected) { _, visible in activate(visible) }
    }

    private var terminal: some View {
        TerminalSurfaceView(context: session.terminal)
                .overlay {
                    if isDropTarget {
                        RoundedRectangle(cornerRadius: 4).stroke(Theme.accent, lineWidth: 2).allowsHitTesting(false)
                    }
                }
                // La vista de AppKit de libghostty no acepta drops: archivos de Finder o del
                // explorador se pegan como rutas escapadas, como en Ghostty.
                .onDrop(of: [.fileURL, .plainText], isTargeted: $isDropTarget, perform: drop)
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        let terminal = session.terminal
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        if !files.isEmpty {
            Task {
                var paths: [String] = []
                for provider in files {
                    if let url = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                       let fileURL = URL(dataRepresentation: url, relativeTo: nil) {
                        paths.append(fileURL.path)
                    }
                }
                if !paths.isEmpty { terminal.paste(text: ShellEscape.escape(paths: paths) + " ") }
            }
            return true
        }
        // Texto (rutas remotas del explorador, ya escapadas): se pega tal cual, salvo que
        // traiga saltos de línea u otros controles. Sin bracketed paste, un texto arrastrado
        // desde otra app con "\n" ejecutaría comandos al soltarlo.
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, !text.isEmpty,
                  !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return }
            Task { @MainActor in terminal.paste(text: text + " ") }
        }
        return true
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

/// Panel del editor a la derecha de la terminal, solo con un archivo abierto.
private struct EditorSlot: View {
    @ObservedObject var model: EditorModel
    @AppStorage("editorWidth") private var width = 520.0

    var body: some View {
        if model.isOpen {
            ResizeHandle(width: $width, growsToTheLeft: true, range: 280...1200)
            EditorPanel(model: model).frame(width: width)
        }
    }
}

/// Borde arrastrable entre un panel lateral y la terminal.
private struct ResizeHandle: View {
    @Binding var width: Double
    /// Panel a la derecha: arrastrar hacia la izquierda lo agranda.
    var growsToTheLeft = false
    var range: ClosedRange<Double> = 180...520
    @State private var start: Double?

    var body: some View {
        Rectangle()
            .fill(Color.black.opacity(0.4))
            .frame(width: 1)
            .overlay(Color.clear.frame(width: 7).contentShape(Rectangle()))
            // pointerStyle no deja el cursor atascado si la vista desaparece con el mouse encima.
            .pointerStyle(.columnResize)
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let base = start ?? width
                        start = base
                        let delta = growsToTheLeft ? -value.translation.width : value.translation.width
                        width = min(max(base + delta, range.lowerBound), range.upperBound)
                    }
                    .onEnded { _ in start = nil }
            )
    }
}
