import SwiftUI
import TermHubCore

struct HostsView: View {
    @EnvironmentObject private var store: SessionStore
    @FocusState private var searchFocused: Bool
    @AppStorage("hostsLayout") private var gridLayout = true
    @State private var newGroupName = ""
    @State private var creatingGroup = false
    /// Al crear un grupo desde el menú de un host, se le asigna ese host.
    @State private var pendingGroupAlias: String?
    /// Hoja del editor abierta: `.some(nil)` = host nuevo.
    @State private var editing: HostEditorMode?
    @State private var deletingAlias: String?

    private let columns = [GridItem(.adaptive(minimum: 260), spacing: 12)]

    var body: some View {
        VStack(spacing: 0) {
            searchBar
            actionsRow
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if let groupID = store.groupFilter,
                       let group = store.library.groups.first(where: { $0.id == groupID }) {
                        breadcrumb(group)
                    } else if !store.library.groups.isEmpty {
                        groupsSection
                    }
                    hostsSection
                }
                .padding(20)
            }
        }
        .onChange(of: store.searchFocusRequest) { _, _ in searchFocused = true }
        .alert("Nuevo grupo", isPresented: $creatingGroup) {
            TextField("Nombre", text: $newGroupName)
            Button("Crear") { createGroup() }
            Button("Cancelar", role: .cancel) { pendingGroupAlias = nil }
        }
        .sheet(isPresented: Binding(get: { editing != nil }, set: { if !$0 { editing = nil } })) {
            if let editing { HostEditorView(mode: editing) }
        }
        .confirmationDialog(
            "¿Eliminar \(deletingAlias ?? "")?",
            isPresented: Binding(get: { deletingAlias != nil }, set: { if !$0 { deletingAlias = nil } })
        ) {
            Button("Eliminar", role: .destructive) {
                if let alias = deletingAlias { store.deleteHost(alias) }
            }
        } message: {
            Text("Se quita de ~/.ssh/termhub.conf.")
        }
    }

    // MARK: - Barra superior

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
            TextField("Buscar un host o ssh usuario@host[:puerto]", text: $store.search)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit(connectFromBar)
            Button("Conectar", action: connectFromBar)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.small)
                .disabled(store.search.trimmingCharacters(in: .whitespaces).isEmpty && store.selectedHost == nil)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 20)
        .padding(.top, 14)
    }

    private var actionsRow: some View {
        HStack(spacing: 10) {
            Button { editing = .new } label: { Label("Nuevo host", systemImage: "plus") }
            Button { pendingGroupAlias = nil; creatingGroup = true } label: {
                Label("Nuevo grupo", systemImage: "folder.badge.plus")
            }
            Button { store.openClaude() } label: { Label("Claude Code", systemImage: "sparkles") }
                .help("Abrir Claude Code en el servidor configurado (⌥⌘C)")
            Button { store.isClaudeSettingsOpen = true } label: { Image(systemName: "gearshape") }
                .help("Servidor y conexión de Claude Code")
            Spacer()
            Button { store.reloadHosts() } label: { Image(systemName: "arrow.clockwise") }
                .help("Recargar ~/.ssh/config")
            Picker("", selection: $gridLayout) {
                Image(systemName: "square.grid.2x2").tag(true)
                Image(systemName: "list.bullet").tag(false)
            }
            .pickerStyle(.segmented)
            .frame(width: 80)
        }
        .buttonStyle(.bordered)
        .controlSize(.regular)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    // MARK: - Secciones

    private func breadcrumb(_ group: HostGroup) -> some View {
        HStack(spacing: 6) {
            Button("Hosts") { store.groupFilter = nil }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.accent)
            Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(Theme.secondaryText)
            Text(group.name)
        }
        .font(.system(size: 15, weight: .semibold))
    }

    private var groupsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Grupos")
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(store.library.groups) { group in
                    GroupCard(group: group, count: store.hostCount(in: group))
                        .onTapGesture { store.groupFilter = group.id }
                        .contextMenu {
                            Button("Eliminar grupo", role: .destructive) { store.deleteGroup(group.id) }
                        }
                }
            }
        }
    }

    private var hostsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                sectionTitle("Hosts")
                Spacer()
                sourceLegend
            }
            if store.visibleHosts.isEmpty {
                Text(store.hosts.isEmpty ? "No hay hosts en ~/.ssh/config." : "Ningún host coincide.")
                    .foregroundStyle(Theme.secondaryText)
            } else if gridLayout {
                LazyVGrid(columns: columns, spacing: 12) { hostCards }
            } else {
                LazyVStack(spacing: 6) { hostCards }
            }
        }
    }

    private var hostCards: some View {
        ForEach(store.visibleHosts) { host in
            HostCard(
                host: host,
                os: store.library.metadata(for: host.alias).os,
                isSelected: store.selectedHost == host.alias,
                source: HostSource(inTermHub: store.managedHost(host.alias) != nil,
                                   inConfig: store.configAliases.contains(host.alias))
            )
            .onTapGesture(count: 2) { store.open(host) }
            .simultaneousGesture(TapGesture().onEnded { store.selectedHost = host.alias })
            .contextMenu { hostMenu(host) }
        }
    }

    @ViewBuilder
    private func hostMenu(_ host: SSHHost) -> some View {
        let meta = store.library.metadata(for: host.alias)
        Button("Conectar") { store.open(host) }
        Button("Copiar alias") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(host.alias, forType: .string)
        }
        if let managed = store.managedHost(host.alias) {
            Button("Editar…") { editing = .edit(managed) }
            Button("Eliminar…", role: .destructive) { deletingAlias = host.alias }
        } else {
            Button("Importar a TermHub…") { editing = .importing(host) }
        }
        Divider()
        Menu("Grupo") {
            Toggle("Sin grupo", isOn: binding(meta.groupID == nil) { store.assign(host.alias, to: nil) })
            ForEach(store.library.groups) { group in
                Toggle(group.name, isOn: binding(meta.groupID == group.id) { store.assign(host.alias, to: group.id) })
            }
            Divider()
            Button("Nuevo grupo…") { pendingGroupAlias = host.alias; creatingGroup = true }
        }
        Menu("Sistema operativo") {
            Toggle("Genérico", isOn: binding(meta.os == nil) { store.setOS(nil, for: host.alias) })
            ForEach(HostOS.allCases, id: \.self) { os in
                Toggle(os.displayName, isOn: binding(meta.os == os) { store.setOS(os, for: host.alias) })
            }
        }
    }

    // MARK: - Acciones

    private func connectFromBar() {
        if store.search.trimmingCharacters(in: .whitespaces).isEmpty,
           let alias = store.selectedHost,
           let host = store.hosts.first(where: { $0.alias == alias }) {
            store.open(host)
        } else {
            store.quickConnect()
        }
    }

    private func createGroup() {
        if let id = store.createGroup(named: newGroupName), let alias = pendingGroupAlias {
            store.assign(alias, to: id)
        }
        newGroupName = ""
        pendingGroupAlias = nil
    }

    /// Qué significa el ícono de la esquina de cada host.
    private var sourceLegend: some View {
        HStack(spacing: 12) {
            ForEach([HostSource.termhub, .sshConfig, .both], id: \.symbol) { source in
                Label {
                    Text(source == .termhub ? "TermHub" : source == .sshConfig ? "~/.ssh/config" : "Importado")
                } icon: {
                    Image(systemName: source.symbol).foregroundStyle(source.tint)
                }
                .help(source.help)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Theme.secondaryText)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 15, weight: .semibold))
    }

    /// Toggle de menú que solo actúa al marcarse (selección exclusiva).
    private func binding(_ isOn: Bool, select: @escaping () -> Void) -> Binding<Bool> {
        Binding(get: { isOn }, set: { if $0 { select() } })
    }
}
