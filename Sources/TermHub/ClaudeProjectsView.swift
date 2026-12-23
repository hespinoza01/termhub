import SwiftUI
import TermHubCore

/// Sección «Claude Code» del dashboard: proyectos del servidor y sus sesiones de tmux.
struct ClaudeProjectsView: View {
    @EnvironmentObject private var store: SessionStore
    @State private var editing: ClaudeProject?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if store.claudeProjects.isEmpty {
                        Text("Todavía no hay proyectos. Agrega uno con la ruta que tiene en el servidor.")
                            .foregroundStyle(Theme.secondaryText)
                    }
                    ForEach(store.claudeProjects) { card($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
            }
        }
        .sheet(item: $editing) { ClaudeProjectEditor(project: $0) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Button { editing = ClaudeProject(name: "", directory: "") } label: {
                Label("Nuevo proyecto", systemImage: "plus")
            }
            Button { store.openClaude() } label: { Label("Sesión general", systemImage: "sparkles") }
                .help("Abrir con el directorio de los ajustes (⌥⌘C)")
            Button { store.isClaudeSettingsOpen = true } label: { Image(systemName: "gearshape") }
                .help("Servidor y conexión de Claude Code")
            Spacer()
            Text(store.claudeConfig.hostAlias.isEmpty ? "Sin servidor" : "Servidor: \(store.claudeConfig.hostAlias)")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
        }
        .buttonStyle(.bordered)
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private func card(_ project: ClaudeProject) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(project.name).font(.system(size: 14, weight: .semibold))
                    Text(project.directory.isEmpty ? "~" : project.directory)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.secondaryText)
                }
                Spacer()
                Button { store.newClaudeSession(project.id) } label: { Label("Nueva sesión", systemImage: "plus") }
                Menu {
                    Button("Editar…") { editing = project }
                    Button("Eliminar proyecto", role: .destructive) { store.deleteClaudeProject(project.id) }
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
            }
            ForEach(project.sessions, id: \.self) { number in
                HStack(spacing: 8) {
                    Image(systemName: "terminal").foregroundStyle(Theme.secondaryText)
                    Text(store.claudeSessionTitle(project, number))
                    Text(project.tmuxName(number, base: store.claudeConfig))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Theme.secondaryText)
                    Spacer()
                    Button("Abrir") { store.openClaude(project: project.id, number: number) }
                    Button { store.removeClaudeSession(project.id, number: number) } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .help("Quitar de la lista (la sesión tmux sigue en el servidor)")
                }
            }
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 10))
    }
}

private struct ClaudeProjectEditor: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: SessionStore
    @State var project: ClaudeProject

    private var problem: String? { project.problem(among: store.claudeProjects, base: store.claudeConfig) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Proyecto de Claude Code").font(.title3.weight(.semibold))
            Form {
                TextField("Nombre", text: $project.name, prompt: Text("Mi API"))
                TextField("Directorio", text: $project.directory, prompt: Text("/root/code/mi-proyecto"))
            }
            .formStyle(.grouped)
            if let problem, !project.name.isEmpty { Text(problem).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Guardar") {
                    store.saveClaudeProject(project)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}
