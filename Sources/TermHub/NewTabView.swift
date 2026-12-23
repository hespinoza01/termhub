import SwiftUI
import TermHubCore

/// Pestaña nueva: buscar un host (o una pestaña abierta) y abrirlo con Enter, conexiones
/// recientes, o una terminal local.
struct NewTabView: View {
    @EnvironmentObject private var store: SessionStore
    @State private var query = ""
    @State private var highlighted: Item?
    @FocusState private var searchFocused: Bool

    enum Item: Hashable {
        case tab(UUID)
        case host(String)
    }

    private struct Section: Identifiable {
        let title: String
        let items: [Item]
        var id: String { title }
    }

    var body: some View {
        VStack(spacing: 16) {
            searchField
            VStack(alignment: .leading, spacing: 8) {
                header
                list
            }
            .padding(12)
            .background(Theme.sidebar, in: RoundedRectangle(cornerRadius: 12))
        }
        .frame(maxWidth: 720)
        .padding(.horizontal, 24)
        .padding(.top, 40)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Theme.window)
        .onAppear {
            highlighted = allItems.first
            // Después del ciclo actual: la terminal anterior todavía tiene el foco de AppKit.
            Task { @MainActor in searchFocused = true }
        }
        .onChange(of: query) { _, _ in highlighted = allItems.first }
        // Una sesión que se cierra o un host borrado no deben quedar resaltados.
        .onChange(of: allItems) { _, items in
            if let highlighted, items.contains(highlighted) { return }
            highlighted = items.first
        }
    }

    // MARK: Partes

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
            TextField("Buscar hosts o pestañas", text: $query)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { activate(highlighted) }
                .onKeyPress(.downArrow) { move(1); return .handled }
                .onKeyPress(.upArrow) { move(-1); return .handled }
                .onKeyPress(.escape) { store.closeLauncher(); return .handled }
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.accent.opacity(searchFocused ? 1 : 0), lineWidth: 1))
    }

    private var header: some View {
        HStack {
            // El título de la primera sección va aquí, junto al botón.
            Text(sections.first?.title ?? (needle.isEmpty ? "Hosts" : "Resultados"))
                .font(.headline)
            Spacer()
            Button { store.openClaude() } label: {
                Label("Claude Code", systemImage: "sparkles")
            }
            .help("Abrir Claude Code en el servidor configurado (⌥⌘C)")
            Button { store.isClaudeSettingsOpen = true } label: {
                Image(systemName: "gearshape")
            }
            .help("Servidor y conexión de Claude Code")
            Button { store.newLocalTab() } label: {
                Label("Terminal local", systemImage: "terminal")
            }
            .help("Abrir una terminal en este Mac (⇧⌘T)")
        }
        .padding(.horizontal, 4)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(sections) { section in
                        if section.id != sections.first?.id {
                            Text(section.title)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(Theme.secondaryText)
                                .padding(.horizontal, 8)
                                .padding(.top, 8)
                        }
                        ForEach(section.items, id: \.self) { item in
                            row(item).id(item)
                        }
                    }
                    if allItems.isEmpty {
                        Text(store.hosts.isEmpty ? "Todavía no hay hosts. Agrégalos en la pestaña Hosts."
                                                 : "Nada coincide con «\(query)».")
                            .foregroundStyle(Theme.secondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    }
                }
            }
            .onChange(of: highlighted) { _, item in
                if let item { proxy.scrollTo(item) }
            }
        }
    }

    @ViewBuilder
    private func row(_ item: Item) -> some View {
        let isHighlighted = item == highlighted
        Button { activate(item) } label: {
            HStack(spacing: 10) {
                switch item {
                case .tab(let id):
                    Image(systemName: "terminal")
                        .frame(width: 27, height: 27)
                        .background(Theme.tabSelected, in: RoundedRectangle(cornerRadius: 6))
                    Text(store.sessions.first { $0.id == id }?.displayTitle ?? "")
                    Spacer()
                    Text("Pestaña abierta").foregroundStyle(Theme.secondaryText)
                case .host(let alias):
                    OSIconTile(os: store.library.metadata(for: alias).os)
                        .scaleEffect(0.7)
                        .frame(width: 27, height: 27)
                    Text(alias)
                    Spacer()
                    Text(detail(for: alias)).foregroundStyle(Theme.secondaryText).lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 40)
            .contentShape(Rectangle())
            .background(isHighlighted ? Theme.cardHover : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .onHover { if $0 { highlighted = item } }
    }

    // MARK: Datos

    private var sections: [Section] {
        if needle.isEmpty {
            let recent = recentItems
            let rest = store.hosts.map(\.alias).filter { !store.recentAliases.contains($0) }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map(Item.host)
            return [Section(title: recent.isEmpty ? "Hosts" : "Conexiones recientes", items: recent),
                    Section(title: "Todos los hosts", items: rest)].filter { !$0.items.isEmpty }
        }
        let tabs = store.sessions.filter { matches($0.displayTitle) }.map { Item.tab($0.id) }
        let hosts = store.hosts.filter { host in
            [host.alias, host.hostName, host.user, groupName(host.alias)].contains { $0.map(matches) ?? false }
        }
        // Primero los recientes, luego alfabético.
        let ranked = hosts.map(\.alias).sorted { a, b in
            let (ra, rb) = (store.recentAliases.firstIndex(of: a) ?? .max, store.recentAliases.firstIndex(of: b) ?? .max)
            return ra != rb ? ra < rb : a.localizedStandardCompare(b) == .orderedAscending
        }
        return [Section(title: "Pestañas abiertas", items: tabs),
                Section(title: "Hosts", items: ranked.map(Item.host))].filter { !$0.items.isEmpty }
    }

    private var recentItems: [Item] {
        let known = Set(store.hosts.map(\.alias))
        return store.recentAliases.filter(known.contains).map(Item.host)
    }

    private var allItems: [Item] { sections.flatMap(\.items) }

    private func matches(_ text: String) -> Bool {
        text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    private var needle: String { query.trimmingCharacters(in: .whitespaces) }

    private func groupName(_ alias: String) -> String? {
        guard let id = store.library.metadata(for: alias).groupID else { return nil }
        return store.library.groups.first { $0.id == id }?.name
    }

    /// Grupo del host; sin grupo, `usuario@servidor`.
    private func detail(for alias: String) -> String {
        if let group = groupName(alias) { return group }
        guard let host = store.hosts.first(where: { $0.alias == alias }) else { return "" }
        return [host.user, host.hostName].compactMap { $0 }.joined(separator: "@")
    }

    // MARK: Acciones

    private func move(_ offset: Int) {
        let items = allItems
        guard !items.isEmpty else { return }
        let index = highlighted.flatMap(items.firstIndex) ?? -offset
        highlighted = items[min(max(index + offset, 0), items.count - 1)]
    }

    private func activate(_ item: Item?) {
        switch item {
        case .tab(let id): store.switchFromLauncher(to: id)
        case .host(let alias):
            guard let host = store.hosts.first(where: { $0.alias == alias }) else { return }
            store.openFromLauncher(host)
        case nil: break
        }
    }
}
