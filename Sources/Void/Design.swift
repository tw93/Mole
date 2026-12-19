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

/// Void's emblem: a small animated black hole. It has a dark shadow, a turning
/// orange, gold and indigo accretion disk, lensed arcs and a bright photon
/// ring, like the big stage in a smaller frame. Every Void mark in the app
/// shares this view. It pauses when the window is hidden or the screen sleeps,
/// and draws one still frame with Reduce Motion on.
struct VoidOrb: View {
    var size: CGFloat = 64
    var glow: Bool = true

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var paused = false

    var body: some View {
        Group {
            if reduceMotion {
                Canvas { context, canvasSize in
                    drawMiniBlackHole(context: &context, canvasSize: canvasSize, time: 2.4, glow: glow)
                }
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: paused)) { timeline in
                    let time = timeline.date.timeIntervalSinceReferenceDate
                    Canvas { context, canvasSize in
                        drawMiniBlackHole(context: &context, canvasSize: canvasSize, time: time, glow: glow)
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in paused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in paused = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in paused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in paused = false }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in paused = true }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in paused = false }
    }
}

private struct VoidMiniStar {
    let x: Double
    let y: Double
    let radius: Double
    let phase: Double
    let speed: Double
    let warm: Bool
}

private let voidMiniStars: [VoidMiniStar] = {
    var result: [VoidMiniStar] = []
    var seed: UInt64 = 0x5A17_0B1E
    func next() -> Double {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Double((seed >> 33) % 10000) / 10000.0
    }
    for index in 0..<16 {
        result.append(VoidMiniStar(
            x: next(),
            y: next(),
            radius: 0.55 + next() * 0.75,
            phase: next() * Double.pi * 2,
            speed: 0.4 + next() * 0.9,
            warm: index % 4 == 0
        ))
    }
    return result
}()

private func drawMiniBlackHole(context: inout GraphicsContext, canvasSize: CGSize, time: Double, glow: Bool) {
    let side = min(canvasSize.width, canvasSize.height)
    guard side > 2 else { return }
    let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
    let ring = side * 0.235
    let breathing = 0.5 + 0.5 * sin(time * 0.8)

    // Soft warm and indigo halo around the hole.
    if glow {
        let halo = ring * 2.15
        let rect = CGRect(x: center.x - halo, y: center.y - halo, width: halo * 2, height: halo * 2)
        context.fill(
            Path(ellipseIn: rect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: Color.voidWarm.opacity(0.34 + 0.08 * breathing), location: 0.0),
                    .init(color: Color.voidGold.opacity(0.12), location: 0.34),
                    .init(color: Color.voidIndigo.opacity(0.20), location: 0.62),
                    .init(color: Color.clear, location: 1.0)
                ]),
                center: center,
                startRadius: ring * 0.45,
                endRadius: halo
            )
        )
    }

    // A few dim stars twinkle behind the disk.
    let offsetX = (canvasSize.width - side) / 2
    let offsetY = (canvasSize.height - side) / 2
    for star in voidMiniStars.prefix(side >= 70 ? 16 : 8) {
        let twinkle = 0.16 + 0.34 * (0.5 + 0.5 * sin(time * star.speed + star.phase))
        let x = offsetX + CGFloat(star.x) * side
        let y = offsetY + CGFloat(star.y) * side
        let radius = CGFloat(max(0.5, star.radius * side * 0.011))
        let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
        let color = star.warm ? Color.voidGold : Color.white
        context.fill(Path(ellipseIn: rect), with: .color(color.opacity(twinkle)))
    }

    // The far half of the accretion disk, behind the hole.
    drawMiniDisk(context: &context, center: center, ring: ring, time: time, front: false)

    // Event horizon: a true black shadow with a faint indigo lip.
    let hole = ring * 0.985
    let holeRect = CGRect(x: center.x - hole, y: center.y - hole, width: hole * 2, height: hole * 2)
    context.fill(
        Path(ellipseIn: holeRect),
        with: .radialGradient(
            Gradient(stops: [
                .init(color: Color.black, location: 0.0),
                .init(color: Color.black, location: 0.80),
                .init(color: Color(red: 0.05, green: 0.035, blue: 0.13), location: 1.0)
            ]),
            center: center,
            startRadius: 0,
            endRadius: hole
        )
    )

    // Lensed light: thin arcs of disk wrapped over and under the shadow.
    let haloRadius = ring * 1.10
    let upper = Path { path in
        path.addArc(center: center, radius: haloRadius, startAngle: .degrees(198), endAngle: .degrees(342), clockwise: false)
    }
    let lower = Path { path in
        path.addArc(center: center, radius: haloRadius * 1.03, startAngle: .degrees(22), endAngle: .degrees(158), clockwise: false)
    }
    context.stroke(upper, with: .color(Color.voidGold.opacity(0.78)), style: StrokeStyle(lineWidth: max(1, ring * 0.085), lineCap: .round))
    context.stroke(lower, with: .color(Color.voidWarm.opacity(0.70)), style: StrokeStyle(lineWidth: max(1, ring * 0.09), lineCap: .round))

    // The near half of the disk crosses in front of the shadow.
    drawMiniDisk(context: &context, center: center, ring: ring, time: time, front: true)

    // Photon ring: a bright turning ring with a soft bloom and a white-hot rim.
    let ringRect = CGRect(x: center.x - ring, y: center.y - ring, width: ring * 2, height: ring * 2)
    let angle = time * 0.55
    let colors: [Color] = [
        Color.voidGold,
        Color.voidWarm,
        Color(red: 1.0, green: 0.90, blue: 0.72),
        Color.voidGold,
        Color.voidIndigo.opacity(0.85),
        Color.voidWarm,
        Color.voidGold
    ]
    let ringPath = Path(ellipseIn: ringRect)

    var bloom = context
    bloom.addFilter(.blur(radius: max(1, ring * 0.16)))
    bloom.stroke(
        ringPath,
        with: .conicGradient(Gradient(colors: colors.map { $0.opacity(0.72) }), center: center, angle: .radians(angle)),
        lineWidth: max(1.6, ring * 0.22)
    )

    context.stroke(
        ringPath,
        with: .conicGradient(Gradient(colors: colors), center: center, angle: .radians(angle)),
        lineWidth: max(1.2, ring * 0.12)
    )

    let hotRect = ringRect.insetBy(dx: ring * 0.012, dy: ring * 0.012)
    context.stroke(
        Path(ellipseIn: hotRect),
        with: .conicGradient(
            Gradient(colors: [
                Color.white.opacity(0.85),
                Color.white.opacity(0.22),
                Color.white.opacity(0.06),
                Color.white.opacity(0.02),
                Color.white.opacity(0.32),
                Color.white.opacity(0.85)
            ]),
            center: center,
            angle: .radians(angle * 0.35)
        ),
        lineWidth: max(0.8, ring * 0.045)
    )
}

/// A tilted, squashed disk of orbiting gas for the small emblem.
private func drawMiniDisk(context: inout GraphicsContext, center: CGPoint, ring: CGFloat, time: Double, front: Bool) {
    let squash: CGFloat = 0.34
    let outer = ring * 1.95

    var disk = context
    disk.translateBy(x: center.x, y: center.y)
    disk.rotate(by: .radians(-0.22))
    disk.scaleBy(x: 1, y: squash)
    disk.clip(to: Path(CGRect(x: -outer, y: front ? 0 : -outer, width: outer * 2, height: outer)))

    let bands = 4
    for index in 0..<bands {
        let t = Double(index) / Double(bands - 1)
        let radius = ring * CGFloat(1.24 + 0.68 * t)
        let width = ring * CGFloat(0.22 - 0.13 * t)
        let angle = time * (1.05 - 0.40 * t) + Double(index) * 0.52
        let alpha = (front ? 0.95 : 0.60) * (1.0 - 0.5 * t)
        let colors: [Color] = [
            Color.voidWarm.opacity(0.0),
            Color.voidWarm.opacity(alpha),
            Color.voidGold.opacity(alpha),
            Color(red: 1.0, green: 0.88, blue: 0.66).opacity(alpha * 0.95),
            Color.voidWarm.opacity(alpha * 0.85),
            Color.voidIndigo.opacity(alpha * 0.55),
            Color.voidWarm.opacity(0.0)
        ]
        let rect = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
        disk.stroke(
            Path(ellipseIn: rect),
            with: .conicGradient(Gradient(colors: colors), center: .zero, angle: .radians(angle)),
            lineWidth: width
        )
    }

    // One bright hot spot that orbits through the disk.
    let spotRadius = ring * 1.52
    let start = time * 1.2
    let arc = Path { path in
        path.addArc(center: .zero, radius: spotRadius, startAngle: .radians(start), endAngle: .radians(start + 0.5), clockwise: false)
    }
    var glow = disk
    glow.addFilter(.blur(radius: max(1, ring * 0.12)))
    glow.stroke(arc, with: .color(Color.voidWarm.opacity(0.65)), style: StrokeStyle(lineWidth: max(1.4, ring * 0.13), lineCap: .round))
    disk.stroke(arc, with: .color(Color(red: 1.0, green: 0.86, blue: 0.62).opacity(0.9)), style: StrokeStyle(lineWidth: max(0.8, ring * 0.055), lineCap: .round))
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
