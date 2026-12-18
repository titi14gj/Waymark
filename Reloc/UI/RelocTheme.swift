import SwiftUI
import UIKit

/// Unified visual tokens, surface styles, and haptic helpers for Reloc.
enum RelocTheme {
    static let accent = Color(uiColor: .systemBlue)
    static let accentDeep = Color(uiColor: .systemIndigo)
    static let emerald = Color(uiColor: .systemGreen)
    static let amber = Color(uiColor: .systemOrange)
    static let crimson = Color(uiColor: .systemRed)

    static func hapticLight() {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    static func hapticMedium() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    static func hapticSuccess() {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
}

/// Elevated glass surface for floating map cards and controls.
struct RelocGlassCard: ViewModifier {
    var cornerRadius: CGFloat = 24
    var padding: CGFloat = 15

    @Environment(\.accessibilityReduceTransparency) private var solid
    func body(content: Content) -> some View {
        content.padding(padding)
            .background {
                let shape = RoundedRectangle(cornerRadius: cornerRadius + 5, style: .continuous)
                if solid { shape.fill(Color(uiColor: .systemBackground)) }
                else { shape.fill(.thickMaterial) }
            }
            .shadow(color: .black.opacity(0.11), radius: 12, y: 3)
    }
}

private struct MapControlGlass<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if reduceTransparency || contrast == .increased {
            content.background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
        } else if #available(iOS 26, *) {
            if scheme == .dark {
                content.glassEffect(.regular.tint(.black.opacity(0.32)), in: shape)
            } else {
                content.glassEffect(.regular, in: shape)
            }
        } else {
            content.background(.regularMaterial, in: shape)
        }
    }
}

extension View {
    func mapGlass<S: Shape>(_ shape: S) -> some View {
        modifier(MapControlGlass(shape: shape))
    }
    @ViewBuilder func mapAction() -> some View {
        if #available(iOS 26, *) {
            self.buttonStyle(.glassProminent)
        } else {
            self.buttonStyle(.borderedProminent)
        }
    }
}

extension View {
    func relocGlassCard(cornerRadius: CGFloat = 24, padding: CGFloat = 15) -> some View {
        modifier(RelocGlassCard(cornerRadius: cornerRadius, padding: padding))
    }

    @ViewBuilder
    func relocOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        if #available(iOS 17.0, *) {
            self.onChange(of: value) { _, newValue in
                action(newValue)
            }
        } else {
            self.onChange(of: value, perform: action)
        }
    }
}

/// Compact pill-shaped floating icon button for the map HUD.
struct MapHUDIconButton: View {
    let systemName: String
    var isActive: Bool = false
    var activeColor: Color = RelocTheme.accent
    let action: () -> Void

    var body: some View {
        Button {
            RelocTheme.hapticLight()
            action()
        } label: {
            Image(systemName: systemName)
                .font(.body.weight(.medium))
                .foregroundStyle(isActive ? activeColor : .primary)
                .frame(width: 48, height: 48)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .mapGlass(Circle())
    }
}

struct RelocPrimaryButton: View {
    let title: String
    let systemImage: String
    var color: Color = RelocTheme.accent
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button {
            RelocTheme.hapticMedium()
            action()
        } label: {
            Label(title, systemImage: systemImage)
                .font(.headline)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, minHeight: 28)
        }
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .tint(color)
        .mapAction()
        .disabled(disabled)
    }
}

/// Settings-style rounded colored icon badge.
struct SettingsIconBadge: View {
    let systemName: String
    let color: Color

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 29, height: 29)
            .accessibilityHidden(true)
            .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// Subtle animated pulsing dot for live NMEA states.
struct PulsingStatusDot: View {
    let color: Color
    let isPulsing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        ZStack {
            if isPulsing && !reduceMotion {
                Circle()
                    .fill(color.opacity(0.35))
                    .frame(width: 15, height: 15)
                    .scaleEffect(pulse ? 1.35 : 0.75)
                    .opacity(pulse ? 0.0 : 0.85)
                    .animation(.easeOut(duration: 1.25).repeatForever(autoreverses: false), value: pulse)
            }
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
        }
        .frame(width: 16, height: 16)
        .onAppear {
            if isPulsing && !reduceMotion { pulse = true }
        }
        .relocOnChange(of: isPulsing) { active in
            pulse = active && !reduceMotion
        }
        .relocOnChange(of: reduceMotion) { reduced in
            pulse = isPulsing && !reduced
        }
    }
}
