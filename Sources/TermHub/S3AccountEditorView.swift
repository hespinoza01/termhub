import SwiftUI
import TermHubCore

enum S3EditorMode: Identifiable {
    case new
    case edit(S3Account)

    var id: String {
        switch self {
        case .new: "new"
        case .edit(let account): "edit-\(account.id)"
        }
    }
}

/// Formulario de una cuenta S3 / R2 / Spaces. El secret va directo al Keychain; al editar,
/// dejarlo vacío conserva el guardado.
struct S3AccountEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let mode: S3EditorMode
    @ObservedObject var s3: S3Service

    @State private var id = UUID()
    @State private var name = ""
    @State private var provider = S3Account.Provider.r2
    @State private var accountId = ""
    @State private var region = S3Account.Provider.r2.defaultRegion
    @State private var endpoint = ""
    /// El usuario escribió el endpoint a mano: los presets ya no lo cambian.
    @State private var endpointEdited = false
    @State private var accessKeyId = ""
    @State private var secret = ""
    @State private var bucket = ""
    @State private var pathStyle = false
    @State private var publicURL = ""
    @State private var error: String?
    @State private var testResult: String?
    @State private var testing = false

    private var isEditing: Bool { if case .edit = mode { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isEditing ? "Editar cuenta" : "Nueva cuenta S3").font(.title3.weight(.semibold))
            Form {
                Section {
                    Picker("Proveedor", selection: $provider) {
                        ForEach(S3Account.Provider.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    TextField("Nombre", text: $name, prompt: Text("p. ej. Fotos en R2"))
                }
                Section {
                    if provider == .r2 {
                        TextField("Account ID", text: $accountId, prompt: Text("En el panel de Cloudflare → R2"))
                    }
                    TextField("Región", text: $region, prompt: Text(provider.defaultRegion))
                    TextField("Endpoint", text: Binding(get: { endpoint }, set: { endpoint = $0; endpointEdited = true }),
                              prompt: Text("https://…"))
                    Toggle("Bucket en la ruta (path-style)", isOn: $pathStyle)
                } header: {
                    Text("Conexión")
                } footer: {
                    Text(footer).fixedSize(horizontal: false, vertical: true)
                }
                Section("Llaves") {
                    TextField("Access Key ID", text: $accessKeyId)
                    SecureField("Secret Access Key", text: $secret,
                                prompt: Text(isEditing && s3.hasSecret(id) ? "Sin cambios" : "Se guarda en el Keychain"))
                }
                Section {
                    TextField("Bucket", text: $bucket, prompt: Text("Opcional"))
                    TextField("Dominio público", text: $publicURL, prompt: Text("Opcional · https://cdn.ejemplo.com"))
                        .disabled(bucket.trimmingCharacters(in: .whitespaces).isEmpty)
                } footer: {
                    Text("Con un bucket fijo el explorador abre directo ahí (necesario si las llaves solo ven ese bucket). "
                         + "Si el bucket tiene dominio público (dominio propio o r2.dev en R2), los archivos tendrán «Copiar link público».")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            if let error {
                Text(error).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if let testResult {
                Label(testResult, systemImage: testResult == Self.testOK ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .font(.callout).foregroundStyle(testResult == Self.testOK ? .green : .red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(testing ? "Probando…" : "Probar conexión") { test() }.disabled(testing)
                Spacer()
                Button("Cancelar", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Guardar") { save() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).tint(Theme.accent)
            }
        }
        .padding(20)
        .frame(width: 520, height: 640)
        .onAppear(perform: load)
        .onChange(of: provider) { old, new in
            if region.isEmpty || region == old.defaultRegion { region = new.defaultRegion }
            if pathStyle == old.defaultPathStyle { pathStyle = new.defaultPathStyle }
            applyPreset()
        }
        .onChange(of: region) { applyPreset() }
        .onChange(of: accountId) { applyPreset() }
    }

    private static let testOK = "Conexión correcta."

    private var footer: String {
        switch provider {
        case .aws: "Endpoint de S3 de la región."
        case .r2: "Región «auto». El Account ID arma el endpoint."
        case .spaces: "La región es la del Space (nyc3, sfo3, ams3…)."
        case .custom: "MinIO u otro compatible: solo https. Suele necesitar el bucket en la ruta."
        }
    }

    private func applyPreset() {
        guard !endpointEdited, provider != .custom else { return }
        endpoint = provider.endpoint(region: region, accountId: accountId.trimmingCharacters(in: .whitespaces))
    }

    private func load() {
        guard case .edit(let account) = mode else {
            applyPreset()
            return
        }
        (id, name, provider, region) = (account.id, account.name, account.provider, account.region)
        (accessKeyId, bucket, pathStyle) = (account.accessKeyId, account.bucket ?? "", account.pathStyle)
        publicURL = account.publicURL ?? ""
        endpoint = account.endpoint
        let suffix = ".r2.cloudflarestorage.com"
        if account.provider == .r2, let host = account.endpointURL?.host(), host.hasSuffix(suffix) {
            accountId = String(host.dropLast(suffix.count))
        }
        // Lo guardado manda: no se recalcula al abrir.
        endpointEdited = account.endpoint != provider.endpoint(region: region, accountId: accountId)
    }

    private var account: S3Account {
        let trimmedBucket = bucket.trimmingCharacters(in: .whitespaces)
        let trimmedPublic = publicURL.trimmingCharacters(in: .whitespaces)
        return S3Account(id: id, name: name.trimmingCharacters(in: .whitespaces), provider: provider,
                         endpoint: endpoint.trimmingCharacters(in: .whitespaces),
                         region: region.trimmingCharacters(in: .whitespaces),
                         accessKeyId: accessKeyId.trimmingCharacters(in: .whitespaces),
                         bucket: trimmedBucket.isEmpty ? nil : trimmedBucket, pathStyle: pathStyle,
                         publicURL: trimmedBucket.isEmpty || trimmedPublic.isEmpty ? nil : trimmedPublic)
    }

    private func save() {
        error = s3.save(account, secret: secret)
        if error == nil { dismiss() }
    }

    private func test() {
        let candidate = account
        let key = secret
        error = nil
        do {
            try candidate.validate()
        } catch {
            testResult = "Revisa los datos: \(error)."
            return
        }
        testing = true
        testResult = nil
        Task {
            let message = await s3.test(candidate, secret: key)
            testing = false
            testResult = message ?? Self.testOK
        }
    }
}
