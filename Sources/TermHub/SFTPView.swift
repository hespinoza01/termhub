import AppKit
import SwiftUI
import TermHubCore
import UniformTypeIdentifiers

/// Sección SFTP: dos paneles, cada uno con este Mac, un host guardado (como Termius) o una
/// cuenta S3, y la cola abajo. Entre dos servidores los bytes pasan por este Mac, en streaming.
struct SFTPView: View {
    @EnvironmentObject private var store: SessionStore
    @ObservedObject var sftp: SFTPService
    @ObservedObject var s3: S3Service
    @StateObject private var left = DirectoryPaneModel()
    @StateObject private var right = DirectoryPaneModel()
    /// "local", "host:<alias>", "s3:<id>" o "" (sin elegir).
    @AppStorage("sftpLeft") private var leftKey = "local"
    @AppStorage("sftpRight") private var rightKey = ""
    @State private var showQueue = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                side(.left)
                transferButtons
                side(.right)
            }
            Divider()
            TransferQueueView(sftp: sftp, expanded: $showQueue)
        }
        .onAppear {
            if left.fileSystem == nil { open(.left, key: leftKey) }
            if right.fileSystem == nil { open(.right, key: rightKey) }
        }
        .onReceive(sftp.finished) { job in
            for side in PaneSide.allCases where endpoint(side) == job.to && model(side).directory == job.destinationDirectory {
                model(side).refresh()
            }
        }
    }

    private func side(_ side: PaneSide) -> some View {
        let endpoint = endpoint(side)
        return VStack(spacing: 0) {
            paneBar(side)
            FilePane(model: model(side), side: side, endpoint: endpoint, hosts: store.hosts.map(\.alias),
                     accounts: s3.accounts,
                     onChoose: { open(side, key: $0) },
                     onDropPaths: { from, sourceKey, paths in
                         // El panel de origen pudo cambiar de host mientras se arrastraba.
                         guard key(from) == sourceKey else { return }
                         copy(paths: paths, from: from, to: side)
                     },
                     onDropURLs: { urls in copyLocal(urls, to: side) },
                     onRetry: { open(side, key: key(side)) })
        }
    }

    private func paneBar(_ side: PaneSide) -> some View {
        HStack(spacing: 8) {
            EndpointMenu(selection: key(side), hosts: store.hosts.map(\.alias), accounts: s3.accounts) {
                open(side, key: $0)
            }
                .frame(maxWidth: 220, alignment: .leading)
            if case .host(let alias) = endpoint(side) { ConnectionStatus(state: sftp.state(of: alias)) }
            Spacer()
            if !key(side).isEmpty {
                Button { open(side, key: "") } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless).help("Cerrar este panel")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(Theme.sidebar)
    }

    private var transferButtons: some View {
        VStack(spacing: 10) {
            Spacer()
            Button { copySelection(from: .left, to: .right) } label: { Image(systemName: "arrow.right") }
                .help(help(from: .left, to: .right))
                .disabled(!canCopy(from: .left, to: .right))
            Button { copySelection(from: .right, to: .left) } label: { Image(systemName: "arrow.left") }
                .help(help(from: .right, to: .left))
                .disabled(!canCopy(from: .right, to: .left))
            Spacer()
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 6)
        .background(Theme.sidebar)
    }

    // MARK: Paneles

    private func model(_ side: PaneSide) -> DirectoryPaneModel { side == .left ? left : right }
    private func key(_ side: PaneSide) -> String { side == .left ? leftKey : rightKey }
    private func endpoint(_ side: PaneSide) -> TransferEndpoint? { Self.endpoint(key(side), accounts: s3.accounts) }

    /// `nil` sin elegir, o si la cuenta S3 ya no existe.
    static func endpoint(_ key: String, accounts: [S3Account]) -> TransferEndpoint? {
        if key == "local" { return .local }
        if key.hasPrefix("host:"), case let alias = String(key.dropFirst(5)), !alias.isEmpty { return .host(alias) }
        if key.hasPrefix("s3:"), let id = UUID(uuidString: String(key.dropFirst(3))),
           let account = accounts.first(where: { $0.id == id }) {
            return .s3(id, label: account.name)
        }
        return nil
    }

    static func key(for endpoint: TransferEndpoint?) -> String? {
        switch endpoint {
        case .local: "local"
        case .host(let alias): "host:" + alias
        case .s3(let id, _): "s3:" + id.uuidString.lowercased()
        case .tab, nil: nil
        }
    }

    private func open(_ side: PaneSide, key: String) {
        if side == .left { leftKey = key } else { rightKey = key }
        sftp.activeHosts = Set([leftKey, rightKey].compactMap {
            if case .host(let alias) = Self.endpoint($0, accounts: s3.accounts) { alias } else { nil }
        })
        let model = model(side)
        model.attach(nil)
        switch Self.endpoint(key, accounts: s3.accounts) {
        case .local: model.attach(LocalFileSystem())
        case .s3(let id, _):
            do {
                model.attach(try s3.fileSystem(id))
            } catch {
                model.error = (error as? FileSystemError)?.message ?? error.localizedDescription
            }
        case .host(let alias):
            Task {
                do {
                    let fileSystem = try await sftp.remoteFileSystem(alias)
                    // Si mientras conectaba se eligió otra cosa en este panel, ya no es la suya.
                    guard self.key(side) == key else { return }
                    model.attach(fileSystem)
                } catch {
                    guard self.key(side) == key else { return }
                    model.error = (error as? FileSystemError)?.message ?? error.localizedDescription
                }
            }
        case .tab, nil: break
        }
    }

    // MARK: Copiar

    private func canCopy(from: PaneSide, to: PaneSide) -> Bool {
        guard let source = endpoint(from), let target = endpoint(to), source != target else { return false }
        return !model(from).selectedEntries.isEmpty && model(to).fileSystem != nil && !model(to).directory.isEmpty
    }

    private func help(from: PaneSide, to: PaneSide) -> String {
        guard let source = endpoint(from), let target = endpoint(to) else { return "Elige qué abrir en los dos paneles" }
        if source == target { return "Los dos paneles muestran lo mismo" }
        let relay = !source.isLocal && !target.isLocal ? " (pasa por este Mac)" : ""
        return "Copiar lo seleccionado de \(source.label) a \(target.label)\(relay)"
    }

    private func copySelection(from: PaneSide, to: PaneSide) {
        guard canCopy(from: from, to: to), let source = endpoint(from), let target = endpoint(to) else { return }
        sftp.transfer(model(from).selectedEntries, from: source, to: target, directory: model(to).directory)
        showQueue = true
    }

    /// Arrastre entre paneles: las rutas del panel `from`, tal como las lista.
    private func copy(paths: [String], from: PaneSide, to: PaneSide) {
        guard from != to, let source = endpoint(from), let target = endpoint(to), source != target,
              !model(to).directory.isEmpty else { return }
        let entries = model(from).visibleEntries.filter { paths.contains($0.path) }
        guard !entries.isEmpty else { return }
        sftp.transfer(entries, from: source, to: target, directory: model(to).directory)
        showQueue = true
    }

    /// Archivos de Finder (o del panel local) soltados en un panel remoto: subida.
    private func copyLocal(_ urls: [URL], to side: PaneSide) {
        guard let target = endpoint(side), !target.isLocal, !model(side).directory.isEmpty, !urls.isEmpty else { return }
        sftp.transfer(urls.map(FileEntry.local), from: .local, to: target, directory: model(side).directory)
        showQueue = true
    }
}

enum PaneSide: String, CaseIterable { case left, right }

extension FileEntry {
    /// Entrada de un archivo local soltado desde Finder.
    static func local(_ url: URL) -> FileEntry {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        let isDirectory = values?.isDirectory == true
        return FileEntry(name: url.lastPathComponent, path: url.path, kind: isDirectory ? .directory : .file,
                         isSymlink: false, size: isDirectory ? nil : values?.fileSize.map(Int64.init), modified: nil,
                         permissions: nil)
    }
}

/// Menú "Este Mac / hosts" de un panel.
private struct EndpointMenu: View {
    let selection: String
    let hosts: [String]
    let accounts: [S3Account]
    let choose: (String) -> Void

    var body: some View {
        Menu {
            Button { choose("local") } label: { Label("Este Mac", systemImage: "laptopcomputer") }
            if !hosts.isEmpty { Divider() }
            ForEach(hosts, id: \.self) { alias in
                Button { choose("host:" + alias) } label: { Label(alias, systemImage: "server.rack") }
            }
            if !accounts.isEmpty {
                Section("Almacenamiento") {
                    ForEach(accounts) { account in
                        Button { choose("s3:" + account.id.uuidString.lowercased()) } label: {
                            Label(account.name, systemImage: "cloud")
                        }
                    }
                }
            }
        } label: {
            Label(title, systemImage: icon).lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private var title: String {
        switch SFTPView.endpoint(selection, accounts: accounts) {
        case .local: "Este Mac"
        case .host(let alias): alias
        case .s3(_, let label): label
        default: "Elegir host"
        }
    }

    private var icon: String {
        switch SFTPView.endpoint(selection, accounts: accounts) {
        case .local: "laptopcomputer"
        case .host: "server.rack"
        case .s3: "cloud"
        default: "plus.circle"
        }
    }
}

private struct ConnectionStatus: View {
    let state: MasterConnection.State

    var body: some View {
        switch state {
        case .ready: Label("Conectado", systemImage: "circle.fill").foregroundStyle(.green).font(.system(size: 11))
        case .connecting: Label("Conectando…", systemImage: "circle.dotted").foregroundStyle(.orange).font(.system(size: 11))
        case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                .font(.system(size: 11)).lineLimit(1).help(reason)
        case .closed: EmptyView()
        }
    }
}

// MARK: - Panel

/// Prefijo del texto que arrastra un panel remoto: `termhub-sftp:<left|right>`, en la línea
/// siguiente el extremo (`host:<alias>`) y luego las rutas, una por línea.
private let dragPrefix = "termhub-sftp:"

struct FilePane: View {
    @ObservedObject var model: DirectoryPaneModel
    let side: PaneSide
    let endpoint: TransferEndpoint?
    let hosts: [String]
    let accounts: [S3Account]
    let onChoose: (String) -> Void
    let onDropPaths: (PaneSide, String, [String]) -> Void
    let onDropURLs: ([URL]) -> Void
    let onRetry: () -> Void
    private var isRemote: Bool { endpoint.map { !$0.isLocal } ?? false }
    private var endpointKey: String? { SFTPView.key(for: endpoint) }
    @State private var creatingFolder = false
    @State private var renaming: FileEntry?
    @State private var newName = ""
    @State private var deleting: [FileEntry] = []
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if let message = model.operationError {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).lineLimit(2)
                    Spacer()
                    Button { model.operationError = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.orange.opacity(0.12))
            }
            searchBar
            if model.searchResults != nil || model.isSearching { searchBanner }
            columns
            Divider()
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.accent, lineWidth: dropTargeted ? 2 : 0))
        .onDrop(of: [.fileURL, .plainText], isTargeted: $dropTargeted, perform: drop)
        .alert("Nueva carpeta", isPresented: $creatingFolder) {
            TextField("Nombre", text: $newName)
            Button("Crear") { let name = newName; Task { await model.makeDirectory(named: name) } }
            Button("Cancelar", role: .cancel) {}
        }
        .alert("Renombrar", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Nombre", text: $newName)
            Button("Renombrar") {
                if let entry = renaming { let name = newName; Task { await model.rename(entry, to: name) } }
            }
            Button("Cancelar", role: .cancel) {}
        }
        .confirmationDialog(deleteTitle, isPresented: Binding(get: { !deleting.isEmpty }, set: { if !$0 { deleting = [] } })) {
            Button("Borrar", role: .destructive) { let targets = deleting; Task { await model.delete(targets) } }
        } message: {
            Text(deleting.contains { $0.kind == .directory }
                 ? "Las carpetas se borran con todo su contenido. No se puede deshacer."
                 : "No se puede deshacer.")
        }
    }

    private var deleteTitle: String {
        deleting.count == 1 ? "¿Borrar «\(deleting[0].name)»?" : "¿Borrar \(deleting.count) elementos?"
    }

    private var header: some View {
        HStack(spacing: 6) {
            Text(model.directory).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                .lineLimit(1).truncationMode(.head).textSelection(.enabled)
            Spacer()
            Group {
                Button { model.goUp() } label: { Image(systemName: "arrow.up") }.help("Carpeta superior")
                Button { model.showHidden.toggle() } label: {
                    Image(systemName: model.showHidden ? "eye" : "eye.slash")
                }.help(model.showHidden ? "Ocultar archivos ocultos" : "Mostrar archivos ocultos")
                Button { newName = ""; creatingFolder = true } label: { Image(systemName: "folder.badge.plus") }
                    .help("Nueva carpeta")
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("Recargar")
            }
            .buttonStyle(.borderless)
            .disabled(model.fileSystem == nil)
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
            TextField("Filtrar · ↩ busca en subcarpetas", text: $model.filter)
                .textFieldStyle(.plain)
                .onSubmit { model.search(model.filter) }
            if !model.filter.isEmpty {
                Button { model.filter = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText).help("Limpiar filtro")
            }
        }
        .font(.system(size: 11))
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: 6))
        .padding(.horizontal, 10)
        .padding(.bottom, 4)
        .disabled(model.fileSystem == nil || model.directory.isEmpty)
    }

    private var searchBanner: some View {
        HStack(spacing: 6) {
            if model.isSearching {
                ProgressView().controlSize(.small)
                Text("Buscando «\(model.searchQuery)» en subcarpetas…")
            } else if let results = model.searchResults {
                Image(systemName: "magnifyingglass")
                Text(results.truncated
                     ? "Primeros \(results.entries.count) resultados de «\(model.searchQuery)»"
                     : "\(results.entries.count) resultado\(results.entries.count == 1 ? "" : "s") de «\(model.searchQuery)» en subcarpetas")
                    .lineLimit(1)
            }
            Spacer()
            Button("Volver a la carpeta") { model.clearSearch() }.buttonStyle(.borderless)
        }
        .font(.system(size: 11))
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(Theme.accent.opacity(0.10))
    }

    private var columns: some View {
        HStack {
            columnButton("Nombre", .name).frame(maxWidth: .infinity, alignment: .leading)
            columnButton("Tamaño", .size).frame(width: 80, alignment: .trailing)
            columnButton("Modificado", .modified).frame(width: 130, alignment: .leading)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(Theme.secondaryText)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func columnButton(_ title: String, _ key: PaneSort) -> some View {
        Button { model.sort(by: key) } label: {
            HStack(spacing: 2) {
                Text(title)
                if model.sort == key { Image(systemName: model.ascending ? "chevron.up" : "chevron.down").font(.system(size: 8)) }
            }
        }
        .buttonStyle(.plain)
        .help("Ordenar por \(title.lowercased())")
    }

    /// En los resultados de búsqueda: la carpeta del resultado, relativa a la actual.
    private func location(of entry: FileEntry) -> String? {
        guard model.searchResults != nil else { return nil }
        let parent = FilePaths.parent(entry.path)
        let base = model.directory == "/" ? "" : model.directory
        guard parent != model.directory else { return nil }
        return parent.hasPrefix(base + "/") ? String(parent.dropFirst(base.count + 1)) : parent
    }

    @ViewBuilder
    private var content: some View {
        if endpoint == nil {
            VStack(spacing: 12) {
                Image(systemName: "folder.fill").font(.system(size: 26)).foregroundStyle(Theme.secondaryText)
                    .frame(width: 60, height: 60).background(Theme.sidebar, in: RoundedRectangle(cornerRadius: 14))
                Text("Conectar a un host").font(.headline)
                Text("Elige este Mac, un host guardado o una cuenta S3 para ver sus archivos.\nTermHub abre su propia conexión.")
                    .multilineTextAlignment(.center).foregroundStyle(Theme.secondaryText).font(.system(size: 12))
                EndpointMenu(selection: "", hosts: hosts, accounts: accounts, choose: onChoose)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: 8))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.error {
            ContentUnavailableView {
                Label("No se pudo abrir", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Reintentar", action: onRetry)
            }
            .frame(maxHeight: .infinity)
        } else if model.fileSystem == nil || (model.isLoading && model.entries.isEmpty) {
            ProgressView().frame(maxHeight: .infinity)
        } else if model.isSearching && model.searchResults == nil {
            ProgressView().frame(maxHeight: .infinity)
        } else if model.visibleEntries.isEmpty {
            Text(model.searchResults != nil ? "Sin resultados"
                 : model.filter.isEmpty ? "Carpeta vacía" : "Nada coincide con «\(model.filter)»")
                .foregroundStyle(Theme.secondaryText).frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.visibleEntries) { entry in
                        PaneRow(entry: entry, location: location(of: entry), isSelected: model.selection.contains(entry.path))
                            .onTapGesture(count: 2) { model.activate(entry) }
                            .simultaneousGesture(TapGesture().onEnded { select(entry) })
                            .onDrag { dragProvider(for: entry) }
                            .contextMenu { menu(for: entry) }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func menu(for entry: FileEntry) -> some View {
        let targets = model.selection.contains(entry.path) ? model.selectedEntries : [entry]
        if entry.kind == .directory { Button("Abrir") { model.activate(entry) } }
        Button("Renombrar…") { newName = entry.name; renaming = entry }
        Button("Nueva carpeta…") { newName = ""; creatingFolder = true }
        if !isRemote {
            Button("Mostrar en Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)]) }
        }
        Button("Copiar ruta") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(entry.path, forType: .string)
        }
        if entry.kind == .file, let s3 = model.fileSystem as? S3FileSystem {
            if s3.publicBaseURL != nil {
                let files = targets.filter { $0.kind == .file }
                Button(files.count > 1 ? "Copiar \(files.count) links públicos" : "Copiar link público") {
                    let links = files.compactMap { s3.publicURL($0.path)?.absoluteString }
                    guard !links.isEmpty else { return }
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(links.joined(separator: "\n"), forType: .string)
                }
            }
            SignedLinkMenu(fileSystem: s3, path: entry.path) { model.operationError = $0 }
        }
        Divider()
        Button(targets.count > 1 ? "Borrar \(targets.count) elementos…" : "Borrar…", role: .destructive) { deleting = targets }
    }

    /// Clic: solo ese; ⌘-clic: agrega o quita; ⇧-clic: rango desde el último.
    private func select(_ entry: FileEntry) {
        let flags = NSEvent.modifierFlags
        if flags.contains(.command) {
            if model.selection.contains(entry.path) { model.selection.remove(entry.path) } else { model.selection.insert(entry.path) }
        } else if flags.contains(.shift), let anchor = model.visibleEntries.firstIndex(where: { model.selection.contains($0.path) }),
                  let index = model.visibleEntries.firstIndex(of: entry) {
            model.selection = Set(model.visibleEntries[min(anchor, index)...max(anchor, index)].map(\.path))
        } else {
            model.selection = [entry.path]
        }
    }

    /// Local: archivo real (Finder y el panel remoto lo aceptan). Remoto: rutas como texto marcado.
    private func dragProvider(for entry: FileEntry) -> NSItemProvider {
        let paths = model.selection.contains(entry.path) ? model.selectedEntries.map(\.path) : [entry.path]
        if isRemote {
            let header = dragPrefix + side.rawValue + "\n" + (endpointKey ?? "") + "\n"
            return NSItemProvider(object: (header + paths.joined(separator: "\n")) as NSString)
        }
        return NSItemProvider(object: URL(fileURLWithPath: entry.path) as NSURL)
    }

    /// Archivos de Finder o del panel local → subida (si este panel es remoto). Texto de otro
    /// panel remoto → copia desde ese panel (bajada o entre servidores).
    private func drop(_ providers: [NSItemProvider]) -> Bool {
        guard endpoint != nil else { return false }
        let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        if !fileProviders.isEmpty {
            guard isRemote else { return false }
            Task {
                var urls: [URL] = []
                for provider in fileProviders {
                    if let data = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                       let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                        urls.append(url)
                    }
                }
                await MainActor.run { onDropURLs(urls) }
            }
            return true
        }
        guard let provider = providers.first(where: { $0.canLoadObject(ofClass: NSString.self) }) else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let text = object as? String, text.hasPrefix(dragPrefix) else { return }
            var lines = text.dropFirst(dragPrefix.count).split(separator: "\n").map(String.init)
            guard lines.count >= 2, let from = PaneSide(rawValue: lines.removeFirst()) else { return }
            let sourceKey = lines.removeFirst()
            Task { @MainActor in onDropPaths(from, sourceKey, lines) }
        }
        return true
    }
}

private struct PaneRow: View {
    let entry: FileEntry
    /// Carpeta del resultado de una búsqueda (relativa a la actual).
    var location: String?
    let isSelected: Bool

    var body: some View {
        HStack {
            Label {
                HStack(spacing: 6) {
                    Text(entry.name).lineLimit(1).truncationMode(.middle)
                    if let location {
                        Text(location).foregroundStyle(Theme.secondaryText).lineLimit(1).truncationMode(.head)
                    }
                }
            } icon: {
                Image(systemName: entry.kind == .directory ? "folder.fill" : (entry.isSymlink ? "link" : "doc"))
                    .foregroundStyle(entry.kind == .directory ? Theme.accent : Theme.secondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(entry.kind == .directory ? "—" : entry.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) } ?? "")
                .frame(width: 80, alignment: .trailing)
            Text(entry.modified?.formatted(date: .abbreviated, time: .shortened) ?? "")
                .frame(width: 130, alignment: .leading)
        }
        .font(.system(size: 12))
        .foregroundStyle(entry.isHidden ? Theme.secondaryText : .primary)
        .padding(.horizontal, 10)
        .padding(.vertical, 3)
        .background(isSelected ? Theme.accent.opacity(0.25) : .clear)
        .contentShape(Rectangle())
    }
}

// MARK: - Cola

struct TransferQueueView: View {
    @ObservedObject var sftp: SFTPService
    @Binding var expanded: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button { expanded.toggle() } label: {
                    Label("Transferencias", systemImage: expanded ? "chevron.down" : "chevron.up")
                }
                .buttonStyle(.borderless)
                Text(summary).foregroundStyle(Theme.secondaryText)
                Spacer()
                if sftp.jobs.contains(where: \.state.isFinished) {
                    Button("Limpiar terminadas") { sftp.clearFinished() }.buttonStyle(.borderless)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(height: 30)
            if expanded, !sftp.jobs.isEmpty {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(sftp.jobs) { job in TransferRow(job: job) { sftp.cancel(job.id) } }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }
                .frame(height: min(CGFloat(sftp.jobs.count) * 44 + 8, 180))
            }
        }
        .background(Theme.sidebar)
    }

    private var summary: String {
        let active = sftp.jobs.filter { !$0.state.isFinished }.count
        return active == 0 ? (sftp.jobs.isEmpty ? "Sin transferencias" : "Todo terminado") : "\(active) en curso"
    }
}

struct TransferRow: View {
    let job: TransferJob
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(job.name) · \(job.from.label) → \(job.to.label):\(job.destination)")
                    .font(.system(size: 11)).lineLimit(1).truncationMode(.middle).help(job.destination)
                switch job.state {
                case .running(let bytes, let total, let speed):
                    if let total, total > 0 {
                        ProgressView(value: min(Double(bytes) / Double(total), 1))
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                    Text(detail(bytes: bytes, total: total, speed: speed)).font(.system(size: 10)).foregroundStyle(Theme.secondaryText)
                case .queued: Text("En cola").font(.system(size: 10)).foregroundStyle(Theme.secondaryText)
                case .done: Text("Listo").font(.system(size: 10)).foregroundStyle(.green)
                case .skipped: Text("Saltado (ya existía)").font(.system(size: 10)).foregroundStyle(Theme.secondaryText)
                case .cancelled: Text("Cancelado").font(.system(size: 10)).foregroundStyle(Theme.secondaryText)
                case .failed(let reason): Text(reason).font(.system(size: 10)).foregroundStyle(.red).lineLimit(2)
                }
            }
            Spacer()
            if !job.state.isFinished {
                Button(action: cancel) { Image(systemName: "xmark.circle.fill") }.buttonStyle(.borderless).help("Cancelar")
            }
        }
    }

    private var icon: String {
        switch job.direction {
        case .upload: "arrow.up.circle"
        case .download: "arrow.down.circle"
        case .relay: "arrow.left.arrow.right.circle"
        }
    }

    private func detail(bytes: Int64, total: Int64?, speed: Double) -> String {
        let done = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let rate = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
        guard let total else { return "\(done) · \(rate)" }
        return "\(done) de \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) · \(rate)"
    }
}

// MARK: - Conflicto

struct ConflictSheet: View {
    let job: TransferJob
    let decide: (ConflictDecision) -> Void
    @State private var applyToAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("«\(job.destinationName)» ya existe").font(.headline)
            Text("En \(job.destinationDirectory) de \(job.to.label) ya hay "
                 + "\(job.isDirectory ? "una carpeta" : "un archivo") con ese nombre.")
                .foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("Aplicar a todos los conflictos de esta tanda", isOn: $applyToAll)
            HStack {
                Button("Saltar") { decide(.init(choice: .skip, applyToAll: applyToAll)) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Mantener ambos") { decide(.init(choice: .keepBoth, applyToAll: applyToAll)) }
                Button("Reemplazar", role: .destructive) { decide(.init(choice: .replace, applyToAll: applyToAll)) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .interactiveDismissDisabled()
    }
}

// MARK: - Link firmado

/// "Copiar link firmado" de un objeto S3: URL prefirmada para descargarlo sin credenciales
/// hasta que venza. Solo se genera cuando el usuario la pide.
struct SignedLinkMenu: View {
    static let durations: [(title: String, seconds: Int)] = [("1 hora", 3600), ("1 día", 86_400), ("7 días", 604_800)]

    let fileSystem: S3FileSystem
    let path: String
    let onError: (String) -> Void

    var body: some View {
        Menu("Copiar link firmado") {
            ForEach(Self.durations, id: \.seconds) { duration in
                Button("Vence en \(duration.title)") {
                    do {
                        let url = try fileSystem.presignedURL(path, expires: duration.seconds)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    } catch {
                        onError((error as? FileSystemError)?.message ?? error.localizedDescription)
                    }
                }
            }
        }
    }
}
