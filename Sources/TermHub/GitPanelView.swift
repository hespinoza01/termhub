import SwiftUI
import TermHubCore

/// Subtab Git del panel lateral: rama, commit, cambios por sección e historial con grafo.
struct GitPanelView: View {
    @ObservedObject var model: GitPanelModel
    /// Solo la pestaña visible responde a ⌘↩.
    let isActive: Bool
    @State private var collapsed: Set<String> = []
    @State private var hovered: String?

    var body: some View {
        VStack(spacing: 0) {
            switch model.phase {
            case .unavailable:
                placeholder("Esta sesión no permite usar git.", symbol: "arrow.triangle.branch")
            case .notRepository:
                placeholder("Esta carpeta no es un repositorio git.", symbol: "arrow.triangle.branch")
            case .failed(let message) where model.repository == nil:
                placeholder(message, symbol: "exclamationmark.triangle")
            case .idle, .loading where model.repository == nil:
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            default:
                repository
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
    }

    // MARK: Repo

    private var repository: some View {
        VStack(spacing: 0) {
            branchHeader
            if let error = model.actionError { errorBanner(error) { model.actionError = nil } }
            if let error = model.refreshError { errorBanner(error) { model.dismissRefreshError() } }
            if case .failed(let message) = model.phase { errorBanner(message, dismiss: nil) }
            commitBox
            Divider().overlay(Color.black.opacity(0.4))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1, pinnedViews: []) {
                    let status = model.status
                    if !status.conflicts.isEmpty {
                        section("conflicts", "Conflictos de fusión", files: status.conflicts, staged: false)
                    }
                    if !status.staged.isEmpty {
                        section("staged", "Cambios preparados", files: status.staged, staged: true)
                    }
                    section("changes", "Cambios", files: status.unstaged, staged: false)
                    historySection
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
        }
    }

    private var branchHeader: some View {
        let status = model.status
        return HStack(spacing: 4) {
            Image(systemName: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(Theme.accent)
            Text(status.branch ?? "HEAD desacoplado \(status.head.map { String($0.prefix(7)) } ?? "")")
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.repository?.root ?? "")
            if status.ahead > 0 || status.behind > 0 {
                Text("↑\(status.ahead) ↓\(status.behind)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(Theme.secondaryText)
                    .help("\(status.ahead) commit(s) por enviar, \(status.behind) por traer de \(status.upstream ?? "")")
            }
            Spacer(minLength: 4)
            if let busy = model.busy {
                ProgressView().controlSize(.mini).help(busy)
            }
            iconButton("arrow.triangle.2.circlepath", help: "Obtener (fetch)", disabled: model.busy != nil) { model.fetch() }
            iconButton("arrow.down", help: "Traer (pull, solo avance rápido)",
                       disabled: model.busy != nil || status.upstream == nil) { model.pull() }
            iconButton("arrow.up", help: status.upstream == nil ? "Publicar la rama en origin (push -u)" : "Enviar (push)",
                       disabled: model.busy != nil || status.branch == nil) { model.push() }
            iconButton("arrow.clockwise", help: "Recargar") { model.refresh() }
        }
        .foregroundStyle(.white.opacity(0.9))
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var commitBox: some View {
        VStack(spacing: 6) {
            TextField("Mensaje (⌘↩ para confirmar en «\(model.status.branch ?? "HEAD")»)", text: $model.message, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .lineLimit(1...6)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 5).fill(Theme.field))
            Button { model.commit() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "checkmark")
                    Text(model.busy == "Confirmando…" ? "Confirmando…" : "Confirmar")
                }
                .font(.system(size: 12, weight: .semibold))
                .frame(maxWidth: .infinity)
                .frame(height: 24)
                .background(RoundedRectangle(cornerRadius: 5).fill(model.canCommit ? Theme.accent : Theme.card))
                .foregroundStyle(model.canCommit ? .white : Theme.secondaryText)
            }
            .buttonStyle(.plain)
            .disabled(!model.canCommit)
            .help(model.status.staged.isEmpty ? "Sin cambios preparados: se ofrecerá preparar todos" : "Confirmar lo preparado")
            .background {
                // Atajo solo en la pestaña visible (las ocultas siguen montadas).
                if isActive {
                    Button("") { model.commit() }
                        .keyboardShortcut(.return, modifiers: .command)
                        .opacity(0)
                        .frame(width: 0, height: 0)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
    }

    private func errorBanner(_ text: String, dismiss: (() -> Void)?) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if let dismiss {
                Button(action: dismiss) { Image(systemName: "xmark") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.secondaryText)
            }
        }
        .font(.system(size: 11))
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 5).fill(Theme.card))
        .padding(.horizontal, 8)
        .padding(.bottom, 6)
    }

    // MARK: Secciones

    @ViewBuilder
    private func section(_ id: String, _ title: String, files: [GitFileChange], staged: Bool) -> some View {
        let isCollapsed = collapsed.contains(id)
        HStack(spacing: 4) {
            sectionTitle(id, title, collapsed: isCollapsed)
            if files.count > 0 {
                if staged {
                    iconButton("minus", help: "Quitar todos de preparados") { model.unstage(files) }
                } else if id == "changes" {
                    iconButton("arrow.uturn.backward", help: "Descartar todos los cambios") { model.discard(files) }
                    iconButton("plus", help: "Preparar todos") { model.stageAll() }
                }
                countBadge(files.count)
            }
        }
        .padding(.top, 4)
        if !isCollapsed {
            if files.isEmpty, id == "changes" {
                Text("Sin cambios").font(.system(size: 11)).foregroundStyle(Theme.secondaryText).padding(.leading, 22)
            }
            ForEach(files.prefix(GitPanelModel.rowLimit)) { file in
                changeRow(file, staged: staged)
            }
            if files.count > GitPanelModel.rowLimit {
                Text("y \(files.count - GitPanelModel.rowLimit) más…")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondaryText).padding(.leading, 22)
            }
        }
    }

    private func sectionTitle(_ id: String, _ title: String, collapsed isCollapsed: Bool) -> some View {
        Button {
            if isCollapsed { collapsed.remove(id) } else { collapsed.insert(id) }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down").font(.system(size: 9)).frame(width: 12)
                Text(title).font(.system(size: 11, weight: .semibold))
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.secondaryText)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func countBadge(_ count: Int) -> some View {
        Text("\(count)")
            .font(.system(size: 9, weight: .bold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(Theme.cardHover))
            .foregroundStyle(.white.opacity(0.8))
    }

    private func changeRow(_ file: GitFileChange, staged: Bool) -> some View {
        let rowID = (staged ? "s:" : "w:") + file.path
        let letter = file.letter(staged: staged)
        return HStack(spacing: 6) {
            Image(systemName: "doc").font(.system(size: 11)).foregroundStyle(Theme.secondaryText).frame(width: 14)
            Text(file.name)
                .font(.system(size: 12))
                .strikethrough(letter == "D")
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            Text(file.folder)
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer(minLength: 2)
            if hovered == rowID {
                if letter != "D" {
                    iconButton("doc.text", help: "Abrir archivo") { open(file) }
                }
                if staged {
                    iconButton("minus", help: "Quitar de preparados") { model.unstage([file]) }
                } else if !file.isConflicted {
                    iconButton("arrow.uturn.backward", help: "Descartar cambios") { model.discard([file]) }
                    iconButton("plus", help: "Preparar") { model.stage([file]) }
                } else {
                    iconButton("plus", help: "Marcar como resuelto (preparar)") { model.stage([file]) }
                }
            }
            Text(String(letter))
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .foregroundStyle(Self.color(for: letter))
                .frame(width: 12)
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovered == rowID ? Theme.card : .clear))
        .contentShape(Rectangle())
        .onHover { inside in
            if inside { hovered = rowID } else if hovered == rowID { hovered = nil }
        }
        .onTapGesture { showChanges(file, staged: staged) }
        .help(file.originalPath.map { "\($0) → \(file.path)" } ?? file.path)
        .contextMenu {
            Button("Ver cambios") { showChanges(file, staged: staged) }
            if letter != "D" { Button("Abrir archivo") { open(file) } }
            Divider()
            if staged {
                Button("Quitar de preparados") { model.unstage([file]) }
            } else {
                Button(file.isConflicted ? "Marcar como resuelto" : "Preparar") { model.stage([file]) }
                if !file.isConflicted {
                    Button(file.isUntracked ? "Borrar archivo…" : "Descartar cambios…") { model.discard([file]) }
                }
            }
            Divider()
            Button("Copiar ruta relativa") { model.copy(file.path, notice: "Ruta relativa copiada.") }
            if let absolute = model.absolutePath(of: file) {
                Button("Copiar ruta absoluta") { model.copy(absolute, notice: "Ruta absoluta copiada.") }
            }
        }
    }

    private func open(_ file: GitFileChange) {
        if let path = model.absolutePath(of: file) { model.openFile?(path) }
    }

    private func showChanges(_ file: GitFileChange, staged: Bool) {
        if let show = model.showChanges { show(file, staged) } else { open(file) }
    }

    static func color(for letter: Character) -> Color {
        switch letter {
        case "M", "T": Color(hex: 0xE2C08D)
        case "A", "U", "?": Color(hex: 0x73C991)
        case "D", "!": Color(hex: 0xF14C4C)
        case "R", "C": Color(hex: 0x4FC1FF)
        default: Theme.secondaryText
        }
    }

    // MARK: Historial

    @ViewBuilder
    private var historySection: some View {
        let isCollapsed = collapsed.contains("history")
        HStack(spacing: 4) {
            sectionTitle("history", "Historial", collapsed: isCollapsed)
        }
        .padding(.top, 8)
        if !isCollapsed {
            if model.commits.isEmpty {
                Text(model.status.head == nil ? "Todavía no hay commits." : "Cargando…")
                    .font(.system(size: 11)).foregroundStyle(Theme.secondaryText).padding(.leading, 22)
            }
            ForEach(Array(zip(model.commits, model.graph).enumerated()), id: \.element.0.id) { _, pair in
                CommitRow(commit: pair.0, row: pair.1)
                    .onTapGesture { model.copy(pair.0.hash, notice: "Hash \(pair.0.shortHash) copiado.") }
                    .contextMenu {
                        Button("Copiar hash") { model.copy(pair.0.hash, notice: "Hash \(pair.0.shortHash) copiado.") }
                        Button("Copiar mensaje") { model.copy(pair.0.subject, notice: "Mensaje copiado.") }
                    }
            }
        }
    }

    // MARK: Comunes

    private func iconButton(_ symbol: String, help: String, disabled: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11)).frame(width: 20, height: 20)
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.secondaryText)
        .disabled(disabled)
        .help(help)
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

/// Un commit del historial con su tramo del grafo.
private struct CommitRow: View {
    let commit: GitCommit
    let row: GitGraphRow
    @State private var hovering = false

    static let lane: CGFloat = 12
    static let height: CGFloat = 24
    static let palette: [Color] = [Color(hex: 0x19AAD8), Color(hex: 0xE2C08D), Color(hex: 0xC586C0),
                                   Color(hex: 0x73C991), Color(hex: 0xF14C4C), Color(hex: 0x4FC1FF)]
    static let dates: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "es")
        formatter.unitsStyle = .short
        return formatter
    }()

    var body: some View {
        HStack(spacing: 6) {
            graph
                .frame(width: CGFloat(min(row.width, 8)) * Self.lane + 4, height: Self.height)
            ForEach(chips, id: \.self) { chip in
                Text(chip)
                    .font(.system(size: 9, weight: .semibold))
                    .lineLimit(1)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Theme.tabSelected))
                    .foregroundStyle(.white)
            }
            Text(commit.subject)
                .font(.system(size: 12, weight: commit.refs.contains { $0.hasPrefix("HEAD") } ? .semibold : .regular))
                .foregroundStyle(.white.opacity(0.9))
                .lineLimit(1)
            Text(commit.author)
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
        .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Theme.card : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help("\(commit.shortHash) · \(commit.author) · \(Self.dates.localizedString(for: commit.date, relativeTo: Date()))\n\(commit.subject)")
    }

    /// `HEAD -> main` → `main`; `tag: v1` → `v1`. Máximo tres.
    private var chips: [String] {
        commit.refs.compactMap { ref -> String? in
            if ref == "HEAD" { return nil }
            if ref.hasPrefix("HEAD -> ") { return String(ref.dropFirst(8)) }
            if ref.hasPrefix("tag: ") { return "🏷 " + ref.dropFirst(5) }
            return ref
        }
        .prefix(3)
        .map { $0 }
    }

    private var graph: some View {
        Canvas { context, size in
            let mid = size.height / 2
            func x(_ column: Int) -> CGFloat { Self.lane / 2 + CGFloat(column) * Self.lane + 2 }
            func color(_ column: Int) -> Color { Self.palette[column % Self.palette.count] }
            func stroke(_ path: Path, _ column: Int) {
                context.stroke(path, with: .color(color(column)), lineWidth: 1.5)
            }
            for column in row.passing {
                stroke(Path { $0.move(to: CGPoint(x: x(column), y: 0)); $0.addLine(to: CGPoint(x: x(column), y: size.height)) },
                       column)
            }
            for column in row.incoming {
                stroke(Path { path in
                    path.move(to: CGPoint(x: x(column), y: 0))
                    path.addQuadCurve(to: CGPoint(x: x(row.column), y: mid), control: CGPoint(x: x(column), y: mid))
                }, column)
            }
            for column in row.outgoing {
                stroke(Path { path in
                    path.move(to: CGPoint(x: x(row.column), y: mid))
                    path.addQuadCurve(to: CGPoint(x: x(column), y: size.height), control: CGPoint(x: x(column), y: mid))
                }, column)
            }
            let node = CGRect(x: x(row.column) - 4, y: mid - 4, width: 8, height: 8)
            context.fill(Path(ellipseIn: node), with: .color(color(row.column)))
            if commit.parents.count > 1 {
                context.fill(Path(ellipseIn: node.insetBy(dx: 2, dy: 2)), with: .color(Theme.sidebar))
            }
        }
    }
}
