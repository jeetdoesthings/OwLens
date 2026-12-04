import SwiftUI
import UIKit

// MARK: - Typography (Apple System San Francisco)

extension Font.Weight {
    static let semiBold: Font.Weight = .semibold
}

extension Font {
    static func appFont(_ weight: Font.Weight = .regular, size: CGFloat) -> Font {
        .system(size: size, weight: weight)
    }

    static func appMono(_ weight: Font.Weight = .regular, size: CGFloat) -> Font {
        .system(size: size, weight: weight, design: .monospaced).monospacedDigit()
    }

    // Compatibility aliases using default system font
    static func geist(_ weight: Font.Weight = .regular, size: CGFloat) -> Font {
        .system(size: size, weight: weight)
    }

    static func geistMono(_ weight: Font.Weight = .regular, size: CGFloat) -> Font {
        .system(size: size, weight: weight, design: .monospaced).monospacedDigit()
    }
}

// MARK: - Theme & Color Tokens

enum OwLensTheme {
    // Monochromatic Accent
    static let accent = Color.white
    
    // Cinema Amber / Gold (Reserved for Horizon Level Lock & IRE Guides)
    static let cinemaAmber = Color(red: 1.0, green: 0.82, blue: 0.25)
    static let levelAligned = cinemaAmber
    static let levelUnfinished = Color.white.opacity(0.50)
    static let amberWarning = Color(red: 1.0, green: 0.78, blue: 0.20)
    static let thermalWarning = Color(red: 1.0, green: 0.72, blue: 0.18)

    // Active Recording Indicator (Red — strictly reserved for REC tally)
    static let recordingRed = Color(red: 245/255, green: 45/255, blue: 45/255)
    static let thermalCritical = recordingRed

    // Audio VU Meter Colors
    static let audioNominal = Color(red: 0.25, green: 0.88, blue: 0.45)
    static let audioWarning = Color(red: 1.0, green: 0.78, blue: 0.20)
    static let audioPeak = Color(red: 1.0, green: 0.25, blue: 0.25)

    // Lock / Unlock Indicators
    static let lockUnlocked = Color(red: 0.25, green: 0.88, blue: 0.40)
    static let lockLocked = recordingRed

    // ── Glass HUD Surfaces ──
    static let glassBase = Color.black.opacity(0.40)
    static let glassBaseLight = Color.black.opacity(0.20)
    static let glassBaseHeavy = Color.black.opacity(0.60)
    static let glassActive = Color.white.opacity(0.95)
    static let glassActiveBg = Color.white.opacity(0.12)
    static var selectedInk: Color {
        if #available(iOS 26.0, *) { return .white }
        return .black
    }

    // ── Borders & Strokes ──
    static let glassBorder = Color.white.opacity(0.12)
    static let glassBorderSubtle = Color.white.opacity(0.06)
    static let glassBorderActive = Color.white.opacity(0.28)
    static let glassBorderAmber = cinemaAmber.opacity(0.50)
    static let glassBorderRed = recordingRed.opacity(0.6)

    // ── Text & Content Hierarchies ──
    static let textPrimary = Color.white.opacity(0.95)
    static let textSecondary = Color.white.opacity(0.65)
    static let textMuted = Color.white.opacity(0.38)
    static let textDisabled = Color.white.opacity(0.20)

    // ── Dimensions ──
    static let radiusCard: CGFloat = 13
    static let radiusSm: CGFloat = 6
    static let radiusMd: CGFloat = 10
    static let radiusLg: CGFloat = 18
    static let radiusXl: CGFloat = 16
    static let radiusPill: CGFloat = 10
    static let touchTargetMin: CGFloat = 44
}

// MARK: - Haptic Feedback

enum Haptics {
    static func impact(_ style: UIImpactFeedbackGenerator.FeedbackStyle = .light) {
        guard UserDefaults.standard.object(forKey: "OwLens.HapticsEnabled") as? Bool != false else { return }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.prepare()
        generator.impactOccurred()
    }

    static func selection() {
        guard UserDefaults.standard.object(forKey: "OwLens.HapticsEnabled") as? Bool != false else { return }
        let generator = UISelectionFeedbackGenerator()
        generator.prepare()
        generator.selectionChanged()
    }

    static func notification(_ type: UINotificationFeedbackGenerator.FeedbackType) {
        guard UserDefaults.standard.object(forKey: "OwLens.HapticsEnabled") as? Bool != false else { return }
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(type)
    }
}

// MARK: - Glass View Modifiers

struct GlassPanelModifier: ViewModifier {
    var cornerRadius: CGFloat = OwLensTheme.radiusMd
    var border: Color = OwLensTheme.glassBorder
    var background: Color = OwLensTheme.glassBase
    var useMaterial: Bool = true
    var interactive: Bool = false

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), useMaterial {
            content
                .glassEffect(.regular.interactive(interactive),
                             in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    if border != OwLensTheme.glassBorder && border != OwLensTheme.glassBorderActive {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(border, lineWidth: 0.5)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
            .background {
                if useMaterial {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(
                            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                .fill(background)
                        )
                } else {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(background)
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(border, lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
        }
    }
}

struct GlassPillModifier: ViewModifier {
    var isSelected: Bool = false
    var isDisabled: Bool = false
    var customBorder: Color? = nil
    var useMaterial: Bool = true

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), useMaterial {
            content
                .glassEffect(.regular.interactive(!isDisabled), in: Capsule())
                .overlay {
                    if isSelected {
                        Capsule().strokeBorder(.white.opacity(0.55), lineWidth: 0.8)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            content
            .background {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(OwLensTheme.glassActive)
                } else if useMaterial {
                    Capsule(style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(
                            Capsule(style: .continuous)
                                .fill(isDisabled ? OwLensTheme.glassBase.opacity(0.3) : OwLensTheme.glassBase)
                        )
                } else {
                    Capsule(style: .continuous)
                        .fill(isDisabled ? OwLensTheme.glassBase.opacity(0.4) : OwLensTheme.glassBase)
                }
            }
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(customBorder ?? (isSelected ? Color.clear : OwLensTheme.glassBorder), lineWidth: 0.5)
                    .allowsHitTesting(false)
            )
        }
    }
}

extension View {
    func glassPanel(
        cornerRadius: CGFloat = OwLensTheme.radiusMd,
        border: Color = OwLensTheme.glassBorder,
        background: Color = OwLensTheme.glassBase,
        useMaterial: Bool = true,
        interactive: Bool = false
    ) -> some View {
        modifier(GlassPanelModifier(cornerRadius: cornerRadius, border: border, background: background, useMaterial: useMaterial, interactive: interactive))
    }

    func glassPill(
        isSelected: Bool = false,
        isDisabled: Bool = false,
        customBorder: Color? = nil,
        useMaterial: Bool = true
    ) -> some View {
        modifier(GlassPillModifier(isSelected: isSelected, isDisabled: isDisabled, customBorder: customBorder, useMaterial: useMaterial))
    }

    /// Group neighboring native effects without changing their layout or hit areas.
    @ViewBuilder
    func owGlassGroup() -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer(spacing: 3) { self }
        } else {
            self
        }
    }

    /// Selected controls retain the system glass material with a distinct selection outline.
    @ViewBuilder
    func glassDeckTile(selected: Bool, disabled: Bool) -> some View {
        if #available(iOS 26.0, *) {
            self.glassSelection(selected: selected, disabled: disabled)
        } else if selected {
            self.background(RoundedRectangle(cornerRadius: OwLensTheme.radiusCard, style: .continuous)
                .fill(OwLensTheme.glassActive))
        } else {
            self.glassPanel(cornerRadius: OwLensTheme.radiusCard,
                            background: disabled ? OwLensTheme.glassBase.opacity(0.3) : OwLensTheme.glassBase,
                            interactive: !disabled)
        }
    }

    @ViewBuilder
    func glassCircle(interactive: Bool = true, selected: Bool = false) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(interactive), in: Circle())
        } else {
            self.background(Circle().fill(OwLensTheme.glassBase))
                .overlay(Circle().strokeBorder(OwLensTheme.glassBorder, lineWidth: 0.5))
        }
    }

    @ViewBuilder
    func glassSelection(selected: Bool, disabled: Bool = false, radius: CGFloat = OwLensTheme.radiusCard) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(!disabled), in: shape)
                .overlay {
                    if selected {
                        shape.strokeBorder(.white.opacity(0.55), lineWidth: 0.8)
                            .allowsHitTesting(false)
                    }
                }
        } else {
            self.background(shape.fill(selected ? OwLensTheme.glassActive : OwLensTheme.glassBase))
        }
    }
}
