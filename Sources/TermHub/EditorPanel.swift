import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import SwiftUI
import TermHubCore

/// Editor interno de una pestaña: un archivo a la vez, para ver y hacer cambios rápidos.
@MainActor
final class EditorModel: ObservableObject {
    private let fileSystem: (any FileSystem)?

    @Published private(set) var document: TextDocument?
    /// Texto editable; se compara con el guardado para saber si hay cambios.
    @Published var text = ""
    @Published var editorState = SourceEditorState()
    @Published private(set) var language: CodeLanguage = .default
    @Published private(set) var isBusy = false
    /// Error al abrir (binario, demasiado grande) o al guardar.
    @Published var message: String?
    /// Archivo que no se pudo abrir aquí; se ofrece abrirlo con otra app.
    @Published private(set) var unopenable: FileEntry?

    /// Diff de git a la vista (en lugar de un documento).
    @Published private(set) var diff: DiffContent?

    /// Abre `entry` con la app por defecto (lo conecta el explorador).
    var openExternally: ((FileEntry) -> Void)?
    /// Cambia con cada apertura o cierre: una carga o un guardado que terminan tarde no
    /// pisan el documento que se abrió después.
    private var generation = 0

    init(fileSystem: (any FileSystem)?) {
        self.fileSystem = fileSystem
    }

    var isOpen: Bool { document != nil || unopenable != nil || message != nil || isBusy || diff != nil }
    var isDirty: Bool { document.map { $0.text != text || $0.isDirty } ?? false }

    func open(_ entry: FileEntry) {
        guard let fileSystem, entry.path != document?.path else { return }
        guard confirmDiscard(action: "abrir \(entry.name)") else { return }
        generation += 1
        let request = generation
        isBusy = true
        message = nil
        diff = nil
        Task {
            defer { if request == generation { isBusy = false } }
            do {
                let data = try await fileSystem.read(entry.path, limit: TextDocument.sizeLimit)
                guard request == generation else { return }
                let document = try TextDocument(path: entry.path, data: data)
                show(document)
            } catch TextDocument.OpenError.binary {
                fail(entry, "\(entry.name) es un archivo binario.")
            } catch let error as FileSystemError {
                guard request == generation else { return }
                if case .tooLarge = error { fail(entry, error.message) } else { message = error.message }
            } catch {
                guard request == generation else { return }
                message = error.localizedDescription
            }
        }
    }

    private func show(_ document: TextDocument) {
        self.document = document
        text = document.text
        unopenable = nil
        editorState = SourceEditorState()
        let url = URL(fileURLWithPath: document.path)
        language = TextDocument.languageHint(forFileNamed: document.name)
            .flatMap { hint in CodeLanguage.allLanguages.first { $0.tsName == hint } }
            ?? CodeLanguage.detectLanguageFrom(url: url, prefixBuffer: String(document.text.prefix(512)))
    }

    private func fail(_ entry: FileEntry, _ text: String) {
        document = nil
        self.text = ""
        unopenable = entry
        message = text
    }

    /// Cmd+S. Si el archivo cambió en disco desde que se abrió, pregunta antes de pisarlo.
    func save() {
        guard let fileSystem, var document, !isBusy else { return }
        let request = generation
        document.text = text
        let data: Data
        do { data = try document.encoded() } catch {
            message = "El texto tiene caracteres que no caben en Latin-1, el encoding original del archivo."
            return
        }
        isBusy = true
        Task {
            defer { if request == generation { isBusy = false } }
            do {
                try await fileSystem.write(data, to: document.path, replacing: document.original)
            } catch FileSystemError.modifiedSinceOpened {
                guard confirm("\(document.name) cambió fuera del editor.",
                              detail: "Si lo guardas, se reemplazan esos cambios con los tuyos.",
                              action: "Sobrescribir") else { return }
                do { try await fileSystem.write(data, to: document.path, replacing: nil) } catch {
                    message = (error as? FileSystemError)?.message ?? error.localizedDescription
                    return
                }
            } catch {
                message = (error as? FileSystemError)?.message ?? error.localizedDescription
                return
            }
            // Si mientras se guardaba se abrió otro archivo o se cerró este, no se resucita.
            guard request == generation, self.document?.path == document.path else { return }
            document.markSaved(data)
            // Lo escrito mientras se guardaba sigue pendiente (`text` difiere).
            self.document = document
            message = nil
        }
    }

    /// Muestra los cambios de un archivo; `load` calcula el diff (git + lectura del archivo).
    func openDiff(path: String, subtitle: String, canOpenFile: Bool, load: @escaping @Sendable () async throws -> DiffResult) {
        guard confirmDiscard(action: "ver los cambios") else { return }
        generation += 1
        let request = generation
        document = nil
        unopenable = nil
        text = ""
        message = nil
        isBusy = true
        diff = DiffContent(path: path, subtitle: subtitle, canOpenFile: canOpenFile, result: nil)
        Task {
            defer { if request == generation { isBusy = false } }
            do {
                // Fuera del hilo principal: el diff de un archivo grande puede tardar.
                let result = try await Task.detached { try await load() }.value
                guard request == generation else { return }
                diff = DiffContent(path: path, subtitle: subtitle, canOpenFile: canOpenFile, result: result)
            } catch {
                guard request == generation else { return }
                diff = nil
                message = (error as? FileSystemError)?.message ?? GitPanelModel.describe(error)
            }
        }
    }

    /// Del diff al archivo editable.
    func openDiffFile() {
        guard let diff else { return }
        open(FileEntry(name: diff.name, path: diff.path, kind: .file))
    }

    func close() {
        guard confirmDiscard(action: "cerrar \(document?.name ?? "el archivo")") else { return }
        generation += 1
        isBusy = false
        diff = nil
        document = nil
        unopenable = nil
        text = ""
        message = nil
    }

    /// `true` si no hay cambios o el usuario acepta perderlos.
    func confirmDiscard(action: String) -> Bool {
        guard isDirty, let document else { return true }
        return confirm("\(document.name) tiene cambios sin guardar.",
                       detail: "Si sigues para \(action), se pierden.", action: "Descartar cambios")
    }

    private func confirm(_ title: String, detail: String, action: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.alertStyle = .warning
        alert.addButton(withTitle: action)
        alert.addButton(withTitle: "Cancelar")
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Panel derecho de la pestaña con el editor.
struct EditorPanel: View {
    @ObservedObject var model: EditorModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().overlay(Color.black.opacity(0.4))
            if let diff = model.diff {
                if let result = diff.result {
                    DiffView(result: result)
                } else {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if let message = model.message, model.document == nil {
                unavailable(message)
            } else if model.document != nil {
                SourceEditor($model.text, language: model.language, configuration: Self.configuration,
                             state: $model.editorState)
                if let message = model.message {
                    Text(message)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Theme.card)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.sidebar)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: model.diff == nil ? "doc.text" : "plusminus").font(.system(size: 11))
                .foregroundStyle(Theme.secondaryText)
            Text(model.diff?.name ?? model.document?.name ?? model.unopenable?.name ?? "")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .help(model.diff?.path ?? model.document?.path ?? "")
            if let diff = model.diff {
                Text(diff.subtitle).font(.system(size: 11)).foregroundStyle(Theme.secondaryText).lineLimit(1)
            }
            if model.isDirty {
                Circle().fill(Theme.accent).frame(width: 6, height: 6).help("Cambios sin guardar")
            }
            Spacer()
            if model.isBusy { ProgressView().controlSize(.mini) }
            if let diff = model.diff, diff.canOpenFile {
                Button("Abrir archivo") { model.openDiffFile() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .help("Editar el archivo")
            }
            if model.document != nil {
                Button("Guardar") { model.save() }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(model.isDirty ? Theme.accent : Theme.secondaryText)
                    .disabled(!model.isDirty || model.isBusy)
                    .help("Guardar (⌘S)")
            }
            Button { model.close() } label: { Image(systemName: "xmark").font(.system(size: 10)) }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.secondaryText)
                .help("Cerrar el editor")
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    private func unavailable(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "doc.questionmark").font(.system(size: 22))
            Text(message).font(.system(size: 12)).multilineTextAlignment(.center)
            if let entry = model.unopenable {
                Button("Abrir con la app por defecto") { model.openExternally?(entry) }
            }
        }
        .foregroundStyle(Theme.secondaryText)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @MainActor private static let configuration = SourceEditorConfiguration(
        appearance: .init(
            theme: .termHub,
            font: NSFont(name: "CaskaydiaCove Nerd Font", size: 13) ?? .monospacedSystemFont(ofSize: 13, weight: .regular),
            wrapLines: false,
            tabWidth: 4
        ),
        behavior: .init(indentOption: .spaces(count: 4)),
        // Sin minimapa: es un panel angosto junto a la terminal, no un IDE.
        peripherals: .init(showMinimap: false, showFoldingRibbon: false)
    )
}

private extension EditorTheme {
    /// Oscuro con el acento cian de la terminal (paleta Warp).
    @MainActor static let termHub = EditorTheme(
        text: .init(color: NSColor(white: 0.9, alpha: 1)),
        insertionPoint: NSColor(hex: 0x19AAD8),
        invisibles: .init(color: NSColor(white: 1, alpha: 0.2)),
        background: NSColor(hex: 0x15171D),
        lineHighlight: NSColor(hex: 0x1E2128),
        selection: NSColor(hex: 0x1F3A4A),
        keywords: .init(color: NSColor(hex: 0xC678DD), bold: true),
        commands: .init(color: NSColor(hex: 0x61AFEF)),
        types: .init(color: NSColor(hex: 0xE5C07B)),
        attributes: .init(color: NSColor(hex: 0xD19A66)),
        variables: .init(color: NSColor(hex: 0xE06C75)),
        values: .init(color: NSColor(hex: 0x56B6C2)),
        numbers: .init(color: NSColor(hex: 0xD19A66)),
        strings: .init(color: NSColor(hex: 0x98C379)),
        characters: .init(color: NSColor(hex: 0x98C379)),
        comments: .init(color: NSColor(white: 1, alpha: 0.4), italic: true)
    )
}

private extension NSColor {
    convenience init(hex: UInt32) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}
