import SwiftUI
import AppKit

/*
  The Void: the live-clean stage.

  A dark hole with a warm orange ring and an indigo accent sits where the scan
  total used to be. Each chip is one real item the engine reported as removed
  over the progress stream; it drifts in from the edge, spirals toward the ring,
  stretches, and vanishes. The counter under the ring sums the sizes the engine
  reported. Nothing here invents progress: if the engine waits (slow folder,
  admin prompt), the ring only drifts slowly and no chip is born.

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
        if item.sizeText.hasPrefix("owner command") {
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

    private func draw(context: inout GraphicsContext, size: CGSize, now: Double, pulse: CGFloat) {
        let center = CGPoint(x: size.width / 2, y: size.height * 0.40)
        let ringRadius = min(size.width, size.height) * 0.205

        // Soft glow around the ring: warm orange fading through an indigo tint.
        let glowRadius = ringRadius * (2.4 + pulse * 0.7)
        let glow = Gradient(stops: [
            .init(color: Color.voidWarm.opacity(0.30 + pulse * 0.25), location: 0.0),
            .init(color: Color.voidIndigo.opacity(0.16 + pulse * 0.10), location: 0.55),
            .init(color: Color.clear, location: 1.0)
        ])
        let glowRect = CGRect(x: center.x - glowRadius, y: center.y - glowRadius, width: glowRadius * 2, height: glowRadius * 2)
        context.fill(
            Path(ellipseIn: glowRect),
            with: .radialGradient(glow, center: center, startRadius: ringRadius * 0.55, endRadius: glowRadius)
        )

        // Chips spiral from the edges toward the ring, behind the hole.
        drawChips(context: &context, size: size, center: center, ringRadius: ringRadius, now: now)

        // The hole: a dark centre with a faint rim highlight.
        let holeRadius = ringRadius * 0.985 * (1 + pulse * 0.06)
        let holeRect = CGRect(x: center.x - holeRadius, y: center.y - holeRadius, width: holeRadius * 2, height: holeRadius * 2)
        context.fill(
            Path(ellipseIn: holeRect),
            with: .radialGradient(
                Gradient(colors: [Color.black, Color(red: 0.055, green: 0.04, blue: 0.14), Color.black]),
                center: center,
                startRadius: holeRadius * 0.05,
                endRadius: holeRadius
            )
        )
        let rimRect = holeRect.insetBy(dx: ringRadius * 0.08, dy: ringRadius * 0.08)
        context.stroke(
            Path(ellipseIn: rimRect),
            with: .linearGradient(
                Gradient(colors: [Color.white.opacity(0.16), Color.clear]),
                startPoint: CGPoint(x: center.x - ringRadius, y: center.y - ringRadius),
                endPoint: CGPoint(x: center.x + ringRadius, y: center.y + ringRadius)
            ),
            lineWidth: max(1, ringRadius * 0.035)
        )

        // The ring: warm orange to gold, with an indigo accent, slowly turning.
        let ringR = ringRadius * (1 + pulse * 0.10)
        let ringRect = CGRect(x: center.x - ringR, y: center.y - ringR, width: ringR * 2, height: ringR * 2)
        let ringGradient = Gradient(colors: [
            Color.voidWarm,
            Color.voidGold,
            Color(red: 1.0, green: 0.72, blue: 0.42),
            Color.voidIndigo.opacity(0.85),
            Color.voidWarm
        ])
        context.stroke(
            Path(ellipseIn: ringRect),
            with: .conicGradient(ringGradient, center: center, angle: .radians(clock.ringAngle)),
            lineWidth: max(2, ringRadius * 0.075) * (1 + pulse * 0.35)
        )
        context.stroke(
            Path(ellipseIn: ringRect),
            with: .color(Color.white.opacity(0.32 + pulse * 0.40)),
            lineWidth: max(0.8, ringRadius * 0.022)
        )
    }

    private func drawChips(context: inout GraphicsContext, size: CGSize, center: CGPoint, ringRadius: CGFloat, now: Double) {
        let diagonal = hypot(size.width, size.height)
        let target = ringRadius * 1.02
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
                     ? "Clean is running. Each chip is a real item the engine removed."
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
        if result.failed { return "Clean finished with a problem" }
        return result.items == 0
            ? "Nothing needed cleaning"
            : "\(result.items) \(result.items == 1 ? "item" : "items") sent to Void"
    }

    private func resultDetail(_ result: VoidLiveResult) -> String {
        var parts: [String] = []
        parts.append(result.bytes == 0
                     ? "No space was freed this run."
                     : "\(VoidModel.formatVoidSize(result.bytes)) removed in total.")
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
