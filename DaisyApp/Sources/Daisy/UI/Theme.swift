import SwiftUI

/// Exact Obsidian & Molten Gold Eclipse design tokens inspired by the VORMIR wallpaper.
enum DaisyTheme {
    // MARK: - Core Palette
    static let obsidianBase = Color(red: 8.0 / 255.0, green: 8.0 / 255.0, blue: 10.0 / 255.0)
    static let obsidianGlass = obsidianBase.opacity(0.74)
    static let obsidianDeep = Color(red: 4.0 / 255.0, green: 4.0 / 255.0, blue: 6.0 / 255.0).opacity(0.88)

    static let moltenGold = Color(red: 1.0, green: 179.0 / 255.0, blue: 71.0 / 255.0)     // #FFB347
    static let solarAmber = Color(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0) // #F59E0B
    static let emberOrange = Color(red: 1.0, green: 107.0 / 255.0, blue: 0.0)             // #FF6B00
    static let warmWhite = Color(red: 248.0 / 255.0, green: 244.0 / 255.0, blue: 236.0 / 255.0) // #F8F4EC
    static let warmMuted = warmWhite.opacity(0.68)
    static let subtleBorder = moltenGold.opacity(0.24)
    static let activeBorder = moltenGold.opacity(0.55)

    // MARK: - Typography
    static func serifTitle(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    static func ui(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .medium) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    static let goldGradient = LinearGradient(
        colors: [moltenGold, solarAmber, emberOrange],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )
}

/// Native macOS vibrancy wrapper delivering deep obsidian frosted glass.
struct ObsidianVibrancyView: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .behindWindow
    var cornerRadius: CGFloat = 18

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        view.wantsLayer = true
        view.layer?.cornerRadius = cornerRadius
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
        nsView.layer?.cornerRadius = cornerRadius
    }
}

/// Reusable dark-glass card surface matching VORMIR aesthetics.
struct ObsidianGlassModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    var borderOpacity: Double = 0.24

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    ObsidianVibrancyView(cornerRadius: cornerRadius)
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(DaisyTheme.obsidianGlass)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                DaisyTheme.moltenGold.opacity(borderOpacity),
                                DaisyTheme.emberOrange.opacity(borderOpacity * 0.45),
                                Color.white.opacity(0.08)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 1
                    )
            }
            .shadow(color: Color.black.opacity(0.55), radius: 22, x: 0, y: 10)
    }
}

extension View {
    func obsidianGlass(cornerRadius: CGFloat = 18, borderOpacity: Double = 0.24) -> some View {
        modifier(ObsidianGlassModifier(cornerRadius: cornerRadius, borderOpacity: borderOpacity))
    }
}
