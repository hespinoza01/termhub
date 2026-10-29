import SwiftUI

/// Paleta de la interfaz: superficies oscuras estilo Termius con el acento cian de Warp.
enum Theme {
    static let window = Color(hex: 0x111318)
    static let titlebar = Color(hex: 0x0B0C10)
    static let sidebar = Color(hex: 0x15171D)
    static let card = Color(hex: 0x1E2128)
    static let cardHover = Color(hex: 0x262A33)
    static let field = Color(hex: 0x23262E)
    static let accent = Color(hex: 0x19AAD8)
    static let tabSelected = Color(hex: 0x1F3A4A)
    static let secondaryText = Color.white.opacity(0.55)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255
        )
    }
}
