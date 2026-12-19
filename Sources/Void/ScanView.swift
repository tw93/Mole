import SwiftUI

/*
  The start screen. One read-only scan shows the possible saving and the item
  counts. Clean and Optimize are preselected when the scan finds work for them;
  the engine's own safety rules decide what counts as safe. Send to Void runs
  the selected groups behind the Void stage. Slim has its own button because it
  changes apps and needs its own preview.
*/

struct ScanView: View {
    @ObservedObject var model: VoidModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            card
        }
        .padding(20)
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.voidViolet.opacity(0.24))
                    .frame(width: 48, height: 48)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 1)
                    )
                Image(systemName: "viewfinder")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.voidInk)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Scan")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.voidInk)
                Text("A read-only look at what Void can free on this Mac.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
            }

            Spacer(minLength: 12)

            Button {
                model.startScan()
            } label: {
                Label("Rescan", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SoftButtonStyle())
            .disabled(model.scanPhase == .scanning || model.running)
            .help("Scan again. This is read-only.")
        }
        .padding(16)
        .voidGlass(cornerRadius: 22, tint: 0.10)
    }

    // MARK: - Card

    private var card: some View {
        ZStack {
            switch model.scanPhase {
            case .idle, .scanning:
                scanningState
            case .failed:
                failedState
            case .ready:
                readyState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }

    private var scanningState: some View {
        VStack(spacing: 16) {
            VoidOrb(size: 112, glow: true)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Scanning…")
                    .font(.headline)
                    .foregroundStyle(Color.voidInk)
            }
            Text("Void is reading caches, logs, app leftovers, project artifacts and maintenance tasks. Nothing is removed.")
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var failedState: some View {
        VStack(spacing: 14) {
            VoidOrb(size: 96, glow: false)
            Text("The scan did not finish")
                .font(.headline)
                .foregroundStyle(Color.voidInk)
            Text(model.scanError ?? "Unknown problem.")
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                model.startScan()
            } label: {
                Label("Try again", systemImage: "arrow.clockwise")
            }
            .buttonStyle(SoftButtonStyle(prominent: true))
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Ready

    private var readyState: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                hero
                selection
                details
                Text("This scan covers your user files. System caches are not included; use Clean in Terminal for those. Slim is separate.")
                    .font(.caption)
                    .foregroundStyle(Color.voidMuted)
                    .fixedSize(horizontal: false, vertical: true)
                actions
            }
            .padding(22)
        }
    }

    private var cleanScan: VoidCleanScan? { model.scanClean }
    private var optimizeScan: VoidOptimizeScan? { model.scanOptimize }
    private var possibleBytes: Int64 { cleanScan?.bytes ?? 0 }
    private var possibleItems: Int { cleanScan?.items ?? 0 }

    private var hero: some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(VoidModel.formatVoidSize(possibleBytes))
                    .font(.system(size: 50, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidInk)
                Text("possible saving")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.voidMuted)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 5) {
                Chip("\(possibleItems) \(possibleItems == 1 ? "item" : "items")",
                     icon: "doc.on.doc",
                     tint: .voidCyan)
                if let optimizeScan, optimizeScan.available, optimizeScan.tasks > 0 {
                    Chip("\(optimizeScan.tasks) \(optimizeScan.tasks == 1 ? "optimization" : "optimizations")",
                         icon: "wand.and.stars",
                         tint: .voidGood)
                }
            }
        }
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelTitle("Send to Void")

            VStack(spacing: 0) {
                cleanRow
                if let optimizeScan {
                    Divider().overlay(Color.white.opacity(0.08))
                    optimizeRow(optimizeScan)
                }
            }
            .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            )

            Text("Safe items are selected by default. The engine checks every item again at run time.")
                .font(.caption)
                .foregroundStyle(Color.voidMuted)
        }
    }

    private var cleanRow: some View {
        Toggle(isOn: $model.scanCleanSelected) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.callout)
                    .foregroundStyle(Color.voidViolet)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Clean + leftovers")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.voidInk)
                    Text("Caches, logs, app leftovers and project artifacts")
                        .font(.caption)
                        .foregroundStyle(Color.voidMuted)
                }
                Spacer(minLength: 8)
                Text(possibleItems == 0
                     ? "Nothing found"
                     : "\(possibleItems) \(possibleItems == 1 ? "item" : "items") · \(VoidModel.formatVoidSize(possibleBytes))")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(possibleItems == 0)
        .padding(14)
    }

    private func optimizeRow(_ optimizeScan: VoidOptimizeScan) -> some View {
        Toggle(isOn: $model.scanOptimizeSelected) {
            HStack(spacing: 10) {
                Image(systemName: "wand.and.stars")
                    .font(.callout)
                    .foregroundStyle(Color.voidCyan)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Optimize")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.voidInk)
                    Text("Refresh caches and services, repair safe settings")
                        .font(.caption)
                        .foregroundStyle(Color.voidMuted)
                }
                Spacer(minLength: 8)
                Text(optimizeScan.tasks > 0
                     ? "\(optimizeScan.tasks) \(optimizeScan.tasks == 1 ? "task" : "tasks")"
                     : optimizeScan.note)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(optimizeScan.available ? Color.voidMuted : Color.voidWarn)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 200, alignment: .trailing)
            }
        }
        .toggleStyle(.checkbox)
        .disabled(!optimizeScan.available || optimizeScan.tasks == 0)
        .padding(14)
    }

    @ViewBuilder
    private var details: some View {
        if let sections = cleanScan?.sections, !sections.isEmpty {
            DisclosureGroup {
                VStack(spacing: 7) {
                    ForEach(sections) { section in
                        HStack(spacing: 8) {
                            Text(section.name)
                                .font(.callout)
                                .foregroundStyle(Color.voidInk)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(section.items) \(section.items == 1 ? "item" : "items")")
                                .font(.caption)
                                .monospacedDigit()
                                .foregroundStyle(Color.voidMuted)
                            Text(VoidModel.formatVoidSize(section.bytes))
                                .font(.caption.weight(.medium))
                                .monospacedDigit()
                                .foregroundStyle(Color.voidInk)
                                .frame(width: 76, alignment: .trailing)
                        }
                        .padding(.vertical, 2)
                    }
                }
                .padding(.top, 8)
            } label: {
                PanelTitle("What the scan found")
            }
            .padding(14)
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var actions: some View {
        HStack(spacing: 10) {
            Button {
                model.requestVoidBatch()
            } label: {
                Label("Send to Void", systemImage: "sparkles")
            }
            .buttonStyle(SoftButtonStyle(prominent: true, tint: .voidWarm))
            .disabled(!model.hasVoidSelection || model.running)
            .help("Run the selected groups behind the Void")

            Button {
                model.openSlimPreview()
            } label: {
                Label("Slim", systemImage: "scissors")
            }
            .buttonStyle(SoftButtonStyle())
            .help("Preview Intel code removal. Slim has its own read-only preview.")

            Spacer(minLength: 8)

            Text(model.hasVoidSelection ? "Nothing is removed before you confirm." : "Select at least one group.")
                .font(.caption)
                .foregroundStyle(Color.voidMuted)
        }
    }
}
