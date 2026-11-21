import AppKit
import SwiftUI
import TermHubCore

/// Sección Port Forwarding: túneles guardados con su interruptor y estado en vivo.
struct PortForwardingView: View {
    @EnvironmentObject private var store: SessionStore
    @ObservedObject var tunnels: TunnelService
    @State private var search = ""
    @State private var editing: PortForwardEditorMode?
    @State private var deleting: PortForward?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).padding(.horizontal, 20).padding(.bottom, 8)
            }
            if tunnels.forwards.isEmpty {
                ContentUnavailableView {
                    Label("Sin túneles", systemImage: "arrow.left.arrow.right")
                } description: {
                    Text("Un túnel lleva un puerto de este Mac a un servicio del servidor (local), un puerto del "
                         + "servidor a este Mac (remoto) o tu navegación por el servidor (SOCKS).")
                } actions: {
                    Button("Nuevo túnel") { editing = .new }.buttonStyle(.borderedProminent).tint(Theme.accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filtered) { forward in
                            TunnelCard(forward: forward, state: tunnels.state(of: forward.id),
                                       hostKnown: tunnels.isHostKnown(forward)) { on in
                                on ? tunnels.start(forward.id) : tunnels.stop(forward.id)
                            }
                            .contextMenu { menu(for: forward) }
                            .onTapGesture(count: 2) { editing = .edit(forward) }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
        }
        .sheet(item: $editing) { mode in
            PortForwardEditorView(mode: mode, hosts: store.hosts.map(\.alias)) { forward in
                tunnels.save(forward)
            }
        }
        .confirmationDialog("¿Borrar el túnel \(deleting.map(Self.title) ?? "")?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Borrar", role: .destructive) {
                if let deleting { error = tunnels.delete(deleting.id) }
            }
        } message: {
            Text("Si está activo, se cierra.")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(Theme.secondaryText)
                TextField("Buscar por nombre, host o puerto", text: $search).textFieldStyle(.plain)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(Theme.field, in: RoundedRectangle(cornerRadius: 8))
            Button { editing = .new } label: { Label("Nuevo túnel", systemImage: "plus") }
                .buttonStyle(.borderedProminent).tint(Theme.accent).controlSize(.large)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    private var filtered: [PortForward] {
        let query = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return tunnels.forwards }
        return tunnels.forwards.filter {
            [Self.title($0), $0.hostAlias, String($0.listenPort), $0.targetHost ?? ""].contains { $0.lowercased().contains(query) }
        }
    }

    @ViewBuilder
    private func menu(for forward: PortForward) -> some View {
        Button("Editar…") { editing = .edit(forward) }
        Button("Duplicar…") {
            var copy = forward
            copy.id = UUID()
            copy.name = forward.name.isEmpty ? "" : forward.name + " (copia)"
            copy.autoStart = false
            editing = .duplicate(copy)
        }
        if forward.kind != .remote {
            Button("Copiar dirección local") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(Self.localAddress(forward), forType: .string)
            }
        }
        Divider()
        Button("Borrar…", role: .destructive) { deleting = forward }
    }

    static func title(_ forward: PortForward) -> String {
        forward.name.isEmpty ? summary(forward) : forward.name
    }

    static func localAddress(_ forward: PortForward) -> String {
        let host = PortProbe.connectHost(forBind: forward.bindAddress)
        return host.contains(":") ? "[\(host)]:\(forward.listenPort)" : "\(host):\(forward.listenPort)"
    }

    /// `localhost:5432 → db:5432 vía web`, según el tipo.
    static func summary(_ forward: PortForward) -> String {
        let listen = "\(forward.bindAddress == PortForward.defaultBindAddress ? "localhost" : forward.bindAddress):\(forward.listenPort)"
        let target = "\(forward.targetHost ?? ""):\(forward.targetPort.map(String.init) ?? "")"
        return switch forward.kind {
        case .local: "\(listen) → \(target) vía \(forward.hostAlias)"
        case .remote: "\(forward.hostAlias) \(listen) → \(target) de este Mac"
        case .dynamic: "SOCKS en \(listen) vía \(forward.hostAlias)"
        }
    }
}

private struct TunnelCard: View {
    let forward: PortForward
    let state: TunnelSupervisor.State
    let hostKnown: Bool
    let toggle: (Bool) -> Void
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(Color(hex: 0x0E5A8A), in: RoundedRectangle(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(PortForwardingView.title(forward)).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if forward.autoStart {
                        Image(systemName: "bolt.fill").font(.system(size: 9)).foregroundStyle(Theme.accent)
                            .help("Se inicia al abrir TermHub")
                    }
                }
                if !forward.name.isEmpty {
                    Text(PortForwardingView.summary(forward)).font(.system(size: 11)).foregroundStyle(Theme.secondaryText)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Circle().fill(statusColor).frame(width: 7, height: 7)
                    Text(statusText).font(.system(size: 11)).foregroundStyle(statusColor == .red ? .red : Theme.secondaryText)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 0)
            Toggle(PortForwardingView.title(forward), isOn: Binding(get: { state.isActive }, set: toggle))
                .toggleStyle(.switch)
                .labelsHidden()
                .disabled(!hostKnown && !state.isActive)
                .help(hostKnown ? (state.isActive ? "Detener" : "Iniciar") : "El host ya no existe")
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(hovering ? Theme.cardHover : Theme.card))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    private var icon: String {
        switch forward.kind {
        case .local: "arrow.down.left.circle"
        case .remote: "arrow.up.right.circle"
        case .dynamic: "globe"
        }
    }

    private var statusColor: Color {
        switch state {
        case .running: .green
        case .starting, .reconnecting: .orange
        case .failed: .red
        case .stopped: hostKnown ? Theme.secondaryText : .red
        }
    }

    private var statusText: String {
        switch state {
        case .stopped: hostKnown ? "Detenido" : "Host \(forward.hostAlias) no encontrado"
        case .starting: "Conectando…"
        case .running(let since): "Activo desde las \(since.formatted(date: .omitted, time: .shortened))"
        case .reconnecting(let attempt, let retryAt, let lastError):
            "Reconectando (intento \(attempt), \(retryAt.formatted(date: .omitted, time: .standard))): \(lastError)"
        case .failed(let reason): reason
        }
    }
}
