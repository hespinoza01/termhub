// Dibuja el ícono de TermHub (1024 px) y lo guarda como PNG.
// Uso: swift scripts/make-icon.swift <salida.png>
// scripts/build-app.sh lo convierte en AppIcon.icns con sips + iconutil.
import AppKit

let output = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"
let size = 1024.0
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let context = NSGraphicsContext.current!.cgContext

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// Placa con la grilla de íconos de macOS: 824 px centrada, esquinas de 185 px y sombra.
let plate = NSRect(x: 100, y: 100, width: 824, height: 824)
let platePath = NSBezierPath(roundedRect: plate, xRadius: 185, yRadius: 185)
NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = color(0x000000, 0.35)
shadow.shadowBlurRadius = 28
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.set()
color(0x0B1220).setFill()
platePath.fill()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.saveGraphicsState()
platePath.addClip()
NSGradient(colors: [color(0x1A2B45), color(0x0B1220)])!.draw(in: plate, angle: -90)
// Brillo suave arriba.
NSGradient(colors: [color(0x2F7FBF, 0.35), color(0x2F7FBF, 0)])!
    .draw(in: NSRect(x: plate.minX, y: plate.midY, width: plate.width, height: plate.height / 2), angle: -90)
NSGraphicsContext.restoreGraphicsState()

// Borde fino.
color(0xFFFFFF, 0.08).setStroke()
let border = NSBezierPath(roundedRect: plate.insetBy(dx: 2, dy: 2), xRadius: 183, yRadius: 183)
border.lineWidth = 4
border.stroke()

// Barra de ventana con tres puntos.
for (index, hex) in [0xFF5F57, 0xFEBC2E, 0x28C840].enumerated() {
    color(UInt32(hex)).setFill()
    NSBezierPath(ovalIn: NSRect(x: 190 + Double(index) * 62, y: 778, width: 38, height: 38)).fill()
}

// Prompt ">" y cursor "_".
let accent = color(0x4FC3F7)
context.setLineCap(.round)
context.setLineJoin(.round)
context.setLineWidth(70)
context.setStrokeColor(accent.cgColor)
context.move(to: CGPoint(x: 265, y: 610))
context.addLine(to: CGPoint(x: 445, y: 470))
context.addLine(to: CGPoint(x: 265, y: 330))
context.strokePath()
color(0xE6F4FF).setFill()
NSBezierPath(roundedRect: NSRect(x: 510, y: 300, width: 250, height: 66), xRadius: 33, yRadius: 33).fill()

// Nodos del "hub": tres hosts unidos al cursor.
context.setLineWidth(14)
context.setStrokeColor(color(0x4FC3F7, 0.55).cgColor)
let hub = CGPoint(x: 700, y: 560)
let nodes = [CGPoint(x: 600, y: 680), CGPoint(x: 800, y: 680), CGPoint(x: 820, y: 460)]
for node in nodes {
    context.move(to: hub)
    context.addLine(to: node)
}
context.strokePath()
accent.setFill()
NSBezierPath(ovalIn: NSRect(x: hub.x - 34, y: hub.y - 34, width: 68, height: 68)).fill()
color(0xE6F4FF).setFill()
for node in nodes {
    NSBezierPath(ovalIn: NSRect(x: node.x - 24, y: node.y - 24, width: 48, height: 48)).fill()
}

NSGraphicsContext.current = nil
guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("PNG") }
try png.write(to: URL(fileURLWithPath: output))
print("Ícono: \(output)")
