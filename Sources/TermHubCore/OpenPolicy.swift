import Foundation
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Qué copias del servidor se abren con la app por defecto sin preguntar.
///
/// El servidor elige nombre, extensión y contenido. Algunos tipos actúan al
/// abrirse (`.terminal` corre su `CommandString`, `.command` y `.jar` ejecutan,
/// `.fileloc` lanza lo que apunte), así que solo los documentos inertes pasan
/// directo; el resto pide confirmación.
public enum OpenPolicy {
    public static func isInert(fileNamed name: String) -> Bool {
        #if canImport(UniformTypeIdentifiers)
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else { return false }
        // SVG es imagen, pero el navegador ejecuta su JavaScript. XML queda fuera:
        // `.mobileconfig` y otros tipos accionables conforman `public.xml`.
        if type.conforms(to: .script) || type.conforms(to: .executable) || type.conforms(to: .svg) { return false }
        let inert: [UTType] = [.plainText, .json, .yaml, .image, .pdf, .audiovisualContent]
        return inert.contains { type.conforms(to: $0) }
        #else
        return false
        #endif
    }
}
