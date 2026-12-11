import AppKit
import SwiftUI
import TermHubCore

/// Sección Logs: actividad de la app (sesiones, transferencias, túneles, agente, archivos
/// y git) con filtros, búsqueda, exportación a texto y borrado.
struct LogsView: View {
    @ObservedObject var logs: LogService
    @State private var entries: [ActivityEntry] = []
    @State private var categories: Set<ActivityEntry.Category> = []
    @State private var level = LevelFilter.all
    @State private var search = ""
    @State private var expanded: Set<Int64> = []
    @State private var confirmingClear = false
    @State private var exportError: String?
    @State private var isExporting = false

    static let limit = 2_000

    enum LevelFilter: String, CaseIterable, Identifiable {
        case all = "Todos", warnings = "Advertencias y errores", errors = "Solo errores"
        var id: Self { self }
        var levels: Set<ActivityEntry.Level> {
            switch self {
            case .all: []
            case .warnings: [.warning, .error]
            case .errors: [.error]
            }
        }
    }

    private var filter: ActivityFilter {
        ActivityFilter(categories: categories, levels: level.levels, search: search)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            toolbar
            categoryBar
            if let message = exportError ?? logs.lastError {
                Text(message).font(.callout).foregroundStyle(.red).padding(.horizontal, 20).padding(.bottom, 6)
            }
            Divider()
            content
        }
        // Recarga al cambiar filtros o llegar algo nuevo; la búsqueda espera a que dejes de escribir.
        .task(id: ReloadKey(filter: filter, revision: logs.revision)) {
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            guard !Task.isCancelled else { return }
            let loaded = await logs.entries(filter, limit: Self.limit)
            guard !Task.isCancelled else { return }
            entries = loaded
        }
        .confirmationDialog("¿Borrar todo el registro?", isPresented: $confirmingClear) {
            Button("Borrar todo", role: .destructive) { Task { await logs.clear() } }
        } message: {
            Text("Se borran todas las entradas, no solo las filtradas. No se puede deshacer.")
        }
    }

    private struct ReloadKey: Equatable {
        let filter: ActivityFilter
        let revision: Int
    }

    // MARK: Barra

    private var toolbar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
                TextField("Buscar en mensajes, hosts y detalles", text: $search).textFieldStyle(.plain)
                if !search.isEmpty {
                    Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(Theme.secondaryText)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
            Picker("Nivel", selection: $level) {
                ForEach(LevelFilter.allCases) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .frame(width: 200)
            Button { export() } label: { Label(isExporting ? "Exportando…" : "Exportar…", systemImage: "square.and.arrow.up") }
                .disabled(entries.isEmpty || isExporting)
                .help("Guardar lo que se ve (con los filtros) en un archivo .txt")
            Button(role: .destructive) { confirmingClear = true } label: { Label("Borrar todo", systemImage: "trash") }
                .disabled(!logs.isAvailable)
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 8)
    }

    private var categoryBar: some View {
        HStack(spacing: 6) {
            chip("Todo", symbol: "line.3.horizontal.decrease", isOn: categories.isEmpty) { categories = [] }
            ForEach(ActivityEntry.Category.allCases, id: \.self) { category in
                chip(category.title, symbol: category.symbol, isOn: categories.contains(category)) {
                    if categories.contains(category) { categories.remove(category) } else { categories.insert(category) }
                }
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func chip(_ title: String, symbol: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 10)
                .frame(height: 24)
                .foregroundStyle(isOn ? .white : .white.opacity(0.75))
                .background(isOn ? Theme.tabSelected : Theme.card, in: Capsule())
                .overlay(Capsule().stroke(isOn ? Theme.accent : .clear, lineWidth: 1))
        }
        .buttonStyle(.plain)
    }

    // MARK: Lista

    @ViewBuilder
    private var content: some View {
        if entries.isEmpty {
            ContentUnavailableView {
                Label(isFiltered ? "Sin resultados" : "Sin actividad", systemImage: "list.bullet.rectangle")
            } description: {
                Text(isFiltered ? "Nada coincide con los filtros."
                     : "Aquí aparecen las sesiones, transferencias, túneles, firmas del agente y operaciones de archivos y git.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    ForEach(days, id: \.day) { group in
                        Section {
                            ForEach(group.entries) { entry in
                                LogRow(entry: entry, isExpanded: expanded.contains(entry.id))
                                    .onTapGesture {
                                        guard entry.detail != nil else { return }
                                        if expanded.contains(entry.id) { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
                                    }
                                    .contextMenu {
                                        Button("Copiar entrada") { copy(Self.text(for: [entry])) }
                                        if let subject = entry.subject { Button("Copiar «\(subject)»") { copy(subject) } }
                                        if let detail = entry.detail { Button("Copiar detalle") { copy(detail) } }
                                    }
                            }
                        } header: {
                            Text(group.day.formatted(.dateTime.weekday(.wide).day().month(.wide).year()).capitalized)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Theme.secondaryText)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 20)
                                .padding(.vertical, 6)
                                .background(Theme.window)
                        }
                    }
                    if entries.count == Self.limit {
                        Text("Se muestran las \(Self.limit) entradas más recientes. Usa los filtros o la búsqueda para ver otras.")
                            .font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                            .padding(.horizontal, 20).padding(.vertical, 10)
                    }
                }
            }
        }
    }

    private var isFiltered: Bool { !categories.isEmpty || level != .all || !search.isEmpty }

    /// Entradas agrupadas por día (local), en el orden en que llegan (más nuevas primero).
    private var days: [(day: Date, entries: [ActivityEntry])] {
        let calendar = Calendar.current
        var groups: [(day: Date, entries: [ActivityEntry])] = []
        for entry in entries {
            let day = calendar.startOfDay(for: entry.at)
            if groups.last?.day == day { groups[groups.count - 1].entries.append(entry) } else { groups.append((day, [entry])) }
        }
        return groups
    }

    // MARK: Acciones

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func export() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "termhub-logs-\(Date().formatted(.iso8601.year().month().day())).txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let filter = filter
        isExporting = true
        Task {
            // Todo lo que coincide con los filtros, no solo lo que cabe en pantalla. El texto
            // se arma y se escribe fuera del hilo principal (pueden ser 20 000 filas).
            let all = await logs.entries(filter, limit: ActivityLog.maxRows)
            let result = await Task.detached { () -> String? in
                do {
                    try Data(Self.text(for: all).utf8).write(to: url, options: .atomic)
                    return nil
                } catch {
                    return "No se pudo exportar: \(error.localizedDescription)"
                }
            }.value
            exportError = result
            isExporting = false
        }
    }

    /// Una entrada por línea; el detalle va debajo, sangrado.
    nonisolated static func text(for entries: [ActivityEntry]) -> String {
        let format = Date.VerbatimFormatStyle(
            format: "\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
            timeZone: .current, calendar: Calendar(identifier: .gregorian))
        return entries.map { entry in
            var line = "\(entry.at.formatted(format))  \(entry.level.rawValue.uppercased().padding(toLength: 7, withPad: " ", startingAt: 0))"
                + " \(entry.category.title)"
            if let subject = entry.subject { line += "  [\(subject)]" }
            line += "  \(entry.message)"
            if let detail = entry.detail {
                line += "\n" + detail.split(separator: "\n", omittingEmptySubsequences: false).map { "    " + $0 }.joined(separator: "\n")
            }
            return line
        }.joined(separator: "\n") + "\n"
    }
}

private struct LogRow: View {
    let entry: ActivityEntry
    let isExpanded: Bool
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(entry.at.formatted(date: .omitted, time: .standard))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 70, alignment: .leading)
                Image(systemName: entry.level.symbol).foregroundStyle(entry.level.color).frame(width: 14)
                Label(entry.category.title, systemImage: entry.category.symbol)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.secondaryText)
                    .frame(width: 120, alignment: .leading)
                if let subject = entry.subject {
                    Text(subject).font(.system(size: 12, weight: .medium)).lineLimit(1)
                }
                Text(entry.message).font(.system(size: 12)).lineLimit(isExpanded ? nil : 1)
                Spacer(minLength: 0)
                if entry.detail != nil {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9)).foregroundStyle(Theme.secondaryText)
                }
            }
            if isExpanded, let detail = entry.detail {
                Text(detail)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Theme.card, in: RoundedRectangle(cornerRadius: 6))
                    .padding(.leading, 104)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 5)
        .background(hovering ? Theme.card.opacity(0.6) : .clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

extension ActivityEntry.Category {
    var title: String {
        switch self {
        case .connection: "Conexiones"
        case .transfer: "Transferencias"
        case .tunnel: "Túneles"
        case .agent: "Agente"
        case .files: "Archivos"
        case .git: "Git"
        }
    }

    var symbol: String {
        switch self {
        case .connection: "network"
        case .transfer: "arrow.up.arrow.down"
        case .tunnel: "point.3.connected.trianglepath.dotted"
        case .agent: "key.fill"
        case .files: "folder"
        case .git: "arrow.triangle.branch"
        }
    }
}

extension ActivityEntry.Level {
    var symbol: String {
        switch self {
        case .info: "info.circle"
        case .warning: "exclamationmark.triangle.fill"
        case .error: "xmark.octagon.fill"
        }
    }

    var color: Color {
        switch self {
        case .info: Theme.secondaryText
        case .warning: .orange
        case .error: .red
        }
    }
}
