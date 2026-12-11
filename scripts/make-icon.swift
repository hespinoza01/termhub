// Dibuja el ícono de TermHub (1024 px) desde Resources/App/AppIcon.svg y lo guarda como PNG.
// Uso: swift scripts/make-icon.swift <salida.png> [entrada.svg]
// scripts/build-app.sh lo convierte en AppIcon.icns con sips + iconutil.
import AppKit

let arguments = CommandLine.arguments
let output = arguments.count > 1 ? arguments[1] : "AppIcon.png"
let scriptDirectory = URL(fileURLWithPath: arguments[0]).deletingLastPathComponent()
let input = arguments.count > 2 ? URL(fileURLWithPath: arguments[2])
    : scriptDirectory.appendingPathComponent("../Resources/App/AppIcon.svg")
guard let image = NSImage(contentsOf: input) else {
    FileHandle.standardError.write("No se pudo leer \(input.path)\n".data(using: .utf8)!)
    exit(1)
}
let size = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
NSGraphicsContext.restoreGraphicsState()
try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
