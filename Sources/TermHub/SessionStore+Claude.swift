import Foundation
import TermHubCore

extension SessionStore {
    // MARK: - Proyectos de Claude Code

    func saveClaudeProject(_ project: ClaudeProject) {
        var project = project
        let name = project.tmuxName(1, base: claudeConfig)
        if let index = claudeProjects.firstIndex(where: { $0.id == project.id }) {
            let old = claudeProjects[index]
            // Cambió la carpeta: las sesiones anotadas eran de la otra.
            if !old.hasSameFolder(as: project) {
                retire(old)
                project = ClaudeProject(id: project.id, name: project.name, directory: project.directory)
                project.start(after: retiredNumber(name))
            }
            claudeProjects[index] = project
        } else {
            project.start(after: retiredNumber(name))
            claudeProjects.append(project)
        }
    }

    func deleteClaudeProject(_ id: UUID) {
        guard let project = claudeProjects.first(where: { $0.id == id }) else { return }
        retire(project)
        claudeProjects.removeAll { $0.id == id }
    }

    /// La sesión solo se anota si la pestaña llegó a abrirse.
    func newClaudeSession(_ id: UUID) {
        guard let index = claudeProjects.firstIndex(where: { $0.id == id }) else { return }
        let number = claudeProjects[index].nextSessionNumber
        if openClaude(project: id, number: number) { claudeProjects[index].addSession() }
    }

    func removeClaudeSession(_ id: UUID, number: Int) {
        guard let index = claudeProjects.firstIndex(where: { $0.id == id }) else { return }
        forgetStyle(claudeProjects[index].tmuxName(number, base: claudeConfig))
        claudeProjects[index].removeSession(number)
    }

    /// Guarda hasta qué número llegó la carpeta y olvida nombres y colores de sus sesiones.
    private func retire(_ project: ClaudeProject) {
        let name = project.tmuxName(1, base: claudeConfig)
        var counters = UserDefaults.standard.dictionary(forKey: ClaudeProject.countersKey) as? [String: Int] ?? [:]
        counters[name] = max(counters[name] ?? 0, project.nextSessionNumber - 1)
        UserDefaults.standard.set(counters, forKey: ClaudeProject.countersKey)
        for number in project.sessions { forgetStyle(project.tmuxName(number, base: claudeConfig)) }
    }

    private func retiredNumber(_ name: String) -> Int {
        (UserDefaults.standard.dictionary(forKey: ClaudeProject.countersKey) as? [String: Int])?[name] ?? 0
    }

    private func forgetStyle(_ session: String) {
        tabStyles[claudeStyleKey(session)] = nil
    }

    func claudeSessionTitle(_ project: ClaudeProject, _ number: Int) -> String {
        let key = claudeStyleKey(project.tmuxName(number, base: claudeConfig))
        return tabStyles[key]?.title ?? defaultTitle(project, number)
    }

    /// Si esa sesión ya tiene pestaña, va a ella: dos pestañas sobre la misma sesión
    /// de tmux solo se espejan.
    @discardableResult
    func openClaude(project id: UUID, number: Int) -> Bool {
        guard let project = claudeProjects.first(where: { $0.id == id }) else { return false }
        // Los ajustes pueden haber cambiado después de guardar el proyecto.
        if let problem = project.problem(among: claudeProjects, base: claudeConfig) {
            lastError = problem
            return false
        }
        let session = project.tmuxName(number, base: claudeConfig)
        return startClaude(project.config(from: claudeConfig), session: session, title: defaultTitle(project, number))
    }

    func claudeStyleKey(_ session: String) -> String { "claude:\(claudeConfig.hostAlias):\(session)" }

    private func defaultTitle(_ project: ClaudeProject, _ number: Int) -> String {
        number <= 1 ? project.name : "\(project.name) \(number)"
    }

    // MARK: - Nombre y color de pestañas

    func setTitle(_ title: String, of id: UUID) {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        let original = sessions.first { $0.id == id }?.title
        updateStyle(of: id) { $0.title = trimmed.isEmpty || trimmed == original ? nil : String(trimmed.prefix(40)) }
    }

    func setColor(_ color: TabColor?, of id: UUID) {
        updateStyle(of: id) { $0.color = color }
    }

    private func updateStyle(of id: UUID, _ edit: (inout TabStyle) -> Void) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        objectWillChange.send()
        edit(&session.style)
        // Solo las sesiones de Claude tienen identidad estable entre aperturas.
        if let key = session.styleKey { tabStyles[key] = session.style.isEmpty ? nil : session.style }
    }
}
