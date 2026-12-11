import SwiftUI

/// Barra de título propia: pestañas junto a los botones de la ventana.
struct TitlebarTabs: View {
    @EnvironmentObject private var store: SessionStore

    /// Espacio reservado para cerrar/minimizar/maximizar.
    private let trafficLightsWidth: CGFloat = 78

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
                            title: session.title,
                            symbol: "terminal",
                            isSelected: store.selectedTab == .session(session.id),
                            onClose: { store.close(session.id) }
                        ) {
                            store.selectedTab = .session(session.id)
                        }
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
    }
}

private struct TitlebarTab: View {
    let title: String?
    let symbol: String
    let isSelected: Bool
    var onClose: (() -> Void)?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).imageScale(.small)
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
                .fill(isSelected ? Theme.tabSelected : (hovering ? Theme.card : .clear))
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .onHover { hovering = $0 }
    }
}
