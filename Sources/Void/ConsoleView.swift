import SwiftUI

struct ConsoleView: View {
    @ObservedObject var model: VoidModel

    var body: some View {
        if model.voidPhase != .idle {
            VoidRunView(model: model)
        } else if model.selected == .status {
            StatusView(model: model)
        } else if model.selected == .analyze {
            AnalyzeView(model: model)
        } else {
            VStack(alignment: .leading, spacing: 14) {
                header
                outputCard
            }
            .padding(20)
        }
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
                Image(systemName: model.selected.icon)
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.voidInk)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(model.selected.title)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.voidInk)
                Text(model.selected.detail)
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            controls
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
        }
        .padding(16)
        .voidGlass(cornerRadius: 22, tint: 0.10)
    }

    private var controls: some View {
        HStack(spacing: 10) {
            if model.selected.supportsDryRun {
                Toggle(isOn: $model.dryRun) {
                    Text("Dry run")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.voidInk)
                        .lineLimit(1)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(model.running)
                .help(model.selected == .clean
                      ? "Preview only. Turn it off to send a real clean to Void."
                      : "Preview only. Turn it off to run for real in this window.")
            }

            Button {
                model.run()
            } label: {
                Label(model.actionTitle, systemImage: actionIcon)
            }
            .buttonStyle(SoftButtonStyle(prominent: true, tint: actionTint))
            .frame(minWidth: 116)
            .disabled(model.engineURL == nil)
            .help(actionHelp)

            Button {
                model.openInTerminal()
            } label: {
                Label("Terminal", systemImage: "terminal")
            }
            .buttonStyle(SoftButtonStyle())
            .disabled(model.engineURL == nil)
            .help("Open this tool in Terminal (⇧⌘T)")
        }
    }

    private var actionIcon: String {
        if model.running { return "stop.fill" }
        if model.selected == .clean && !model.dryRun { return "sparkles" }
        return "play.fill"
    }

    private var actionTint: Color {
        if model.selected == .clean && !model.dryRun { return .voidWarm }
        return .voidViolet
    }

    private var actionHelp: String {
        if model.selected == .clean && !model.dryRun {
            return "Send this clean to Void (⌘R)"
        }
        if model.selected.isDestructive && !model.dryRun {
            return "Review and run this tool here (⌘R)"
        }
        return "Run this tool in the console (⌘R)"
    }

    // MARK: - Output card

    private var outputCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            statusBar
            Divider().overlay(Color.white.opacity(0.10))

            ZStack {
                if model.output.isEmpty {
                    emptyState
                } else {
                    console
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            PanelTitle("Output")

            if model.selected.supportsDryRun {
                Chip(model.dryRun ? "dry run" : "live",
                     icon: model.dryRun ? "eye" : "bolt.fill",
                     tint: model.dryRun ? .voidCyan : .voidWarn)
            }

            if let notice = model.adminNotice, !notice.isEmpty {
                Chip("admin steps skipped", icon: "lock.open.fill", tint: .voidWarn)
                    .help(notice)
            }

            if model.running {
                ProgressView()
                    .controlSize(.small)
                Text(String(format: "%.1fs", model.elapsed))
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
            } else if let code = model.exitCode {
                Chip(code == 0 ? "done" : "exit \(code)",
                     icon: code == 0 ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                     tint: code == 0 ? .voidGood : .voidWarn)
                if model.elapsed > 0 {
                    Text(String(format: "%.1fs", model.elapsed))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.voidMuted)
                }
            }

            Spacer(minLength: 8)

            if !model.output.isEmpty && !model.running {
                Button("Clear") { model.clearOutput() }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.voidMuted)
                    .help("Clear the output (⌘K)")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var console: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(model.output)
                    .font(.system(size: 12, weight: .regular, design: .monospaced))
                    .foregroundStyle(Color(red: 0.89, green: 0.88, blue: 0.99))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .id(Self.outputAnchor)
            }
            .onChange(of: model.output) { _, _ in
                proxy.scrollTo(Self.outputAnchor, anchor: .bottom)
            }
        }
    }

    private static let outputAnchor = "void-output-bottom"

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 14) {
            VoidOrb(size: 104, glow: true)
            Text(headline)
                .font(.headline)
                .foregroundStyle(Color.voidInk)
            Text(hintText)
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 430)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var headline: String {
        if model.engineURL == nil { return "Engine not found" }
        if model.selected == .clean && !model.dryRun { return "Ready to send to Void" }
        if model.selected == .uninstall { return "Choose apps to uninstall" }
        if model.selected.isDestructive && !model.dryRun { return "Ready to run" }
        return "Ready when you are"
    }

    private var hintText: String {
        if model.engineURL == nil {
            return "The Void engine is missing. Run ./build.sh to build Void.app, or set VOID_ENGINE to the void script."
        }
        if model.selected == .clean && !model.dryRun {
            return "Press Send to Void to clean for real. The engine runs in the background and each item it removes drifts into the black hole. A sheet asks for confirmation and an optional Mac password for admin-only caches. Turn Dry run on to preview the list here first."
        }
        if model.selected == .uninstall {
            return "Press Run to pick apps from your installed applications. Void shows a confirmation sheet, then runs the uninstall here and streams the result in this window. Turn Dry run on to preview without removing anything."
        }
        if model.selected.isDestructive && !model.dryRun {
            return "\(model.selected.title) changes files. Press Run to review it and start it here. Void lists the admin steps that need your Mac password, then the run plays out behind the Void stage. Leave the password blank to skip admin steps."
        }
        if model.selected.isDestructive {
            return "Press Run to preview \(model.selected.title.lowercased()) here. A dry run removes nothing."
        }
        return "Press Run to show \(model.selected.title.lowercased()) output here, or open it in Terminal for the full interactive view."
    }
}
