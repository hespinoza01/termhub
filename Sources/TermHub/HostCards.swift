import AppKit
import SwiftUI
import TermHubCore

/// De dónde sale un host de la lista.
enum HostSource {
    /// Solo en la base de datos de TermHub.
    case termhub
    /// Solo en `~/.ssh/config`: TermHub lo lee pero no lo edita.
    case sshConfig
    /// Importado: está en `~/.ssh/config` y en TermHub; mandan los valores de TermHub.
    case both

    init(inTermHub: Bool, inConfig: Bool) {
        self = inTermHub ? (inConfig ? .both : .termhub) : .sshConfig
    }

    var symbol: String {
        switch self {
        case .termhub: "cylinder.split.1x2.fill"
        case .sshConfig: "doc.text.fill"
        case .both: "arrow.triangle.merge"
        }
    }

    var tint: Color {
        switch self {
        case .termhub, .both: Theme.accent
        case .sshConfig: Theme.secondaryText
        }
    }

    var help: String {
        switch self {
        case .termhub: "Registrado en TermHub"
        case .sshConfig: "Leído de ~/.ssh/config (clic derecho → Importar a TermHub para editarlo)"
        case .both: "Importado: está en ~/.ssh/config y en TermHub; mandan los valores de TermHub"
        }
    }
}

struct HostCard: View {
    let host: SSHHost
    let os: HostOS?
    let isSelected: Bool
    let source: HostSource
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            OSIconTile(os: os)
            VStack(alignment: .leading, spacing: 2) {
                Text(host.alias)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
                Text("ssh, \(host.user ?? "usuario por defecto")")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? Theme.cardHover : Theme.card))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Theme.accent, lineWidth: isSelected ? 1.5 : 0)
        )
        .overlay(alignment: .topTrailing) {
            Image(systemName: source.symbol)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(source.tint)
                .padding(6)
                .help(source.help)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help([host.user, host.hostName].compactMap { $0 }.joined(separator: "@"))
    }
}

struct GroupCard: View {
    let group: HostGroup
    let count: Int
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "square.grid.2x2.fill")
                .font(.system(size: 18))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Color(hex: 0x0E5A8A), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 2) {
                Text(group.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(count == 1 ? "1 host" : "\(count) hosts")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? Theme.cardHover : Theme.card))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// Cuadro de color con el logo del sistema operativo.
struct OSIconTile: View {
    let os: HostOS?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(os?.tint ?? Color(hex: 0x3A3F4B))
            switch os {
            case .windows:
                WindowsLogo().frame(width: 18, height: 18)
            case let os? where OSIconCache.image(for: os) != nil:
                Image(nsImage: OSIconCache.image(for: os)!)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 20, height: 20)
                    .foregroundStyle(.white)
            default:
                Image(systemName: "server.rack").foregroundStyle(.white)
            }
        }
        .frame(width: 38, height: 38)
    }
}

private struct WindowsLogo: View {
    var body: some View {
        Grid(horizontalSpacing: 2, verticalSpacing: 2) {
            GridRow { tile; tile }
            GridRow { tile; tile }
        }
    }

    private var tile: some View { Rectangle().fill(.white) }
}

@MainActor
private enum OSIconCache {
    private static var cache: [HostOS: NSImage] = [:]

    static func image(for os: HostOS) -> NSImage? {
        if let cached = cache[os] { return cached }
        guard let file = os.iconFile,
              let url = Bundle.module.url(forResource: file, withExtension: "svg", subdirectory: "OSIcons"),
              let image = NSImage(contentsOf: url)
        else { return nil }
        image.isTemplate = true
        cache[os] = image
        return image
    }
}

extension HostOS {
    var displayName: String {
        switch self {
        case .ubuntu: "Ubuntu"
        case .debian: "Debian"
        case .centos: "CentOS"
        case .redhat: "Red Hat"
        case .alpine: "Alpine"
        case .linux: "Linux"
        case .windows: "Windows"
        case .macos: "macOS"
        }
    }

    var iconFile: String? {
        switch self {
        case .ubuntu: "ubuntu"
        case .debian: "debian"
        case .centos: "centos"
        case .redhat: "redhat"
        case .alpine: "alpinelinux"
        case .linux: "linux"
        case .macos: "apple"
        case .windows: nil
        }
    }

    var tint: Color {
        switch self {
        case .ubuntu: Color(hex: 0xE95420)
        case .debian: Color(hex: 0xA81D33)
        case .centos: Color(hex: 0x262577)
        case .redhat: Color(hex: 0xCC0000)
        case .alpine: Color(hex: 0x0D597F)
        case .linux: Color(hex: 0x2B2B2B)
        case .windows: Color(hex: 0x00A4EF)
        case .macos: Color(hex: 0x555555)
        }
    }
}
