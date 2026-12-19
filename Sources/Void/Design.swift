import SwiftUI
import AppKit

/*
  Void's Liquid Glass theme.

  Void sets its own dark palette: a midnight indigo backdrop, violet and cyan
  aurora light, and glass surfaces that float over it. Each surface uses the system Liquid Glass effect
  on macOS 26 when the SDK provides it, and a thin material fallback with a
  violet rim on older systems, so the look stays close.
*/
extension Color {
    static let voidInk = Color(red: 0.95, green: 0.94, blue: 1.00)
    static let voidMuted = Color(red: 0.71, green: 0.69, blue: 0.86)
    static let voidFaint = Color(red: 0.50, green: 0.48, blue: 0.68)

    static let voidViolet = Color(red: 0.62, green: 0.40, blue: 1.00)
    static let voidIndigo = Color(red: 0.30, green: 0.34, blue: 0.96)
    static let voidCyan = Color(red: 0.42, green: 0.84, blue: 1.00)

    static let voidWarn = Color(red: 1.00, green: 0.72, blue: 0.36)
    static let voidWarm = Color(red: 1.00, green: 0.56, blue: 0.24)
    static let voidGold = Color(red: 1.00, green: 0.82, blue: 0.52)
    static let voidDanger = Color(red: 1.00, green: 0.42, blue: 0.50)
    static let voidGood = Color(red: 0.42, green: 0.90, blue: 0.68)

    static let voidBase = Color(red: 0.027, green: 0.024, blue: 0.075)
    static let voidDeep = Color(red: 0.055, green: 0.043, blue: 0.160)

    /// The signature violet to cyan sweep used for the ring and active states.
    static let voidAurora = LinearGradient(
        colors: [.voidViolet, .voidIndigo, .voidCyan],
        startPoint: .topLeading,
        endPoint: .bottomTrailing
    )

    static let voidAuroraRing = AngularGradient(
        colors: [.voidViolet, .voidIndigo, .voidCyan, .voidViolet],
        center: .center
    )
}

/*
  A glass surface. On macOS 26 and later it uses the system Liquid Glass effect
  when the SDK provides it. On older macOS versions it falls back to an
  ultra-thin material with a cool violet rim and a deep shadow, which keeps the
  same depth without the new API.
*/
struct VoidGlass<S: InsettableShape>: ViewModifier {
    let shape: S
    var tint: Double = 0.10

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.glassEffect(.regular.tint(Color.voidViolet.opacity(tint)), in: shape)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .background(Color.voidDeep.opacity(0.35), in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [Color.white.opacity(0.26), Color.voidViolet.opacity(0.22), Color.white.opacity(0.06)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
            )
            .shadow(color: Color.black.opacity(0.42), radius: 22, y: 10)
    }
}

extension View {
    /// A rounded glass card in Void's style.
    func voidGlass(cornerRadius: CGFloat = 20, tint: Double = 0.10) -> some View {
        modifier(VoidGlass(shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous), tint: tint))
    }
}

/// The midnight backdrop plus two soft aurora glows that the glass lifts off.
struct VoidBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color.voidBase, Color(red: 0.047, green: 0.039, blue: 0.137), Color.voidBase],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [Color.voidViolet.opacity(0.42), Color.clear],
                center: .topLeading,
                startRadius: 10,
                endRadius: 520
            )

            RadialGradient(
                colors: [Color.voidIndigo.opacity(0.34), Color.clear],
                center: .center,
                startRadius: 40,
                endRadius: 620
            )

            RadialGradient(
                colors: [Color.voidCyan.opacity(0.20), Color.clear],
                center: .bottomTrailing,
                startRadius: 10,
                endRadius: 560
            )

            // Faint star dust so the dark area is not flat.
            Canvas { context, size in
                var seed: UInt64 = 0x5EED
                for _ in 0..<46 {
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let x = CGFloat(Double((seed >> 33) % 1000) / 1000.0) * size.width
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let y = CGFloat(Double((seed >> 33) % 1000) / 1000.0) * size.height
                    seed = seed &* 6364136223846793005 &+ 1442695040888963407
                    let radius = CGFloat(0.5 + Double((seed >> 33) % 10) / 10.0)
                    let alpha = 0.10 + Double((seed >> 43) % 18) / 100.0
                    let rect = CGRect(x: x, y: y, width: radius, height: radius)
                    context.fill(Path(ellipseIn: rect), with: .color(Color.white.opacity(alpha)))
                }
            }
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }
}

/// Small uppercase title above a group of controls.
struct PanelTitle: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.semibold))
            .tracking(1.1)
            .foregroundStyle(Color.voidMuted)
    }
}

/// A small rounded glass label for metadata and status.
struct Chip: View {
    let text: String
    let icon: String?
    var tint: Color = .voidInk

    init(_ text: String, icon: String? = nil, tint: Color = .voidInk) {
        self.text = text
        self.icon = icon
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon).font(.caption2)
            }
            Text(text)
                .font(.caption)
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .foregroundStyle(tint)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
    }
}

/// Void's emblem: a dark orb inside a violet-to-cyan ring. Drawn in code so the
/// window, the sidebar and the empty console all share one mark.
struct VoidOrb: View {
    var size: CGFloat = 64
    var glow: Bool = true

    var body: some View {
        ZStack {
            if glow {
                Circle()
                    .fill(Color.voidViolet.opacity(0.55))
                    .frame(width: size * 1.5, height: size * 1.5)
                    .blur(radius: size * 0.42)
            }

            Circle()
                .fill(
                    RadialGradient(
                        colors: [Color.black, Color(red: 0.07, green: 0.05, blue: 0.16), Color.black],
                        center: .center,
                        startRadius: 1,
                        endRadius: size * 0.52
                    )
                )
                .frame(width: size * 0.74, height: size * 0.74)
                .overlay(
                    Circle().strokeBorder(
                        LinearGradient(
                            colors: [Color.white.opacity(0.32), Color.clear],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: max(1, size * 0.025)
                    )
                )

            Circle()
                .trim(from: 0.06, to: 0.94)
                .stroke(Color.voidAuroraRing, style: StrokeStyle(lineWidth: max(2, size * 0.075), lineCap: .round))
                .rotationEffect(.degrees(-72))
                .frame(width: size * 0.92, height: size * 0.92)
                .shadow(color: Color.voidViolet.opacity(0.85), radius: size * 0.12)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A slim rounded bar that shows a 0...1 fraction.
struct MetricBar: View {
    let fraction: Double
    let tint: Color
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule()
                    .fill(LinearGradient(colors: [tint.opacity(0.80), tint], startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(0, min(1, fraction)) * geo.size.width)
            }
        }
        .frame(height: height)
    }
}

/// One label/value line inside a card.
struct InfoRow: View {
    let label: String
    let value: String

    init(_ label: String, _ value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(Color.voidMuted)
            Spacer(minLength: 8)
            Text(value)
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(Color.voidInk)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}

/// Shared size and number formatting for the Status and Analyze viewers.
enum VoidFormat {
    static func bytes(_ value: UInt64) -> String {
        VoidModel.formatVoidSize(Int64(min(value, UInt64(Int64.max))))
    }

    static func bytesFromInt(_ value: Int64) -> String {
        guard value > 0 else { return "\u{2014}" }
        return VoidModel.formatVoidSize(value)
    }
}

/// A glass-friendly text button used inside cards.
struct SoftButtonStyle: ButtonStyle {
    var prominent: Bool = false
    var tint: Color = .voidViolet

    func makeBody(configuration: Configuration) -> some View {
        let fill: AnyShapeStyle = prominent
            ? AnyShapeStyle(LinearGradient(
                colors: [tint, Color.voidIndigo],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
            : AnyShapeStyle(Color.white.opacity(configuration.isPressed ? 0.16 : 0.08))

        return configuration.label
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(Color.voidInk)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .frame(minHeight: 34)
            .background(fill, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    prominent ? Color.white.opacity(0.30) : Color.white.opacity(0.16),
                    lineWidth: 1
                )
            )
            .shadow(color: prominent ? tint.opacity(0.45) : .clear, radius: 12, y: 4)
            .opacity(configuration.isPressed ? 0.86 : 1)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}
