import SwiftUI
import TermHubCore

/// Ajustes de «Claude Code remoto»: qué servidor (un host de `~/.ssh/config`) y cómo conectar.
/// Cambiar de servidor es elegir otro host aquí; nada más depende de un nombre fijo.
struct ClaudeSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var store: SessionStore
    @State private var draft = ClaudeRemoteConfig()
    @State private var copiesWithoutAsking = false

    private var aliases: [String] { store.hosts.map(\.alias) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Claude Code remoto").font(.title3.weight(.semibold))
            Form {
                Section {
                    Picker("Servidor", selection: $draft.hostAlias) {
                        if !aliases.contains(draft.hostAlias) {
                            Text(draft.hostAlias.isEmpty ? "Elige un servidor" : "\(draft.hostAlias) (no encontrado)")
                                .tag(draft.hostAlias)
                        }
                        ForEach(aliases, id: \.self) { Text($0).tag($0) }
                    }
                    Picker("Conexión", selection: $draft.transport) {
                        Text("Automática").tag(ClaudeRemoteConfig.Transport.auto)
                        Text("mosh (UDP)").tag(ClaudeRemoteConfig.Transport.mosh)
                        Text("ssh").tag(ClaudeRemoteConfig.Transport.ssh)
                    }
                } footer: {
                    Text(transportHelp).fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    TextField("Directorio", text: $draft.directory, prompt: Text("Vacío: el home. Ej. /root/code/mi-proyecto"))
                    TextField("Comando", text: $draft.command, prompt: Text("$HOME/.local/bin/claude"))
                    TextField("Sesión tmux", text: $draft.sessionName, prompt: Text("claude"))
                } header: {
                    Text("En el servidor")
                } footer: {
                    Text("Cada directorio tiene su propia sesión tmux: al volver a abrirlo se engancha a la que ya estaba, aunque hayas cerrado TermHub o se haya cortado la red.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Toggle("Copiar al portapapeles sin preguntar", isOn: $copiesWithoutAsking)
                        .disabled(draft.hostAlias.isEmpty)
                } footer: {
                    Text("Todo lo que corra en las sesiones de Claude de este servidor podrá reemplazar tu portapapeles sin aviso. Leerlo sigue pidiendo permiso.")
                        .fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    TextField("Puertos UDP", text: $draft.moshPorts, prompt: Text("60000:60010"))
                    TextField("Ruta de mosh", text: $draft.moshPath, prompt: Text("Automática"))
                } header: {
                    Text("mosh")
                } footer: {
                    Label(moshStatus.text, systemImage: moshStatus.symbol)
                        .foregroundStyle(moshStatus.found ? Theme.secondaryText : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            if let error = store.claudeError { Text(error).font(.callout).foregroundStyle(.orange) }
            ForEach(Array(Set(draft.issues.filter { $0 != .noHost }.map(\.message))).sorted(), id: \.self) {
                Text($0).font(.callout).foregroundStyle(.red)
            }
            HStack {
                Button("Restablecer") {
                    draft = ClaudeRemoteConfig(hostAlias: draft.hostAlias)
                }
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Guardar") { save() }.disabled(!draft.isValid)
                Button("Guardar y abrir") {
                    save()
                    store.openClaude()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draft.isValid)
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            draft = store.claudeConfig
            copiesWithoutAsking = ClipboardTrust.isTrusted(draft.hostAlias)
        }
        .onChange(of: draft.hostAlias) { _, host in copiesWithoutAsking = ClipboardTrust.isTrusted(host) }
        .onDisappear { store.claudeError = nil }
    }

    private func save() {
        store.saveClaudeConfig(draft)
        ClipboardTrust.set(copiesWithoutAsking, for: draft.hostAlias)
        dismiss()
    }

    private var moshStatus: (found: Bool, text: String, symbol: String) {
        if let mosh = ClaudeRemoteCommand.locateMosh(custom: draft.moshPath) {
            return (true, "mosh encontrado en \(mosh.mosh)", "checkmark.circle")
        }
        let wanted = draft.moshPath.isEmpty ? "No se encontró mosh en este Mac (brew install mosh)." : "No existe un mosh ejecutable en esa ruta."
        return (false, wanted + (draft.transport == .auto ? " La conexión automática usará ssh." : ""), "exclamationmark.triangle")
    }

    private var transportHelp: String {
        switch draft.transport {
        case .auto: "mosh si está instalado en este Mac; si no, ssh. Ambos corren Claude Code dentro de tmux en el servidor."
        case .mosh: "UDP: aguanta cortes de red, cambios de Wi-Fi y alta latencia. Los puertos UDP deben estar abiertos en el firewall del servidor. Sin panel de archivos."
        case .ssh: "TCP clásico: mantiene el panel de archivos, pero un corte de red cierra la conexión (la sesión tmux sigue viva en el servidor)."
        }
    }
}
