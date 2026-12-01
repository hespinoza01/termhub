import SwiftUI

/// Pestaña fija "Hosts": menú lateral de secciones + contenido.
struct HomeView: View {
    @EnvironmentObject private var store: SessionStore

    var body: some View {
        HStack(spacing: 0) {
            HomeSidebar()
            Divider().overlay(Color.black.opacity(0.4))
            Group {
                switch store.section {
                case .hosts:
                    HostsView()
                case .knownHosts:
                    KnownHostsView()
                case .keychain:
                    KeychainView()
                case .portForwarding:
                    PortForwardingView(tunnels: store.tunnels)
                case .sftp:
                    SFTPView(sftp: store.sftp, s3: store.s3)
                case .s3:
                    S3View(s3: store.s3, sftp: store.sftp)
                default:
                    PlaceholderSection(section: store.section)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

private struct HomeSidebar: View {
    @EnvironmentObject private var store: SessionStore

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(HomeSection.allCases) { section in
                SidebarItem(section: section, isSelected: store.section == section) {
                    store.section = section
                }
            }
            Spacer()
        }
        .padding(10)
        .frame(width: 190)
        .background(Theme.sidebar)
    }
}

private struct SidebarItem: View {
    let section: HomeSection
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Label(section.rawValue, systemImage: section.symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isSelected ? .white : .white.opacity(0.8))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Theme.cardHover : (hovering ? Theme.card : .clear))
            )
            .contentShape(Rectangle())
            .onTapGesture(perform: action)
            .onHover { hovering = $0 }
    }
}

private struct PlaceholderSection: View {
    let section: HomeSection

    private var phase: String {
        switch section {
        case .keychain, .knownHosts: "fase 1"
        case .portForwarding: "fase 2"
        case .sftp: "fase 3"
        case .s3: "fase 4"
        case .logs: "fase 5"
        case .hosts: "una fase posterior"
        }
    }

    var body: some View {
        ContentUnavailableView(
            section.rawValue,
            systemImage: section.symbol,
            description: Text("Disponible en la \(phase).")
        )
    }
}
