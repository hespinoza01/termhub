import SwiftUI
import TermHubCore

/// Lo que muestra el editor en modo diff. `result == nil` mientras se calcula.
struct DiffContent: Equatable {
    let path: String
    /// "Cambios", "Cambios preparados"…
    let subtitle: String
    /// En archivos borrados no hay nada que abrir.
    let canOpenFile: Bool
    let result: DiffResult?

    var name: String { FilePaths.components(path).last ?? path }
}

/// Diff unificado: números de línea viejo y nuevo, líneas agregadas en verde y quitadas en rojo.
struct DiffView: View {
    let result: DiffResult

    private static let font = Font.system(size: 12, design: .monospaced)
    private static let added = Color(hex: 0x73C991)
    private static let removed = Color(hex: 0xF14C4C)

    var body: some View {
        switch result {
        case .identical: message("Sin cambios de contenido (puede cambiar solo el modo del archivo).")
        case .lineEndingsOnly: message("Solo cambian los finales de línea (CRLF ↔ LF o el salto de línea final).")
        case .binary: message("Archivo binario: no se puede mostrar el diff.")
        case .tooLarge: message("El archivo es demasiado grande para mostrar el diff (más de 5 MB).")
        case .text(let hunks):
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(hunks.enumerated()), id: \.offset) { _, hunk in
                        Text("@@ -\(hunk.oldStart) +\(hunk.newStart) @@")
                            .font(Self.font)
                            .foregroundStyle(Theme.accent)
                            .padding(.vertical, 4)
                            .padding(.leading, 8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.card)
                        ForEach(Array(hunk.lines.enumerated()), id: \.offset) { _, line in
                            row(line)
                        }
                    }
                }
                .textSelection(.enabled)
            }
        }
    }

    private func row(_ line: DiffLine) -> some View {
        let (sign, tint): (String, Color?) = switch line.kind {
        case .added: ("+", Self.added)
        case .removed: ("-", Self.removed)
        case .context: (" ", nil)
        }
        return HStack(spacing: 0) {
            number(line.oldNumber)
            number(line.newNumber)
            Text(sign + " " + line.text.replacingOccurrences(of: "\t", with: "    "))
                .font(Self.font)
                .foregroundStyle(tint ?? .white.opacity(0.85))
                .fixedSize(horizontal: true, vertical: false)
                .padding(.leading, 6)
            Spacer(minLength: 0)
        }
        .frame(height: 18)
        .background((tint ?? .clear).opacity(0.14))
    }

    private func number(_ value: Int?) -> some View {
        Text(value.map(String.init) ?? "")
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Theme.secondaryText)
            .frame(width: 44, alignment: .trailing)
    }

    private func message(_ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "plusminus").font(.system(size: 22))
            Text(text).font(.system(size: 12)).multilineTextAlignment(.center)
        }
        .foregroundStyle(Theme.secondaryText)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
