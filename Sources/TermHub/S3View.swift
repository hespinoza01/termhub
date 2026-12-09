import AppKit
import SwiftUI
import TermHubCore

/// Sección S3 / R2 / Spaces: cuentas guardadas y, al abrir una, su explorador (buckets,
/// carpetas y objetos). Subidas y bajadas van por la cola de transferencias de SFTP.
struct S3View: View {
    @ObservedObject var s3: S3Service
    @ObservedObject var sftp: SFTPService
    @StateObject private var explorer = DirectoryPaneModel()
    @State private var opened: UUID?
    @State private var search = ""
    @State private var editing: S3EditorMode?
    @State private var deleting: S3Account?
    @State private var error: String?
    /// Resultado de "Probar conexión" por cuenta (`nil` en la clave = probando).
    @State private var tests: [UUID: String?] = [:]
    @State private var showQueue = true

    var body: some View {
        Group {
            if let opened, let account = s3.account(opened) {
                explorerView(account)
            } else {
                accountList
            }
        }
        .sheet(item: $editing) { mode in S3AccountEditorView(mode: mode, s3: s3) }
        .confirmationDialog("¿Borrar la cuenta «\(deleting?.name ?? "")»?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Borrar", role: .destructive) {
                if let deleting {
                    error = s3.delete(deleting.id)
                    if opened == deleting.id { close() }
                }
            }
        } message: {
            Text("Se borra de TermHub junto con su secret del Keychain. Los archivos del bucket no se tocan.")
        }
    }

    // MARK: - Cuentas

    private var accountList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
                    TextField("Buscar por nombre, proveedor o bucket", text: $search).textFieldStyle(.plain)
                }
                .padding(.horizontal, 12)
                .frame(height: 38)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
                Button { editing = .new } label: { Label("Nueva cuenta", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).tint(Theme.accent).controlSize(.large)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).padding(.horizontal, 20).padding(.bottom, 8)
            }
            if s3.accounts.isEmpty {
                ContentUnavailableView {
                    Label("Sin cuentas", systemImage: "externaldrive.connected.to.line.below")
                } description: {
                    Text("Agrega una cuenta de Amazon S3, Cloudflare R2, DigitalOcean Spaces u otro servicio "
                         + "compatible para explorar sus buckets y pasar archivos desde este Mac o tus servidores.")
                } actions: {
                    Button("Nueva cuenta") { editing = .new }.buttonStyle(.borderedProminent).tint(Theme.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filtered) { account in
                            AccountCard(account: account, test: tests[account.id]) { open(account) }
                                .contextMenu { menu(for: account) }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
        }
    }

    private var filtered: [S3Account] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return s3.accounts }
        return s3.accounts.filter {
            [$0.name, $0.provider.title, $0.endpoint, $0.bucket ?? ""].contains { $0.lowercased().contains(query) }
        }
    }

    @ViewBuilder
    private func menu(for account: S3Account) -> some View {
        Button("Abrir") { open(account) }
        Button("Editar…") { editing = .edit(account) }
        Button("Probar conexión") { test(account) }
        Divider()
        Button("Borrar…", role: .destructive) { deleting = account }
    }

    private func test(_ account: S3Account) {
        tests[account.id] = .some(nil)
        Task {
            let result = await s3.test(account, secret: "")
            tests[account.id] = .some(result ?? "")
        }
    }

    // MARK: - Explorador

    private func open(_ account: S3Account) {
        error = nil
        opened = account.id
        explorer.attach(nil)
        do {
            explorer.attach(try s3.fileSystem(account.id))
        } catch {
            explorer.error = (error as? FileSystemError)?.message ?? error.localizedDescription
        }
    }

    private func close() {
        opened = nil
        explorer.attach(nil)
    }

    private func explorerView(_ account: S3Account) -> some View {
        let endpoint = TransferEndpoint.s3(account.id, label: account.name)
        let insideBucket = S3FileSystem.location(explorer.directory) != nil
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { close() } label: { Label("Cuentas", systemImage: "chevron.left") }.buttonStyle(.borderless)
                Divider().frame(height: 16)
                Label(account.name, systemImage: "cloud").font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(account.provider.title).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                Spacer()
                Button { upload(to: endpoint) } label: { Label("Subir…", systemImage: "arrow.up.doc") }
                    .disabled(!insideBucket)
                    .help(insideBucket ? "Subir archivos o carpetas de este Mac aquí" : "Abre un bucket para subir")
                Button { download(from: endpoint) } label: { Label("Descargar…", systemImage: "arrow.down.doc") }
                    .disabled(explorer.selectedEntries.isEmpty || !insideBucket)
                    .help("Descargar lo seleccionado a una carpeta de este Mac")
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(Theme.sidebar)
            FilePane(model: explorer, side: .left, endpoint: endpoint, hosts: [], accounts: [],
                     onChoose: { _ in },
                     onDropPaths: { _, _, _ in },
                     onDropURLs: { urls in
                         guard insideBucket, !urls.isEmpty else { return }
                         sftp.transfer(urls.map(FileEntry.local), from: .local, to: endpoint, directory: explorer.directory)
                         showQueue = true
                     },
                     onRetry: { open(account) })
            Divider()
            TransferQueueView(sftp: sftp, expanded: $showQueue)
        }
        .onReceive(sftp.finished) { job in
            if job.to == endpoint && job.destinationDirectory == explorer.directory { explorer.refresh() }
        }
    }

    private func upload(to endpoint: TransferEndpoint) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Subir"
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        sftp.transfer(panel.urls.map(FileEntry.local), from: .local, to: endpoint, directory: explorer.directory)
        showQueue = true
    }

    private func download(from endpoint: TransferEndpoint) {
        let entries = explorer.selectedEntries
        guard !entries.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Descargar aquí"
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        sftp.transfer(entries, from: endpoint, to: .local, directory: folder.path)
        showQueue = true
    }
}

private struct AccountCard: View {
    let account: S3Account
    /// `nil` = sin probar; `.some(nil)` = probando; `""` = bien; otro texto = error.
    let test: String??
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "cloud.fill")
                .font(.system(size: 16))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(color, in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                Text(account.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.secondaryText).lineLimit(1)
                switch test {
                case .none: EmptyView()
                case .some(.none): Text("Probando…").font(.system(size: 11)).foregroundStyle(.orange)
                case .some(.some(let message)):
                    if message.isEmpty {
                        Label("Conexión correcta", systemImage: "checkmark.circle.fill").font(.system(size: 11))
                            .foregroundStyle(.green)
                    } else {
                        Text(message).font(.system(size: 11)).foregroundStyle(.red).lineLimit(2).textSelection(.enabled)
                    }
                }
            }
            Spacer(minLength: 0)
            Button("Abrir", action: open).buttonStyle(.bordered)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? Theme.cardHover : Theme.card))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: open)
    }

    private var subtitle: String {
        let host = account.endpointURL?.host() ?? account.endpoint
        return [account.provider.title, host, account.bucket].compactMap { $0 }.joined(separator: " · ")
    }

    private var color: Color {
        switch account.provider {
        case .aws: Color(hex: 0xB0610B)
        case .r2: Color(hex: 0xC2410C)
        case .spaces: Color(hex: 0x0069D9)
        case .custom: Color(hex: 0x4B5563)
        }
    }
}
