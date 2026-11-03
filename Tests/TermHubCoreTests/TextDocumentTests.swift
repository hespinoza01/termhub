import Foundation
import Testing
@testable import TermHubCore

@Suite struct TextDocumentTests {
    @Test func detectsBinaryOnlyInFirst8KB() throws {
        #expect(throws: TextDocument.OpenError.binary) {
            try TextDocument(path: "/bin/ls", data: Data([0xCF, 0xFA, 0xED, 0xFE, 0x00, 0x01]))
        }
        // Un NUL más allá de los primeros 8 KB no lo convierte en binario.
        var data = Data(repeating: UInt8(ascii: "a"), count: 8192)
        data.append(0)
        #expect(try TextDocument(path: "/tmp/x", data: data).text.count == 8193)
        #expect(try TextDocument(path: "/tmp/vacío", data: Data()).text.isEmpty)
    }

    @Test func sizeLimitIsEnforcedOnRead() async throws {
        #expect(TextDocument.sizeLimit == 5 * 1024 * 1024)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data(repeating: 65, count: Int(TextDocument.sizeLimit) + 1).write(to: file)
        await #expect(throws: FileSystemError.tooLarge(TextDocument.sizeLimit + 1)) {
            try await LocalFileSystem().read(file.path, limit: TextDocument.sizeLimit)
        }
    }

    @Test func utf8RoundTripKeepsBytes() throws {
        let data = Data("ñandú\r\nlínea 2\n\u{FEFF}fin".utf8)
        let document = try TextDocument(path: "/tmp/a.txt", data: data)
        #expect(document.encoding == .utf8)
        #expect(try document.encoded() == data)
    }

    @Test func latin1FallbackSavesInLatin1() throws {
        // "café" en Latin-1: 0xE9 suelto no es UTF-8 válido.
        let data = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])
        var document = try TextDocument(path: "/tmp/viejo.txt", data: data)
        #expect(document.encoding == .latin1)
        #expect(document.text == "café\n")
        #expect(try document.encoded() == data)

        document.text += "señor\n"
        #expect(try document.encoded() == data + Data([0x73, 0x65, 0xF1, 0x6F, 0x72, 0x0A]))
        // Un carácter fuera de Latin-1 no se puede guardar en ese encoding.
        document.text += "€"
        #expect(throws: TextDocument.SaveError.notRepresentable) { try document.encoded() }
    }

    @Test(arguments: [
        (".zshrc", "bash"), (".bashrc", "bash"), (".profile", "bash"), (".env", "bash"),
        (".env.production", "bash"), ("aliases.zsh", "bash"), ("prod.env", "bash"),
        ("Dockerfile", "dockerfile"), ("Dockerfile.dev", "dockerfile"), ("api.dockerfile", "dockerfile"),
        ("go.mod", "gomod"),
    ])
    func languageHintsForSpecialNames(_ name: String, _ expected: String) {
        #expect(TextDocument.languageHint(forFileNamed: name) == expected)
    }

    @Test func noHintFallsBackToExtensionDetection() {
        #expect(TextDocument.languageHint(forFileNamed: "config.json") == nil)
        #expect(TextDocument.languageHint(forFileNamed: "nginx.conf") == nil)
        #expect(TextDocument.languageHint(forFileNamed: "README") == nil)
        #expect(TextDocument.languageHint(forFileNamed: "environment.ts") == nil)
    }

    @Test func dirtyTracksEditsAndSaves() throws {
        var document = try TextDocument(path: "/tmp/a.txt", data: Data("v1".utf8))
        #expect(!document.isDirty)
        #expect(document.name == "a.txt")
        document.text = "v2"
        #expect(document.isDirty)
        let saved = try document.encoded()
        document.markSaved(saved)
        #expect(!document.isDirty)
        #expect(document.original == Data("v2".utf8))
        // Volver al texto guardado también limpia el estado.
        document.text = "v3"
        document.text = "v2"
        #expect(!document.isDirty)
    }
}
