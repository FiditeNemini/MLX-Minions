import MinionsEngine

// p7-themes: the app's themes, offered to observer viewers (colours only; fonts, glows and glass
// stay in the app). Native has no palette of its own, so viewers get the page's standard look.
extension ThemeSpec {
    public var observerTheme: ObserverTheme? {
        func convert(_ p: ThemePalette?) -> ObserverTheme.Palette? {
            p.map {
                .init(
                    canvas: $0.canvas.hex,
                    surface: $0.surface.hex,
                    stroke: $0.stroke.hex,
                    text: $0.text.hex,
                    accent: $0.accent.hex
                )
            }
        }
        let theme = ObserverTheme(
            id: id.rawValue.lowercased(),
            name: name,
            light: convert(palette),
            dark: convert(darkPalette)
        )
        return theme.isValid ? theme : nil
    }
}

extension ThemeCatalog {
    /// The themes a viewer may pick, the standard look first.
    public var observerThemes: [ObserverTheme] { [.standard] + themes.compactMap(\.observerTheme) }
}
