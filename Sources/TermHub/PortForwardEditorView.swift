import SwiftUI
import TermHubCore

enum PortForwardEditorMode: Identifiable {
    case new
    case edit(PortForward)
    case duplicate(PortForward)

    var id: String {
        switch self {
        case .new: "new"
        case .edit(let forward): "edit-\(forward.id)"
        case .duplicate(let forward): "dup-\(forward.id)"
        }
    }
}

/// Formulario de un túnel. Guardar valida igual que la BD y no cierra si hay error.
struct PortForwardEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let mode: PortForwardEditorMode
    let hosts: [String]
    let save: (PortForward) -> String?

    @State private var id = UUID()
    @State private var name = ""
    @State private var hostAlias = ""
    @State private var kind = PortForward.Kind.local
    @State private var bindAddress = PortForward.defaultBindAddress
    @State private var listenPort = ""
    @State private var targetHost = "localhost"
    @State private var targetPort = ""
    @State private var autoStart = false
    @State private var error: String?
    @State private var confirmingExposure = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            Form {
                Section {
                    Picker("Tipo", selection: $kind) {
                        Text("Local (-L)").tag(PortForward.Kind.local)
                        Text("Remoto (-R)").tag(PortForward.Kind.remote)
                        Text("SOCKS (-D)").tag(PortForward.Kind.dynamic)
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text(kindHelp).fixedSize(horizontal: false, vertical: true)
                }
                Section {
                    Picker("Host", selection: $hostAlias) {
                        if !hosts.contains(hostAlias) {
                            Text(hostAlias.isEmpty ? "Elige un host" : "\(hostAlias) (no encontrado)").tag(hostAlias)
                        }
                        ForEach(hosts, id: \.self) { Text($0).tag($0) }
                    }
                    TextField("Nombre", text: $name, prompt: Text("Opcional, p. ej. Postgres de producción"))
                }
                Section {
                    TextField(kind == .remote ? "Escucha en el servidor" : "Escucha en este Mac", text: $bindAddress,
                              prompt: Text(PortForward.defaultBindAddress))
                    TextField("Puerto", text: $listenPort, prompt: Text(kind == .dynamic ? "1080" : "15432"))
                } header: {
                    Text(kind == .remote ? "Puerto en el servidor" : "Puerto en este Mac")
                } footer: {
                    if exposed {
                        Label(kind == .dynamic
                              ? "Cualquiera en tu red podrá usar este proxy SOCKS sin contraseña."
                              : "Cualquiera en tu red podrá usar este puerto.", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                }
                if kind != .dynamic {
                    Section {
                        TextField("Host", text: $targetHost, prompt: Text(kind == .local ? "localhost o db.interno" : "localhost"))
                        TextField("Puerto", text: $targetPort, prompt: Text(kind == .local ? "5432" : "3000"))
                    } header: {
                        Text(kind == .local ? "Destino (visto desde el servidor)" : "Destino (visto desde este Mac)")
                    }
                }
                Toggle("Iniciar al abrir TermHub", isOn: $autoStart)
            }
            .formStyle(.grouped)
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Guardar") { exposed ? (confirmingExposure = true) : submit() }.keyboardShortcut(.defaultAction)
                    .disabled(hostAlias.isEmpty || listenPort.isEmpty || (kind != .dynamic && targetPort.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 500)
        .onAppear(perform: load)
        .confirmationDialog("¿Abrir el túnel a tu red?", isPresented: $confirmingExposure) {
            Button("Guardar de todos modos", role: .destructive, action: submit)
        } message: {
            Text(kind == .dynamic
                 ? "Cualquier equipo de tu red podrá navegar a través de tu servidor sin contraseña."
                 : "Cualquier equipo de tu red podrá conectarse a este puerto.")
        }
    }

    private var title: String {
        switch mode {
        case .new: "Nuevo túnel"
        case .edit: "Editar túnel"
        case .duplicate: "Duplicar túnel"
        }
    }

    private var kindHelp: String {
        switch kind {
        case .local: "Un puerto de este Mac lleva a un servicio que el servidor alcanza (p. ej. una base de datos interna)."
        case .remote: "Un puerto del servidor lleva a un servicio de este Mac (p. ej. mostrar tu app local en el servidor)."
        case .dynamic: "Proxy SOCKS en este Mac: el navegador o curl salen a internet a través del servidor."
        }
    }

    private var exposed: Bool {
        let bind = bindAddress.trimmingCharacters(in: .whitespaces)
        // En -R, `bindAddress` es del servidor: su sshd decide (GatewayPorts); solo se avisa por comodines.
        if kind == .remote { return ["*", "0.0.0.0", "::"].contains(bind) }
        return !bind.isEmpty && !PortForward(hostAlias: "x", kind: .dynamic, bindAddress: bind, listenPort: 1).isLoopbackBind
    }

    private func load() {
        if hostAlias.isEmpty { hostAlias = hosts.first ?? "" }
        let forward: PortForward
        switch mode {
        case .new: return
        case .edit(let value), .duplicate(let value): forward = value
        }
        (id, name, hostAlias, kind) = (forward.id, forward.name, forward.hostAlias, forward.kind)
        bindAddress = forward.bindAddress
        listenPort = String(forward.listenPort)
        targetHost = forward.targetHost ?? "localhost"
        targetPort = forward.targetPort.map(String.init) ?? ""
        autoStart = forward.autoStart
    }

    private func submit() {
        let trim = { (text: String) in text.trimmingCharacters(in: .whitespaces) }
        guard let listen = Int(trim(listenPort)) else {
            error = "El puerto de escucha debe ser un número (1-65535)."
            return
        }
        var target: Int?
        if kind != .dynamic {
            guard let value = Int(trim(targetPort)) else {
                error = "El puerto de destino debe ser un número (1-65535)."
                return
            }
            target = value
        }
        let bind = trim(bindAddress)
        let forward = PortForward(id: id, name: trim(name), hostAlias: hostAlias, kind: kind,
                                  bindAddress: bind.isEmpty ? PortForward.defaultBindAddress : bind, listenPort: listen,
                                  targetHost: kind == .dynamic ? nil : trim(targetHost), targetPort: target,
                                  autoStart: autoStart)
        if let message = save(forward) {
            error = message
        } else {
            dismiss()
        }
    }
}
