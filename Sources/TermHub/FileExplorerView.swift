import SwiftUI
import TermHubCore
import UniformTypeIdentifiers

/// Panel lateral de archivos de la pestaña: sigue el cwd de su terminal.
struct FileExplorerView: View {
    @ObservedObject var model: FileExplorerModel
    /// Las pestañas ocultas siguen montadas: solo la visible lista archivos.
    let isActive: Bool
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            PanelTabs(selection: $model.panel, isRemote: model.isRemote, gitCount: model.git.changeCount)
            Divider().overlay(Color.black.opacity(0.4))
            if model.panel == .git {
                GitPanelView(model: model.git, isActive: isActive)
            } else {
                header
                Divider().overlay(Color.black.opacity(0.4))
                content
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Theme.accent, lineWidth: dropTargeted ? 2 : 0))
                    // Archivos de Finder: se suben a la carpeta a la vista.
                    .onDrop(of: [.fileURL], isTargeted: model.canTransfer ? $dropTargeted : .constant(false)) {
                        upload($0, to: nil)
                    }
            }
            if let sftp = model.sftp, let endpoint = model.endpoint {
                TransferStrip(sftp: sftp, endpoint: endpoint) { model.showAllTransfers?() }
            }
            if let notice = model.notice {
                Text(notice)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.card)
                    .task(id: notice) {
                        try? await Task.sleep(for: .seconds(3))
                        if model.notice == notice { model.notice = nil }
                    }
            }
        }
        .background(Theme.sidebar)
        .onAppear { if isActive { model.appear() } }
        .onDisappear { model.disappear() }
        .onChange(of: isActive) { _, active in if active { model.appear() } else { model.disappear() } }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 2) {
                Spacer()
                iconButton("arrow.up", help: "Carpeta superior", disabled: model.directory == nil || model.directory == "/") {
                    model.goUp()
                }
                iconButton(model.showHidden ? "eye" : "eye.slash",
                           help: model.showHidden ? "Ocultar archivos ocultos" : "Mostrar archivos ocultos") {
                    model.showHidden.toggle()
                }
                if model.canTransfer {
                    iconButton("square.and.arrow.up", help: "Subir archivos o carpetas de este Mac aquí",
                               disabled: model.directory == nil) { model.chooseAndUpload() }
                }
                iconButton("arrow.clockwise", help: "Recargar") { model.refresh() }
                iconButton("location", help: "Seguir a la terminal", tint: model.followsTerminal ? Theme.accent : nil) {
                    model.followTerminal()
                }
            }
            if let directory = model.directory { breadcrumbs(directory) }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func breadcrumbs(_ directory: String) -> some View {
        let parts = FilePaths.components(directory)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    crumb("/", path: "/")
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(Theme.secondaryText)
                        crumb(part, path: "/" + parts[...index].joined(separator: "/")).id(index)
                    }
                }
            }
            .onAppear { proxy.scrollTo(parts.count - 1, anchor: .trailing) }
            .onChange(of: directory) { _, _ in proxy.scrollTo(parts.count - 1, anchor: .trailing) }
        }
    }

    private func crumb(_ title: String, path: String) -> some View {
        Button(title) { model.navigate(to: path) }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(path == model.directory ? .white : Theme.secondaryText)
            .lineLimit(1)
    }

    private func iconButton(_ symbol: String, help: String, disabled: Bool = false, tint: Color? = nil,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 22, height: 20)
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint ?? Theme.secondaryText)
        .disabled(disabled)
        .help(help)
    }

    @ViewBuilder
    private var content: some View {
        if model.fileSystem == nil {
            placeholder("Esta sesión no permite explorar archivos.", symbol: "folder.badge.questionmark")
        } else if let error = model.error, model.entries.isEmpty {
            placeholder(error, symbol: "exclamationmark.triangle")
        } else if model.directory == nil || (model.isLoading && model.entries.isEmpty) {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.visibleEntries.isEmpty {
            placeholder("Carpeta vacía", symbol: "folder")
        } else {
            list
        }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(model.visibleEntries) { entry in
                    FileRow(entry: entry, isSelected: model.selection == entry.id)
                        .onTapGesture(count: 2) { model.activate(entry) }
                        .simultaneousGesture(TapGesture().onEnded { model.selection = entry.id })
                        .onDrag { model.itemProvider(for: entry) }
                        .contextMenu { menu(for: entry) }
                        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
                            // Sobre una carpeta: se sube adentro.
                            guard entry.kind == .directory else { return upload(providers, to: nil) }
                            return upload(providers, to: entry.path)
                        }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
    }

    @ViewBuilder
    private func menu(for entry: FileEntry) -> some View {
        if entry.kind == .directory {
            Button("Abrir") { model.navigate(to: entry.path) }
            // Escribe `cd` + Enter: solo con integración de shell, que indica que hay un prompt.
            if model.terminalDirectory != nil {
                Button("cd aquí en la terminal") { model.changeTerminalDirectory(to: entry) }
            }
        } else {
            Button("Abrir en el editor") { model.activate(entry) }
        }
        if model.canTransfer {
            Button("Descargar") { model.download(entry) }
            Button("Descargar a…") { model.chooseFolderAndDownload(entry) }
            if entry.kind == .directory { Button("Subir aquí…") { model.chooseAndUpload(to: entry.path) } }
            Divider()
        }
        Button(model.isRemote ? "Abrir copia con la app por defecto" : "Abrir con la app por defecto") {
            model.openWithDefaultApp(entry)
        }
        if !model.isRemote {
            Button("Mostrar en Finder") { model.revealInFinder(entry) }
        }
        Divider()
        if let relative = model.relativePath(of: entry) {
            Button("Copiar ruta relativa") { model.copy(relative, notice: "Ruta relativa copiada.") }
        }
        Button("Copiar ruta absoluta") { model.copy(entry.path, notice: "Ruta absoluta copiada.") }
        Button("Insertar ruta en la terminal") { model.insertIntoTerminal(entry) }
    }

    private func upload(_ providers: [NSItemProvider], to directory: String?) -> Bool {
        // La carpeta se fija al soltar: si la terminal cambia de cwd mientras se leen los
        // archivos, no deben ir a otra parte.
        guard model.canTransfer, let directory = directory ?? model.directory else { return false }
        let files = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !files.isEmpty else { return false }
        Task {
            var urls: [URL] = []
            for provider in files {
                if let data = try? await provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier) as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil), url.isFileURL {
                    urls.append(url)
                }
            }
            await MainActor.run { model.upload(urls, to: directory) }
        }
        return true
    }

    private func placeholder(_ text: String, symbol: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.system(size: 20))
            Text(text).font(.system(size: 11)).multilineTextAlignment(.center)
        }
        .foregroundStyle(Theme.secondaryText)
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct FileRow: View {
    let entry: FileEntry
    let isSelected: Bool
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(entry.kind == .directory ? Theme.accent : Theme.secondaryText)
                .frame(width: 16)
            Text(entry.name)
                .font(.system(size: 12))
                .foregroundStyle(entry.isHidden ? Theme.secondaryText : .white.opacity(0.9))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isSelected ? Theme.tabSelected : (hovering ? Theme.card : .clear))
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(entry.path)
    }

    private var symbol: String {
        switch entry.kind {
        case .directory: entry.isSymlink ? "folder.badge.gearshape" : "folder.fill"
        case .file: entry.isSymlink ? "doc.badge.arrow.up" : "doc"
        case .other: entry.isSymlink ? "link" : "questionmark.square.dashed"
        }
    }
}

/// Transferencias de esta pestaña, al pie del panel (la cola es la de la sección SFTP).
private struct TransferStrip: View {
    @ObservedObject var sftp: SFTPService
    let endpoint: TransferEndpoint
    let showAll: () -> Void

    var body: some View {
        let jobs = sftp.jobs.filter { $0.from == endpoint || $0.to == endpoint }
        if !jobs.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Transferencias").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.secondaryText)
                    Spacer()
                    if jobs.contains(where: \.state.isFinished) {
                        Button("Limpiar") { sftp.clearFinished() }.buttonStyle(.borderless)
                    }
                    Button("Ver todo") { showAll() }.buttonStyle(.borderless).help("Abrir la sección SFTP")
                }
                .font(.system(size: 11))
                ForEach(jobs.suffix(3)) { job in TransferRow(job: job) { sftp.cancel(job.id) } }
            }
            .padding(8)
            .background(Theme.card)
        }
    }
}

/// Subtabs del panel lateral: Archivos | Git (con el número de cambios).
private struct PanelTabs: View {
    @Binding var selection: FileExplorerModel.Panel
    let isRemote: Bool
    let gitCount: Int

    var body: some View {
        HStack(spacing: 4) {
            tab(isRemote ? "Servidor" : "Archivos", symbol: "folder", value: .files, badge: nil)
            tab("Git", symbol: "arrow.triangle.branch", value: .git, badge: gitCount > 0 ? gitCount : nil)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func tab(_ title: String, symbol: String, value: FileExplorerModel.Panel, badge: Int?) -> some View {
        let selected = selection == value
        return Button { selection = value } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10))
                Text(title).font(.system(size: 11, weight: .semibold))
                if let badge {
                    Text(badge > 999 ? "999+" : "\(badge)")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Theme.accent))
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 5).fill(selected ? Theme.tabSelected : .clear))
            .foregroundStyle(selected ? .white : Theme.secondaryText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
