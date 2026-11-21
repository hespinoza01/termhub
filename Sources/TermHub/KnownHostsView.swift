import AppKit
import SwiftUI
import TermHubCore

/// Sección "Known Hosts": las huellas de `~/.ssh/known_hosts`, con búsqueda y "Olvidar host".
struct KnownHostsView: View {
    @EnvironmentObject private var store: SessionStore
    @State private var entries: [KnownHostEntry] = []
    @State private var search = ""
    @State private var error: String?
    @State private var forgetting: KnownHostEntry?
    @State private var isForgetting = false
    /// Línea → hosts de TermHub que cubre. Con líneas hasheadas cada match es un HMAC:
    /// se calcula al cargar, no en cada tecla de la búsqueda.
    @State private var aliasesByLine: [Int: [String]] = [:]

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            actionsRow
            if let error {
                Text(error).foregroundStyle(.red).font(.callout).padding(.horizontal, 20).padding(.bottom, 8)
            }
            if entries.isEmpty, error == nil {
                ContentUnavailableView("Sin hosts conocidos", systemImage: "checkmark.shield",
                                       description: Text("~/.ssh/known_hosts está vacío o no existe."))
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filtered) { entry in
                            KnownHostRow(entry: entry, aliases: aliases(for: entry))
                                .contextMenu { menu(for: entry) }
                        }
                    }
                    .padding(20)
                }
            }
        }
        .task { load() }
        .onChange(of: store.hosts) { _, _ in indexAliases() }
        .confirmationDialog(
            "¿Olvidar \(forgetting.map(title) ?? "")?",
            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } })
        ) {
            Button("Olvidar", role: .destructive) { if let forgetting { forget(forgetting) } }
        } message: {
            Text("Se quitan de ~/.ssh/known_hosts todas las llaves de "
                 + (forgetting.map { targets(for: $0).map(\.label).joined(separator: ", ") } ?? "")
                 + ", también las de otras líneas que los incluyan (queda copia en known_hosts.old). "
                 + "La próxima conexión pedirá confirmar la huella otra vez.")
        }
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
            TextField("Buscar por host, alias, tipo o huella", text: $search).textFieldStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    private var actionsRow: some View {
        HStack {
            Text("\(entries.count) entradas").foregroundStyle(Theme.secondaryText)
            Spacer()
            Button { load() } label: { Image(systemName: "arrow.clockwise") }
                .help("Recargar ~/.ssh/known_hosts")
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private var filtered: [KnownHostEntry] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return entries }
        return entries.filter { entry in
            ([title(entry), entry.keyType, entry.fingerprint] + aliases(for: entry))
                .contains { $0.lowercased().contains(query) }
        }
    }

    @ViewBuilder
    private func menu(for entry: KnownHostEntry) -> some View {
        Button("Copiar huella") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.fingerprint, forType: .string)
        }
        Divider()
        // `ssh-keygen -R` deja a propósito las líneas @cert-authority y @revoked.
        Button(entry.marker == nil ? "Olvidar host…" : "Olvidar host… (edita el archivo a mano)",
               role: .destructive) { forgetting = entry }
            .disabled(entry.marker != nil || targets(for: entry).isEmpty || isForgetting)
    }

    private func title(_ entry: KnownHostEntry) -> String {
        if entry.isHashed {
            let names = aliases(for: entry)
            return names.isEmpty ? "Host hasheado (línea \(entry.line))" : names.joined(separator: ", ")
        }
        return entry.hosts.joined(separator: ", ")
    }

    /// Hosts de TermHub que esta entrada cubre (lo único que identifica una línea hasheada).
    private func aliases(for entry: KnownHostEntry) -> [String] {
        aliasesByLine[entry.line] ?? []
    }

    private func indexAliases() {
        aliasesByLine = Dictionary(uniqueKeysWithValues: entries.map { entry in
            (entry.line, store.hosts.filter { entry.matches(hostName: $0.hostName ?? $0.alias, port: $0.port) }.map(\.alias))
        })
    }

    /// Qué pasarle a `ssh-keygen -R`: los patrones de la línea (sin negaciones) o, si
    /// está hasheada, los hostnames de TermHub que coinciden.
    private func targets(for entry: KnownHostEntry) -> [ForgetTarget] {
        let all: [ForgetTarget]
        if entry.isHashed {
            all = store.hosts.filter { entry.matches(hostName: $0.hostName ?? $0.alias, port: $0.port) }
                .map { ForgetTarget(host: $0.hostName ?? $0.alias, port: $0.port == 22 ? nil : $0.port) }
        } else {
            all = entry.hosts.filter { !$0.hasPrefix("!") }.compactMap { pattern in
                guard pattern.hasPrefix("[") else { return ForgetTarget(host: pattern, port: nil) }
                // `[host]:port`
                guard let close = pattern.firstIndex(of: "]"),
                      pattern[pattern.index(after: close)...].hasPrefix(":"),
                      let port = Int(pattern[pattern.index(close, offsetBy: 2)...]) else { return nil }
                return ForgetTarget(host: String(pattern[pattern.index(after: pattern.startIndex)..<close]), port: port)
            }
        }
        // Dos alias con el mismo hostName darían un segundo `-R` sobre una línea ya borrada.
        var seen = Set<ForgetTarget>()
        return all.filter { seen.insert($0).inserted }
    }

    private func load() {
        let url = KnownHostsFile.defaultURL
        guard FileManager.default.fileExists(atPath: url.path) else { entries = []; error = nil; return }
        do {
            entries = KnownHostsFile.parse(try String(contentsOf: url, encoding: .utf8))
            error = nil
            indexAliases()
        } catch {
            self.error = "No se pudo leer ~/.ssh/known_hosts: \(error.localizedDescription)"
        }
    }

    private func forget(_ entry: KnownHostEntry) {
        let targets = targets(for: entry)
        isForgetting = true
        Task {
            defer { isForgetting = false }
            do {
                for target in targets { try await KnownHostsFile.remove(host: target.host, port: target.port) }
                load()
            } catch {
                // Lo que se alcanzó a borrar ya no está: recargar antes de mostrar el error.
                load()
                self.error = switch error {
                case KnownHostsFile.RemoveError.failed(let message): message
                case KnownHostsFile.RemoveError.invalidHost: "TermHub no borra ese host: su nombre tiene caracteres no permitidos."
                default: error.localizedDescription
                }
            }
        }
    }
}

private struct ForgetTarget: Hashable {
    let host: String
    let port: Int?

    var label: String { port.map { "[\(host)]:\($0)" } ?? host }
}

private struct KnownHostRow: View {
    let entry: KnownHostEntry
    let aliases: [String]
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(entry.marker == .revoked ? .red : Theme.accent)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(entry.isHashed ? (aliases.isEmpty ? "Host hasheado" : aliases.joined(separator: ", "))
                                        : entry.hosts.joined(separator: ", "))
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(2)
                    if let marker = entry.marker {
                        Text(marker == .revoked ? "revocada" : "autoridad")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.field, in: Capsule())
                    }
                }
                Text("\(entry.keyType)  \(entry.fingerprint)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Theme.secondaryText)
                    .textSelection(.enabled)
                if !aliases.isEmpty, !entry.isHashed {
                    Text("Hosts de TermHub: " + aliases.joined(separator: ", "))
                        .font(.caption).foregroundStyle(Theme.secondaryText)
                }
            }
            Spacer()
            Text("línea \(entry.line)").font(.caption).foregroundStyle(Theme.secondaryText)
        }
        .padding(12)
        .background(hovering ? Theme.cardHover : Theme.card, in: RoundedRectangle(cornerRadius: 10))
        .onHover { hovering = $0 }
    }

    private var icon: String {
        switch entry.marker {
        case .revoked: "xmark.shield"
        case .certAuthority: "checkmark.seal"
        case nil: entry.isHashed ? "lock.shield" : "checkmark.shield"
        }
    }
}
