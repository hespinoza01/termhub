import SwiftUI
import TermHubCore

/// Barra de título propia: pestañas junto a los botones de la ventana.
struct TitlebarTabs: View {
    @EnvironmentObject private var store: SessionStore

    /// Espacio reservado para cerrar/minimizar/maximizar.
    private let trafficLightsWidth: CGFloat = 78

    @State private var renaming: UUID?
    @State private var newTitle = ""

    var body: some View {
        HStack(spacing: 6) {
            Color.clear.frame(width: trafficLightsWidth)

            // Pestaña fija y compacta: solo ícono.
            TitlebarTab(title: nil, symbol: "square.grid.2x2", isSelected: store.selectedTab == .hosts) {
                store.selectedTab = .hosts
            }
            .help("Hosts (⌘1)")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(store.sessions) { session in
                        TitlebarTab(
                            title: session.displayTitle,
                            symbol: "terminal",
                            color: session.style.color?.swiftUIColor,
                            isSelected: store.selectedTab == .session(session.id),
                            onClose: { store.close(session.id) }
                        ) {
                            store.selectedTab = .session(session.id)
                        }
                        .contextMenu { tabMenu(session) }
                    }
                    if store.isLauncherOpen {
                        TitlebarTab(title: "Nueva pestaña", symbol: "plus.magnifyingglass",
                                    isSelected: store.selectedTab == .launcher,
                                    onClose: { store.closeLauncher() }) {
                            store.selectedTab = .launcher
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            Button { store.newTab() } label: {
                Image(systemName: "plus").frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.secondaryText)
            .help("Nueva pestaña (⌘T) · terminal local (⇧⌘T)")

            Spacer(minLength: 0)

            if case .session = store.selectedTab {
                Button { store.toggleExplorer() } label: {
                    Image(systemName: "sidebar.left").frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .foregroundStyle(store.isExplorerVisible ? Theme.accent : Theme.secondaryText)
                .help(store.isExplorerVisible ? "Ocultar archivos (⌘B)" : "Mostrar archivos (⌘B)")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(Theme.titlebar)
        // macOS 15: arrastrar la ventana desde el espacio libre de la barra.
        .gesture(WindowDragGesture())
        .allowsWindowActivationEvents(true)
        .alert("Renombrar pestaña", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Nombre", text: $newTitle)
            Button("Guardar") { if let renaming { store.setTitle(newTitle, of: renaming) } }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Vacío: vuelve al nombre original.")
        }
    }

    @ViewBuilder
    private func tabMenu(_ session: TerminalSession) -> some View {
        Button("Renombrar…") {
            newTitle = session.displayTitle
            renaming = session.id
        }
        Menu("Color") {
            Button("Sin color") { store.setColor(nil, of: session.id) }
            ForEach(TabColor.allCases, id: \.self) { color in
                Toggle(color.displayName, isOn: Binding(
                    get: { session.style.color == color },
                    set: { _ in store.setColor(color, of: session.id) }))
            }
        }
        Divider()
        Button("Cerrar pestaña") { store.close(session.id) }
    }
}

private struct TitlebarTab: View {
    let title: String?
    let symbol: String
    var color: Color?
    let isSelected: Bool
    var onClose: (() -> Void)?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).imageScale(.small).foregroundStyle(color ?? (isSelected ? .white : Theme.secondaryText))
            if let title {
                Text(title).lineLimit(1).frame(maxWidth: 160, alignment: .leading).fixedSize()
            }
            if let onClose {
                Button(action: onClose) { Image(systemName: "xmark").imageScale(.small) }
                    .buttonStyle(.plain)
                    .opacity(hovering || isSelected ? 1 : 0)
                    .help("Cerrar (⌘W)")
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(isSelected ? .white : Theme.secondaryText)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(color?.opacity(isSelected ? 0.45 : 0.2)
                    ?? (isSelected ? Theme.tabSelected : (hovering ? Theme.card : .clear)))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hovering = $0 }
    }
}

private extension TabColor {
    var swiftUIColor: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        }
    }
}
