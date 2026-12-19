import SwiftUI
import AppKit

/*
  The Void: the live-clean stage.

  A black hole sits where the scan total used to be: a dark event horizon, a
  thin white-hot photon ring with a warm bloom, and a tilted accretion disk of
  orange, gold and indigo gas that turns around it. Arcs of disk light bend
  over and under the shadow like lensed light, and a few hot spots orbit
  through the gas. Each chip is one real item the engine reported as removed
  over the progress stream; it drifts in from the edge, spirals toward the
  photon ring, stretches, and vanishes. The counter under the hole sums the
  sizes the engine reported. Nothing here invents progress: if the engine
  waits (slow folder, admin prompt), the disk and ring only drift slowly and
  no chip is born.

  The simulation runs in VoidClock, which is driven by TimelineView's dates so
  visual time stops when the window is hidden or the screen sleeps. The delete
  work runs in the engine process on its own; this view only reads progress.
*/

// MARK: - Simulation clock

final class VoidClock {
    private var lastDate: Date?
    private(set) var simTime: Double = 0
    private(set) var ringAngle: Double = 0

    func advance(to date: Date, paused: Bool, state: VoidRunState) -> Double {
        defer { lastDate = date }
        guard let last = lastDate else { return simTime }
        guard !paused else { return simTime }
        let dt = min(max(date.timeIntervalSince(last), 0), 0.1)
        switch state {
        case .working:
            simTime += dt
            ringAngle += dt * 0.55
        case .blocked:
            simTime += dt * 0.20
            ringAngle += dt * 0.10
        case .waiting:
            simTime += dt * 0.35
            ringAngle += dt * 0.14
        case .finished, .failed:
            simTime += dt * 0.12
            ringAngle += dt * 0.08
        }
        return simTime
    }

    var now: Double { simTime }
}

// MARK: - Chip particle

struct VoidChip: Identifiable {
    let id = UUID()
    let name: String
    let icon: String
    let startAngle: Double
    let spin: Double
    let life: Double
    let born: Double
    let startRadiusFactor: Double
}

// MARK: - Stage

struct VoidStageView: View {
    @ObservedObject var model: VoidModel

    @State private var clock = VoidClock()
    @State private var chips: [VoidChip] = []
    @State private var seenCount = 0
    @State private var finishedAt: Date?
    @State private var paused = false

    /// Keep the number of chips low, as the design asks (50 to 100).
    private let maxChips = 72

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: paused)) { timeline in
            let now = clock.advance(to: timeline.date, paused: paused, state: model.voidStatus)
            let pulse = pulseAmount(at: timeline.date)
            Canvas { context, size in
                draw(context: &context, size: size, now: now, pulse: pulse)
            }
        }
        .overlay(alignment: .bottom) { counter }
        .overlay(alignment: .topLeading) { statusChip }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(VoidModel.formatVoidSize(model.removedBytes)) sent to Void, \(model.removedCount) \(model.removedCount == 1 ? "item" : "items"). \(model.voidStatus.statusText)")
        .onAppear { seedFromModel() }
        .onChange(of: model.removedEvents) { _, _ in spawnNew() }
        .onChange(of: model.voidPhase) { _, phase in
            if phase == .finished {
                finishedAt = Date()
            }
        }
        // Pause the animation when the window is hidden or the screen sleeps.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didHideNotification)) { _ in paused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didUnhideNotification)) { _ in paused = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in paused = true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didDeminiaturizeNotification)) { _ in paused = false }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidSleepNotification)) { _ in paused = true }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.screensDidWakeNotification)) { _ in paused = false }
    }

    // MARK: Spawning

    private func seedFromModel() {
        seenCount = model.removedEvents
        if model.voidPhase == .running && chips.isEmpty {
            // The stage appeared in the middle of a run: bring in the most
            // recent real items so the picture is not empty.
            for item in model.removedItems.suffix(18) {
                spawn(item, backdated: true)
            }
        }
        if model.voidPhase == .finished && finishedAt == nil { finishedAt = Date() }
    }

    /// A soft pulse when the run ends: a quick swell, then a slow fade.
    private func pulseAmount(at date: Date) -> CGFloat {
        guard let finishedAt else { return 0 }
        let t = date.timeIntervalSince(finishedAt)
        guard t >= 0, t < 1.0 else { return 0 }
        if t < 0.18 { return CGFloat(t / 0.18) }
        let x = (t - 0.18) / 0.82
        return CGFloat(max(0, 1 - x))
    }

    private func spawnNew() {
        let total = model.removedEvents
        guard total > seenCount else {
            if total < seenCount { seenCount = total }
            return
        }
        // A burst of events becomes at most a small wave of chips per frame.
        let take = min(total - seenCount, 16)
        for item in model.removedItems.suffix(take) {
            spawn(item)
        }
        seenCount = total
    }

    private func spawn(_ item: VoidRemovedItem, backdated: Bool = false) {
        let now = clock.now
        chips.removeAll { now - $0.born > $0.life }
        while chips.count >= maxChips { chips.removeFirst() }

        let icon: String
        if item.sizeText.hasPrefix("owner command") || item.path.hasSuffix(".app") || item.path.hasSuffix(".app/") {
            icon = "folder.fill"
        } else if item.sizeText == "symlink" {
            icon = "link"
        } else {
            icon = "doc.fill"
        }
        let life = 1.85 + Double.random(in: 0...0.55)
        let birth = backdated ? max(0, now - Double.random(in: 0...(life * 0.7))) : now
        chips.append(VoidChip(
            name: Self.shortName(item.name),
            icon: icon,
            startAngle: Double.random(in: 0..<(2 * Double.pi)),
            spin: Double.random(in: 0.7...1.3) * (Bool.random() ? 1 : -1),
            life: life,
            born: birth,
            startRadiusFactor: Double.random(in: 0.44...0.56)
        ))
    }

    private static func shortName(_ name: String) -> String {
        if name.count <= 20 { return name }
        return String(name.prefix(18)) + "\u{2026}"
    }

    // MARK: Overlays

    private var counter: some View {
        VStack(spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(VoidModel.formatVoidSize(model.removedBytes))
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidInk)
                    .contentTransition(.numericText())
                Text("sent to Void")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.voidMuted)
            }
            Text("\(model.removedCount) \(model.removedCount == 1 ? "item" : "items")")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(Color.voidMuted)
        }
        .padding(.bottom, 22)
        .animation(.easeOut(duration: 0.2), value: model.removedBytes)
    }

    private var statusChip: some View {
        HStack(spacing: 6) {
            switch model.voidStatus {
            case .blocked:
                Image(systemName: "hourglass").font(.caption2)
            case .finished, .failed:
                Image(systemName: model.voidStatus == .failed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                    .font(.caption2)
            default:
                ProgressView().controlSize(.mini)
            }
            Text(model.voidStatus.statusText)
                .font(.caption.weight(.medium))
        }
        .foregroundStyle(statusTint)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        .padding(14)
    }

    private var statusTint: Color {
        switch model.voidStatus {
        case .blocked: return .voidWarn
        case .failed: return .voidDanger
        case .finished: return .voidGood
        default: return .voidMuted
        }
    }

    // MARK: Drawing

    private struct VoidStar {
        let x: Double
        let y: Double
        let radius: Double
        let phase: Double
        let speed: Double
        let warm: Bool
    }

    private static let stars: [VoidStar] = {
        var result: [VoidStar] = []
        var seed: UInt64 = 0xB1AC_401E
        func next() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) % 10000) / 10000.0
        }
        for index in 0..<90 {
            result.append(VoidStar(
                x: next(),
                y: next(),
                radius: 0.45 + next() * 1.15,
                phase: next() * Double.pi * 2,
                speed: 0.35 + next() * 0.9,
                warm: index % 5 == 0
            ))
        }
        return result
    }()

    private func draw(context: inout GraphicsContext, size: CGSize, now: Double, pulse: CGFloat) {
        let center = CGPoint(x: size.width / 2, y: size.height * 0.40)
        let ringRadius = min(size.width, size.height) * 0.205

        // Distant stars, dim and steady behind the disk.
        drawStars(context: &context, size: size, now: now)

        // Wide warm-to-indigo glow of the disk and ring.
        let glowRadius = ringRadius * (3.1 + pulse * 0.8)
        let glow = Gradient(stops: [
            .init(color: Color.voidWarm.opacity(0.32 + pulse * 0.22), location: 0.0),
            .init(color: Color.voidGold.opacity(0.14), location: 0.30),
            .init(color: Color.voidIndigo.opacity(0.20 + pulse * 0.08), location: 0.60),
            .init(color: Color.clear, location: 1.0)
        ])
        let glowRect = CGRect(x: center.x - glowRadius, y: center.y - glowRadius, width: glowRadius * 2, height: glowRadius * 2)
        context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(glow, center: center, startRadius: ringRadius * 0.45, endRadius: glowRadius)
        )

        // The far half of the accretion disk, behind the hole.
        drawDisk(context: &context, center: center, ringRadius: ringRadius, now: now, pulse: pulse, front: false)

        // Chips spiral from the edges toward the photon ring, behind the shadow.
        drawChips(context: &context, size: size, center: center, ringRadius: ringRadius, now: now)

        // Event horizon: a true black shadow with a faint indigo lip.
        let holeRadius = ringRadius * 0.985 * (1 + pulse * 0.05)
        let holeRect = CGRect(x: center.x - holeRadius, y: center.y - holeRadius, width: holeRadius * 2, height: holeRadius * 2)
        context.fill(
            Path(ellipseIn: holeRect),
            with: .radialGradient(
                Gradient(stops: [
                    .init(color: Color.black, location: 0.0),
                    .init(color: Color.black, location: 0.78),
                    .init(color: Color(red: 0.045, green: 0.032, blue: 0.115), location: 1.0)
                ]),
                center: center,
                startRadius: 0,
                endRadius: holeRadius
            )
        )

        // Lensed light: thin arcs of disk wrapped over and under the shadow.
        drawLensedHalo(context: &context, center: center, ringRadius: ringRadius, pulse: pulse)

        // The near half of the disk sweeps across the lower part of the shadow.
        drawDisk(context: &context, center: center, ringRadius: ringRadius, now: now, pulse: pulse, front: true)

        // Photon ring: a thin white-hot edge with a soft bloom that pulses at the end.
        drawPhotonRing(context: &context, center: center, ringRadius: ringRadius, now: now, pulse: pulse)
    }

    private func drawStars(context: inout GraphicsContext, size: CGSize, now: Double) {
        for star in Self.stars {
            let twinkle = 0.18 + 0.30 * (0.5 + 0.5 * sin(now * star.speed + star.phase))
            let x = CGFloat(star.x) * size.width
            let y = CGFloat(star.y) * size.height
            let r = CGFloat(star.radius)
            let rect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
            let color = star.warm ? Color.voidGold : Color.white
            context.fill(Path(ellipseIn: rect), with: .color(color.opacity(twinkle)))
        }
    }

    /// A tilted, squashed disk of orbiting gas. `front` draws the near half that
    /// crosses in front of the shadow; the other call draws the far half behind it.
    private func drawDisk(context: inout GraphicsContext, center: CGPoint, ringRadius: CGFloat, now: Double, pulse: CGFloat, front: Bool) {
        let squash: CGFloat = 0.34
        let outer = ringRadius * 2.65

        var disk = context
        disk.translateBy(x: center.x, y: center.y)
        disk.rotate(by: .radians(-0.22))
        disk.scaleBy(x: 1, y: squash)
        let clipRect = CGRect(x: -outer, y: front ? 0 : -outer, width: outer * 2, height: outer)
        disk.clip(to: Path(clipRect))

        let bands = 8
        for index in 0..<bands {
            let t = Double(index) / Double(bands - 1)
            let radius = ringRadius * CGFloat(1.26 + 1.20 * t)
            let width = ringRadius * CGFloat(0.16 - 0.105 * t)
            let angle = now * (1.05 - 0.40 * t) + Double(index) * 0.37
            let alpha = (front ? 0.95 : 0.62) * (1.0 - 0.55 * t)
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

        // Hot spots: bright fragments of gas that orbit through the disk.
        for spot in 0..<5 {
            let radius = ringRadius * CGFloat(1.38 + 0.22 * Double(spot))
            let start = now * (1.15 + 0.16 * Double(spot)) + Double(spot) * 1.7
            let length = 0.42 + 0.10 * Double(spot)
            let arc = Path { path in
                path.addArc(center: .zero, radius: radius, startAngle: .radians(start), endAngle: .radians(start + length), clockwise: false)
            }
            var glow = disk
            glow.addFilter(.blur(radius: ringRadius * 0.10))
            glow.stroke(
                arc,
                with: .color(Color.voidWarm.opacity(0.55 + 0.25 * pulse)),
                style: StrokeStyle(lineWidth: ringRadius * 0.075, lineCap: .round)
            )
            disk.stroke(
                arc,
                with: .color(Color(red: 1.0, green: 0.86, blue: 0.62).opacity(0.85)),
                style: StrokeStyle(lineWidth: ringRadius * 0.032, lineCap: .round)
            )
        }
    }

    /// Light from the far side of the disk, bent around the shadow into thin
    /// arcs above and below the hole.
    private func drawLensedHalo(context: inout GraphicsContext, center: CGPoint, ringRadius: CGFloat, pulse: CGFloat) {
        let haloRadius = ringRadius * 1.10
        let upper = Path { path in
            path.addArc(center: center, radius: haloRadius, startAngle: .degrees(196), endAngle: .degrees(344), clockwise: false)
        }
        let lower = Path { path in
            path.addArc(center: center, radius: haloRadius * 1.04, startAngle: .degrees(20), endAngle: .degrees(160), clockwise: false)
        }
        var glow = context
        glow.addFilter(.blur(radius: ringRadius * 0.10))
        glow.stroke(upper, with: .color(Color.voidGold.opacity(0.50 + 0.25 * pulse)), style: StrokeStyle(lineWidth: ringRadius * 0.07, lineCap: .round))
        glow.stroke(lower, with: .color(Color.voidWarm.opacity(0.42 + 0.20 * pulse)), style: StrokeStyle(lineWidth: ringRadius * 0.075, lineCap: .round))

        let left = CGPoint(x: center.x - ringRadius * 1.2, y: center.y)
        let right = CGPoint(x: center.x + ringRadius * 1.2, y: center.y)
        context.stroke(
            upper,
            with: .linearGradient(
                Gradient(colors: [
                    Color.voidGold.opacity(0.22),
                    Color(red: 1.0, green: 0.90, blue: 0.70).opacity(0.82),
                    Color.voidGold.opacity(0.20)
                ]),
                startPoint: left,
                endPoint: right
            ),
            style: StrokeStyle(lineWidth: ringRadius * 0.032, lineCap: .round)
        )
        context.stroke(
            lower,
            with: .linearGradient(
                Gradient(colors: [
                    Color.voidWarm.opacity(0.18),
                    Color.voidGold.opacity(0.72),
                    Color.voidWarm.opacity(0.18)
                ]),
                startPoint: left,
                endPoint: right
            ),
            style: StrokeStyle(lineWidth: ringRadius * 0.035, lineCap: .round)
        )
    }

    /// The thin bright ring at the edge of the shadow. It turns slowly and
    /// brightens with the finishing pulse.
    private func drawPhotonRing(context: inout GraphicsContext, center: CGPoint, ringRadius: CGFloat, now: Double, pulse: CGFloat) {
        let radius = ringRadius * (1.015 + pulse * 0.06)
        let rect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
        let angle = now * 0.55
        let colors: [Color] = [
            Color.voidGold,
            Color.voidWarm,
            Color(red: 1.0, green: 0.90, blue: 0.72),
            Color.voidGold,
            Color.voidIndigo.opacity(0.80),
            Color.voidWarm,
            Color.voidGold
        ]
        let ring = Path(ellipseIn: rect)

        var bloom = context
        bloom.addFilter(.blur(radius: ringRadius * (0.14 + 0.10 * pulse)))
        bloom.stroke(
            ring,
            with: .conicGradient(Gradient(colors: colors.map { $0.opacity(0.70) }), center: center, angle: .radians(angle)),
            lineWidth: ringRadius * (0.105 + 0.05 * pulse)
        )

        context.stroke(
            ring,
            with: .conicGradient(Gradient(colors: colors), center: center, angle: .radians(angle)),
            lineWidth: ringRadius * (0.052 + 0.018 * pulse)
        )

        // White-hot rim on the approaching side.
        let hot = Path(ellipseIn: rect.insetBy(dx: radius * 0.012, dy: radius * 0.012))
        context.stroke(
            hot,
            with: .conicGradient(
                Gradient(colors: [
                    Color.white.opacity(0.82 + 0.18 * pulse),
                    Color.white.opacity(0.25),
                    Color.white.opacity(0.08),
                    Color.white.opacity(0.02),
                    Color.white.opacity(0.35),
                    Color.white.opacity(0.82 + 0.18 * pulse)
                ]),
                center: center,
                angle: .radians(angle * 0.35)
            ),
            lineWidth: max(0.8, ringRadius * 0.016)
        )
    }

    private func drawChips(context: inout GraphicsContext, size: CGSize, center: CGPoint, ringRadius: CGFloat, now: Double) {
        let diagonal = hypot(size.width, size.height)
        let target = ringRadius * 1.04
        for chip in chips {
            let age = now - chip.born
            guard age >= 0, age < chip.life else { continue }
            let p = min(1, max(0, age / chip.life))

            let startR = diagonal * CGFloat(chip.startRadiusFactor)
            let radius = startR + (target - startR) * CGFloat(pow(p, 2.0))
            let angle = chip.startAngle + chip.spin * age * (0.4 + 0.85 * p)
            let point = CGPoint(
                x: center.x + CGFloat(cos(angle)) * radius,
                y: center.y + CGFloat(sin(angle)) * radius
            )

            let fadeIn = min(1, p / 0.12)
            let fadeOut = min(1, (1 - p) / 0.16)
            let alpha = max(0, min(fadeIn, fadeOut))
            let stretch = CGFloat(1 + 1.25 * pow(p, 4))
            let squeeze = 1 / sqrt(stretch)

            let chipWidth = min(CGFloat(chip.name.count) * 6.4 + 34, 152)
            let chipHeight: CGFloat = 22

            var ctx = context
            ctx.opacity = alpha
            ctx.translateBy(x: point.x, y: point.y)
            ctx.rotate(by: .radians(angle + Double.pi / 2))
            ctx.scaleBy(x: stretch, y: squeeze)

            let rect = CGRect(x: -chipWidth / 2, y: -chipHeight / 2, width: chipWidth, height: chipHeight)
            let shape = Path(roundedRect: rect, cornerRadius: 7)
            ctx.fill(shape, with: .color(Color(red: 0.10, green: 0.08, blue: 0.24).opacity(0.88)))
            ctx.stroke(shape, with: .color(Color.voidViolet.opacity(0.45)), lineWidth: 0.8)

            var icon = ctx.resolve(Image(systemName: chip.icon))
            icon.shading = .color(Color.voidWarm)
            ctx.draw(icon, at: CGPoint(x: rect.minX + 11, y: 0), anchor: .center)

            ctx.draw(
                Text(chip.name)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.voidInk),
                at: CGPoint(x: rect.minX + 20, y: 0),
                anchor: .leading
            )
        }
    }
}

// MARK: - Run screen

struct VoidRunView: View {
    @ObservedObject var model: VoidModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showOutput = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            stageCard
        }
        .padding(20)
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.voidWarm.opacity(0.22))
                    .frame(width: 48, height: 48)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
                Image(systemName: model.selected.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.voidInk)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(model.voidPhase == .running ? "Sending to Void" : "Sent to Void")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.voidInk)
                Text(model.voidPhase == .running
                     ? "Each chip is a real item the engine reported. Nothing moves without real work."
                     : "The run finished.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            if model.voidPhase == .running {
                Button {
                    model.stop()
                } label: {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(SoftButtonStyle())
                .help("Stop cleaning (⌘.)")
            }
        }
        .padding(16)
        .voidGlass(cornerRadius: 22, tint: 0.10)
    }

    // MARK: Stage card

    private var stageCard: some View {
        VStack(spacing: 0) {
            if reduceMotion {
                reducedStage
            } else if model.voidPhase == .finished && model.showVoidResult {
                resultView
            } else {
                VoidStageView(model: model)
            }
            if showOutput && !model.output.isEmpty {
                Divider().overlay(Color.white.opacity(0.10))
                outputPane
                    .frame(height: 130)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }

    // MARK: Reduce Motion: plain list + progress bar

    @ViewBuilder
    private var reducedStage: some View {
        if model.voidPhase == .running {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(model.voidStatus.statusText)
                        .font(.callout)
                        .foregroundStyle(Color.voidMuted)
                    Spacer(minLength: 8)
                    Text("\(VoidModel.formatVoidSize(model.removedBytes)) · \(model.removedCount) \(model.removedCount == 1 ? "item" : "items")")
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.voidInk)
                }
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(Color.voidWarm)
                Divider().overlay(Color.white.opacity(0.10))
                removedList
            }
            .padding(16)
        } else {
            resultView
        }
    }

    private var removedList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                if model.removedItems.isEmpty {
                    Text("Nothing reported yet. Items appear here as soon as the engine removes them.")
                        .font(.callout)
                        .foregroundStyle(Color.voidMuted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                }
                ForEach(Array(model.removedItems.reversed())) { item in
                    HStack(spacing: 8) {
                        Image(systemName: "doc.fill")
                            .font(.caption)
                            .foregroundStyle(Color.voidWarm)
                            .frame(width: 16)
                        Text(item.name)
                            .font(.callout)
                            .foregroundStyle(Color.voidInk)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        if item.bytes > 0 {
                            Text(VoidModel.formatVoidSize(item.bytes))
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(Color.voidMuted)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    // MARK: Result

    private var resultView: some View {
        ScrollView {
            VStack(spacing: 14) {
                VoidOrb(size: 92, glow: true)
                if let result = model.liveResult {
                    Text(VoidModel.formatVoidSize(result.bytes))
                        .font(.system(size: 54, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.voidInk)
                    Text(resultHeadline(result))
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.voidInk)
                        .multilineTextAlignment(.center)
                    Text(resultDetail(result))
                        .font(.callout)
                        .foregroundStyle(Color.voidMuted)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 440)
                        .fixedSize(horizontal: false, vertical: true)
                    if result.failed && !model.output.isEmpty {
                        Text("The engine exited with code \(result.exitCode). Show the output below for details.")
                            .font(.caption)
                            .foregroundStyle(Color.voidWarn)
                            .multilineTextAlignment(.center)
                    }
                    if let notice = model.adminNotice, !notice.isEmpty {
                        Label(notice, systemImage: "lock.open.fill")
                            .font(.caption)
                            .foregroundStyle(Color.voidWarn)
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: 460, alignment: .leading)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Color.voidWarn.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .strokeBorder(Color.voidWarn.opacity(0.28), lineWidth: 1)
                            )
                    }
                }

                HStack(spacing: 10) {
                    Button {
                        model.showHistory()
                    } label: {
                        Label("View History", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(SoftButtonStyle(prominent: true))
                    .help("Open the History tool")

                    Button {
                        model.returnToScan()
                    } label: {
                        Label("New scan", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(SoftButtonStyle())
                    .help("Scan again")

                    if !model.output.isEmpty {
                        Button {
                            withAnimation(.easeOut(duration: 0.18)) { showOutput.toggle() }
                        } label: {
                            Label(showOutput ? "Hide output" : "Show output", systemImage: "terminal")
                        }
                        .buttonStyle(SoftButtonStyle())
                    }
                }
                .padding(.top, 6)
            }
            .padding(28)
            .frame(maxWidth: .infinity)
        }
    }

    private func resultHeadline(_ result: VoidLiveResult) -> String {
        if result.cancelled { return "Stopped before the end" }
        if result.failed { return "The run finished with a problem" }
        if result.items > 0 {
            return "\(result.items) \(result.items == 1 ? "item" : "items") sent to Void"
        }
        if result.optimizations > 0 {
            return "\(result.optimizations) \(result.optimizations == 1 ? "optimization" : "optimizations") applied"
        }
        return "Nothing needed doing"
    }

    private func resultDetail(_ result: VoidLiveResult) -> String {
        var parts: [String] = []
        if result.bytes == 0 {
            parts.append(result.optimizations > 0 && result.items == 0
                         ? "Maintenance tasks ran in place; no files were removed."
                         : "No space was freed this run.")
        } else {
            parts.append("\(VoidModel.formatVoidSize(result.bytes)) removed in total.")
        }
        parts.append(String(format: "Took %.1f s.", result.elapsed))
        if result.optimizations > 0 {
            parts.append("Applied \(result.optimizations) \(result.optimizations == 1 ? "optimization" : "optimizations").")
        }
        if result.cancelled {
            parts.append("You stopped this run; items removed before the stop are counted.")
        }
        return parts.joined(separator: " ")
    }

    // MARK: Output

    private var outputPane: some View {
        ScrollView {
            Text(model.output)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(Color(red: 0.89, green: 0.88, blue: 0.99))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
    }
}
