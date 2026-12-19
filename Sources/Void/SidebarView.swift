import SwiftUI

struct SidebarView: View {
    @ObservedObject var model: VoidModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brand
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 14)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    tools
                    thisMac
                    if let problem = model.engineError {
                        engineWarning(problem)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }

            footer
        }
        .background(.ultraThinMaterial)
        .background(Color.voidDeep.opacity(0.40))
    }

    // MARK: - Brand

    private var brand: some View {
        HStack(spacing: 12) {
            VoidOrb(size: 42, glow: true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Void")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.voidInk)
                Text("Deep clean for your Mac")
                    .font(.caption)
                    .foregroundStyle(Color.voidMuted)
            }
            Spacer(minLength: 0)
        }
    }

    // MARK: - Tools

    private var tools: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelTitle("Tools")
                .padding(.leading, 4)

            VStack(spacing: 3) {
                ToolRow(icon: "viewfinder",
                        title: "Scan",
                        detail: "See what Void can free",
                        selected: model.showScan && model.voidPhase == .idle) {
                    if model.running { return }
                    if model.voidPhase == .finished {
                        model.returnToScan()
                    } else {
                        model.showScan = true
                        if model.scanPhase == .idle { model.startScan() }
                    }
                }
                ForEach(VoidTool.allCases) { tool in
                    ToolRow(icon: tool.icon,
                            title: tool.title,
                            detail: tool.detail,
                            selected: !model.showScan && model.selected == tool) {
                        model.select(tool)
                    }
                }
            }
            .padding(6)
            .voidGlass(cornerRadius: 18, tint: 0.08)
        }
    }

    // MARK: - This Mac

    private var thisMac: some View {
        VStack(alignment: .leading, spacing: 8) {
            PanelTitle("This Mac")
                .padding(.leading, 4)

            VStack(alignment: .leading, spacing: 2) {
                if model.facts.isEmpty {
                    Text("Reading system details…")
                        .font(.caption)
                        .foregroundStyle(Color.voidMuted)
                        .padding(.vertical, 6)
                } else {
                    ForEach(model.facts) { fact in
                        HStack(spacing: 9) {
                            Image(systemName: fact.icon)
                                .font(.caption)
                                .frame(width: 16)
                                .foregroundStyle(Color.voidCyan)
                            Text(fact.text)
                                .font(.caption)
                                .foregroundStyle(Color.voidMuted)
                                .monospacedDigit()
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
            }
            .padding(10)
            .voidGlass(cornerRadius: 16, tint: 0.05)
        }
    }

    private func engineWarning(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(Color.voidWarn)
            Text(text)
                .font(.caption)
                .foregroundStyle(Color.voidMuted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(Color.voidWarn.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.voidWarn.opacity(0.30), lineWidth: 1)
        )
    }

    // MARK: - Footer

    private var footer: some View {
        HStack {
            Text("Void \(model.version)")
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(Color.voidFaint)
            Spacer()
            Text("Fork of Mole · GPL-3.0")
                .font(.caption2)
                .foregroundStyle(Color.voidFaint)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)
        }
    }
}

/// One row in the tool list.
private struct ToolRow: View {
    let icon: String
    let title: String
    let detail: String
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(selected ? AnyShapeStyle(Color.voidAurora) : AnyShapeStyle(Color.white.opacity(hovering ? 0.14 : 0.06)))
                        .frame(width: 28, height: 28)
                    Image(systemName: icon)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(selected ? Color.white : Color.voidMuted)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.callout.weight(selected ? .semibold : .medium))
                        .foregroundStyle(Color.voidInk)
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(Color.voidMuted)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 4)

                if selected {
                    Circle()
                        .fill(Color.voidCyan)
                        .frame(width: 6, height: 6)
                        .shadow(color: Color.voidCyan.opacity(0.9), radius: 4)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected ? Color.voidViolet.opacity(0.22) : Color.white.opacity(hovering ? 0.07 : 0.0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(selected ? Color.voidViolet.opacity(0.55) : Color.clear, lineWidth: 1)
        )
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: selected)
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help(detail)
    }
}
