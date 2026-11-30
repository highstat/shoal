import AppKit
import SwiftUI

/// Monochrome palette in the spirit of GitHub's Primer, with pure greys. One ink carries emphasis; red is kept for real problems.
enum ShoalPalette {
    static let ink = dynamic(0x1D1D1F, 0xF2F2F3)
    static let onInk = dynamic(0xFFFFFF, 0x161617)
    static let muted = dynamic(0x6B6B70, 0x9A9A9F)
    static let subtle = dynamic(0xF6F6F7, 0x2A2A2C)
    static let subtleHover = dynamic(0xEDEDEF, 0x333336)
    static let border = dynamic(0xDADADD, 0x404044)
    /// Tint for system controls (checkboxes, pickers): graphite, readable with a white checkmark.
    static let control = dynamic(0x2C2C2E, 0x8E8E93)
    static let accent = ink

    static func hex(_ v: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }

    private static func dynamic(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .vibrantDark, .accessibilityHighContrastDarkAqua]) != nil ? hex(dark) : hex(light)
        })
    }
}

enum ShoalMotion {
    static let fade = Animation.easeInOut(duration: 0.18)
    static let panel = Animation.smooth(duration: 0.27)
    static let progress = Animation.easeInOut(duration: 0.44)
    static let press = Animation.smooth(duration: 0.14)
}

extension View {
    /// A bordered box with a subtle fill, like a Primer Box.
    func shoalBox(radius: CGFloat = 8) -> some View {
        background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(ShoalPalette.subtle))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(ShoalPalette.border))
    }

    func shoalButton(prominent: Bool = false) -> some View {
        buttonStyle(ShoalButtonStyle(prominent: prominent))
    }

    func shoalAnimation<Value: Equatable>(_ animation: Animation = ShoalMotion.fade, value: Value) -> some View {
        modifier(ShoalAnimation(animation: animation, value: value))
    }
}

/// Flat button with a 1 px border. Prominent buttons are solid ink.
struct ShoalButtonStyle: ButtonStyle {
    var prominent = false
    /// Work in flight: the button is disabled but keeps full strength, so its label stays readable.
    var busy = false

    func makeBody(configuration: Configuration) -> some View {
        ShoalButtonBody(configuration: configuration, prominent: prominent, busy: busy)
    }

    struct ShoalButtonBody: View {
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.isEnabled) private var enabled
        @Environment(\.controlSize) private var size
        @State private var hover = false
        let configuration: Configuration
        let prominent: Bool
        let busy: Bool

        var body: some View {
            let small = size == .small || size == .mini
            let large = size == .large || size == .extraLarge
            let pressed = configuration.isPressed
            let shape = RoundedRectangle(cornerRadius: small ? 6 : 7, style: .continuous)
            configuration.label
                .font(small ? .callout.weight(.medium) : .body.weight(.medium))
                .lineLimit(1)
                .padding(.horizontal, small ? 9 : 12)
                .frame(minHeight: small ? 24 : (large ? 32 : 28))
                .foregroundStyle(prominent ? ShoalPalette.onInk : ShoalPalette.ink)
                .background {
                    if prominent {
                        shape.fill(ShoalPalette.ink.opacity(pressed ? 0.78 : (hover ? 0.88 : 1)))
                    } else {
                        shape.fill(hover || pressed ? ShoalPalette.subtleHover : ShoalPalette.subtle)
                    }
                }
                .overlay { shape.strokeBorder(prominent ? Color.clear : ShoalPalette.border) }
                .contentShape(shape)
                .opacity(enabled || busy ? 1 : 0.45)
                .scaleEffect(pressed && !reduceMotion ? 0.98 : 1)
                .animation(reduceMotion ? nil : ShoalMotion.press, value: pressed)
                .animation(reduceMotion ? nil : ShoalMotion.fade, value: hover)
                .onHover { hover = $0 && enabled }
        }
    }
}

private struct ShoalAnimation<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let animation: Animation
    let value: Value

    func body(content: Content) -> some View {
        content.animation(reduceMotion ? nil : animation, value: value)
    }
}
