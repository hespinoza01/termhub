import GhosttyTerminal

/// Paleta de los temas "Dark" y "Light" por defecto de Warp
/// (warpdotdev/warp: app/src/themes/default_themes.rs).
extension TerminalTheme {
    static let warp = TerminalTheme(light: .warpLight, dark: .warpDark)
}

extension TerminalConfiguration {
    static let warpDark = TerminalConfiguration { builder in
        builder.withBackground("050505")
        builder.withForeground("FFFFFF")
        builder.withCursorColor("19AAD8")
        builder.withSelectionBackground("19AAD8")
        builder.withSelectionForeground("050505")
        let palette = [
            "#616161", "#FF8272", "#B4FA72", "#FEFDC2", "#A5D5FE", "#FF8FFD", "#D0D1FE", "#F1F1F1",
            "#8E8E8E", "#FFC4BD", "#D6FCB9", "#FEFDD5", "#C1E3FE", "#FFB1FE", "#E5E6FE", "#FEFFFF",
        ]
        for (index, color) in palette.enumerated() { builder.withPalette(index, color: color) }
    }

    static let warpLight = TerminalConfiguration { builder in
        builder.withBackground("FFFFFF")
        builder.withForeground("111111")
        builder.withCursorColor("00C2FF")
        builder.withSelectionBackground("00C2FF")
        builder.withSelectionForeground("FFFFFF")
        let palette = [
            "#212121", "#C30771", "#10A778", "#A89C14", "#008EC4", "#523C79", "#20A5BA", "#E0E0E0",
            "#212121", "#FB007A", "#5FD7AF", "#F3E430", "#20BBFC", "#6855DE", "#4FB8CC", "#F1F1F1",
        ]
        for (index, color) in palette.enumerated() { builder.withPalette(index, color: color) }
    }
}
