import AppKit
import SwiftUI
import TermHubCore
import UniformTypeIdentifiers

/// Sección SFTP: este Mac a la izquierda, el servidor a la derecha y la cola abajo.
struct SFTPView: View {
    @EnvironmentObject private var store: SessionStore
    @ObservedObject var sftp: SFTPService
    @StateObject private var local = DirectoryPaneModel()
    @StateObject private var remote = DirectoryPaneModel()
    @AppStorage("sftpHost") private var host = ""
    @State private var showQueue = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                FilePane(model: local, title: "Este Mac", isRemote: false, onDropPaths: { paths in download(paths) },
                         onDropURLs: { _ in }, onRetry: { local.refresh() })
                transferButtons
                VStack(spacing: 0) {
                    hostBar
                    FilePane(model: remote, title: host.isEmpty ? "Servidor" : host, isRemote: true,
                             onDropPaths: { _ in }, onDropURLs: { urls in upload(urls) }, onRetry: { connect(host) })
                }
            }
            Divider()
            TransferQueueView(sftp: sftp, expanded: $showQueue)
        }
        .onAppear {
            if local.fileSystem == nil { local.attach(LocalFileSystem()) }
            if remote.fileSystem == nil, !host.isEmpty { connect(host) }
            sftp.onFinished = { job in
                switch job.direction {
                case .upload: if remote.directory == job.destinationDirectory { remote.refresh() }
                case .download: if local.directory == job.destinationDirectory { local.refresh() }
                }
            }
        }
        .sheet(item: $sftp.pendingConflict, onDismiss: {
            // Cerrada sin responder: se salta, para no dejar la cola detenida.
            if sftp.pendingConflict != nil { sftp.resolveConflict(.init(choice: .skip, applyToAll: false)) }
        }) { pending in
            ConflictSheet(job: pending.job) { sftp.resolveConflict($0) }
        }
    }

    private var hostBar: some View {
        HStack(spacing: 8) {
            Picker("Host", selection: Binding(get: { host }, set: { connect($0) })) {
                Text("Elige un host").tag("")
                ForEach(store.hosts.map(\.alias), id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(maxWidth: 220)
            connectionStatus
            Spacer()
            if !host.isEmpty {
                Button {
                    sftp.disconnect(host)
                    sftp.activeHost = nil
                    remote.attach(nil)
                } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless).help("Desconectar")
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(Theme.sidebar)
    }

    @ViewBuilder
    private var connectionStatus: some View {
        switch sftp.state(of: host) {
        case .ready: Label("Conectado", systemImage: "circle.fill").foregroundStyle(.green)
        case .connecting: Label("Conectando…", systemImage: "circle.dotted").foregroundStyle(.orange)
        case .failed(let reason): Label(reason, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(1)
                .help(reason)
        case .closed: EmptyView()
        }
    }

    private var transferButtons: some View {
        VStack(spacing: 10) {
            Spacer()
            Button { upload(local.selectedEntries) } label: { Image(systemName: "arrow.right") }
                .help("Subir lo seleccionado al servidor")
                .disabled(local.selectedEntries.isEmpty || remote.fileSystem == nil || remote.directory.isEmpty)
            Button { download(remote.selectedEntries.map(\.path)) } label: { Image(systemName: "arrow.left") }
                .help("Bajar lo seleccionado a este Mac")
                .disabled(remote.selectedEntries.isEmpty || local.directory.isEmpty)
            Spacer()
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 6)
        .background(Theme.sidebar)
    }

    // MARK: Acciones

    private func connect(_ alias: String) {
        host = alias
        sftp.activeHost = alias.isEmpty ? nil : alias
        remote.attach(nil)
        guard !alias.isEmpty else { return }
        Task {
            do {
                let fileSystem = try await sftp.remoteFileSystem(alias)
                // Si mientras conectaba se eligió otro host, esta conexión ya no es la del panel.
                guard host == alias else { return }
                remote.attach(fileSystem)
            } catch {
                guard host == alias else { return }
                remote.error = (error as? FileSystemError)?.message ?? error.localizedDescription
            }
        }
    }

    private func upload(_ entries: [FileEntry]) {
        guard !host.isEmpty, !remote.directory.isEmpty, !entries.isEmpty else { return }
        sftp.upload(entries, to: remote.directory, on: host)
        showQueue = true
    }

    private func upload(_ urls: [URL]) {
        upload(urls.map { url in
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).flatMap { $0 }.map(Int64.init)
            return FileEntry(name: url.lastPathComponent, path: url.path, kind: isDirectory ? .directory : .file,
                             isSymlink: false, size: size, modified: nil, permissions: nil)
        })
    }

    private func download(_ paths: [String]) {
        guard !host.isEmpty, !local.directory.isEmpty else { return }
        let entries = remote.visibleEntries.filter { paths.contains($0.path) }
        guard !entries.isEmpty else { return }
        sftp.download(entries, from: host, to: local.directory)
        showQueue = true
    }
}

// MARK: - Panel

/// Prefijo del texto que arrastra el panel remoto: rutas del servidor, una por línea.
private let remoteDragPrefix = "termhub-sftp-remote:\n"

private struct FilePane: View {
    @ObservedObject var model: DirectoryPaneModel
    let title: String
    let isRemote: Bool
    let onDropPaths: ([String]) -> Void
    let onDropURLs: ([URL]) -> Void
    let onRetry: () -> Void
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
            Text(title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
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

    private var columns: some View {
        HStack {
            Text("Nombre").frame(maxWidth: .infinity, alignment: .leading)
            Text("Tamaño").frame(width: 80, alignment: .trailing)
            Text("Modificado").frame(width: 130, alignment: .leading)
        }
        .font(.system(size: 10, weight: .medium))
        .foregroundStyle(Theme.secondaryText)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var content: some View {
        if model.fileSystem == nil {
            ContentUnavailableView(isRemote ? "Elige un host" : "Cargando…", systemImage: isRemote ? "server.rack" : "laptopcomputer",
                                   description: isRemote ? Text("TermHub abre su propia conexión; no necesitas una pestaña.") : nil)
                .frame(maxHeight: .infinity)
        } else if let error = model.error {
            ContentUnavailableView {
                Label("No se pudo abrir", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error)
            } actions: {
                Button("Reintentar", action: onRetry)
            }
            .frame(maxHeight: .infinity)
        } else if model.isLoading && model.entries.isEmpty {
            ProgressView().frame(maxHeight: .infinity)
        } else if model.visibleEntries.isEmpty {
            Text("Carpeta vacía").foregroundStyle(Theme.secondaryText).frame(maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(model.visibleEntries) { entry in
                        PaneRow(entry: entry, isSelected: model.selection.contains(entry.path))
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
        if isRemote { return NSItemProvider(object: (remoteDragPrefix + paths.joined(separator: "\n")) as NSString) }
        return NSItemProvider(object: URL(fileURLWithPath: entry.path) as NSURL)
    }

    private func drop(_ providers: [NSItemProvider]) -> Bool {
        if isRemote {
            let fileProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
            guard !fileProviders.isEmpty else { return false }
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
            guard let text = object as? String, text.hasPrefix(remoteDragPrefix) else { return }
            let paths = text.dropFirst(remoteDragPrefix.count).split(separator: "\n").map(String.init)
            Task { @MainActor in onDropPaths(paths) }
        }
        return true
    }
}

private struct PaneRow: View {
    let entry: FileEntry
    let isSelected: Bool

    var body: some View {
        HStack {
            Label {
                Text(entry.name).lineLimit(1).truncationMode(.middle)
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

private struct TransferQueueView: View {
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

private struct TransferRow: View {
    let job: TransferJob
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: job.direction == .upload ? "arrow.up.circle" : "arrow.down.circle")
                .foregroundStyle(Theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(job.name) → \(job.destination)").font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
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

    private func detail(bytes: Int64, total: Int64?, speed: Double) -> String {
        let done = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        let rate = ByteCountFormatter.string(fromByteCount: Int64(speed), countStyle: .file) + "/s"
        guard let total else { return "\(done) · \(rate)" }
        return "\(done) de \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file)) · \(rate)"
    }
}

// MARK: - Conflicto

private struct ConflictSheet: View {
    let job: TransferJob
    let decide: (ConflictDecision) -> Void
    @State private var applyToAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("«\(job.destinationName)» ya existe").font(.headline)
            Text("En \(job.destinationDirectory) \(job.direction == .upload ? "del servidor" : "de este Mac") ya hay "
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
