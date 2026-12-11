import AppKit
import SwiftUI

/// Datos de la app y del autor para la sección Ayuda.
enum AppInfo {
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "–" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "–" }
    static let repositoryURL = URL(string: "https://github.com/hespinoza01/termhub")!
    static let issuesURL = URL(string: "https://github.com/hespinoza01/termhub/issues")!
    static let authorHandle = "hespinoza01"
    static let authorGitHubURL = URL(string: "https://github.com/hespinoza01")!
    /// El año actual, no el de compilación.
    static var currentYear: Int { Calendar.current.component(.year, from: Date()) }
}

/// Sección Ayuda: versión, enlaces al repo y al autor, y atajos de teclado.
struct HelpView: View {
    private let shortcuts: [(keys: String, action: String)] = [
        ("⌘T", "Pestaña nueva: buscar un host o una pestaña abierta"),
        ("⇧⌘T", "Terminal local"),
        ("⌘W", "Cerrar la pestaña"),
        ("⌘1 … ⌘9", "Ir a una pestaña (⌘1 = Hosts)"),
        ("⇧⌘[  ⇧⌘]", "Pestaña anterior / siguiente"),
        ("⌃⇥  ⌃⇧⇥", "Pestaña siguiente / anterior"),
        ("⌘B", "Mostrar u ocultar el panel de archivos"),
        ("⌘S", "Guardar el archivo abierto en el editor"),
    ]

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                header
                links
                shortcutsCard
                Text("© \(String(AppInfo.currentYear)) \(AppInfo.authorHandle). Código abierto bajo licencia MIT.")
                    .font(.caption)
                    .foregroundStyle(Theme.secondaryText)
            }
            .frame(maxWidth: 560)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.window)
    }

    private var header: some View {
        VStack(spacing: 8) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 96, height: 96)
            Text("TermHub").font(.title2.weight(.semibold))
            Text("Versión \(AppInfo.version) (build \(AppInfo.build))")
                .font(.callout)
                .foregroundStyle(Theme.secondaryText)
            Text("Hosts, terminales, SFTP, túneles, S3 / R2 / Spaces y tus llaves SSH en una sola app.")
                .multilineTextAlignment(.center)
                .foregroundStyle(Theme.secondaryText)
        }
    }

    private var links: some View {
        VStack(spacing: 2) {
            linkRow("Repositorio en GitHub", detail: "github.com/hespinoza01/termhub",
                    symbol: "chevron.left.forwardslash.chevron.right", url: AppInfo.repositoryURL)
            linkRow("Reportar un problema o sugerir algo", detail: "Issues en GitHub",
                    symbol: "exclamationmark.bubble", url: AppInfo.issuesURL)
            linkRow("Autor", detail: "@\(AppInfo.authorHandle)", symbol: "person.circle", url: AppInfo.authorGitHubURL)
        }
        .padding(8)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
    }

    private func linkRow(_ title: String, detail: String, symbol: String, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 10) {
                Image(systemName: symbol).frame(width: 22).foregroundStyle(Theme.accent)
                Text(title)
                Spacer()
                Text(detail).foregroundStyle(Theme.secondaryText)
                Image(systemName: "arrow.up.right").imageScale(.small).foregroundStyle(Theme.secondaryText)
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(url.absoluteString)
    }

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Atajos de teclado").font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                ForEach(shortcuts, id: \.keys) { shortcut in
                    GridRow {
                        Text(shortcut.keys)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(Theme.accent)
                        Text(shortcut.action)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
    }
}
