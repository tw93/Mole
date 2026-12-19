import Foundation
import SwiftUI

/*
  Analyze as a native disk usage viewer.

  `vo analyze --json` returns the machine-wide overview; with a path it
  returns the folders and large files inside that folder. This view draws the
  result as a list of the biggest items with share bars. Click a folder to go
  inside it, use Back to return, or pick any folder to measure. It is
  read-only: the scan measures sizes and changes nothing.
*/

// MARK: - Models

struct VoidAnalyzeEntry: Decodable, Identifiable {
    let name: String
    let path: String
    let size: Int64
    let isDir: Bool

    var id: String { path + "|" + name }
}

struct VoidAnalyzeFile: Decodable, Identifiable {
    let name: String
    let path: String
    let size: Int64

    var id: String { path }
}

struct VoidAnalyzeResult: Decodable {
    let path: String
    let overview: Bool?
    let entries: [VoidAnalyzeEntry]
    let largeFiles: [VoidAnalyzeFile]?
    let totalSize: Int64?
    let totalFiles: Int64?
    let durationMs: Int64?

    nonisolated static func decode(_ data: Data) -> VoidAnalyzeResult? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(VoidAnalyzeResult.self, from: data)
    }

    var displayTitle: String {
        if overview == true { return "Machine overview" }
        let trimmed = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        let name = (trimmed as NSString).lastPathComponent
        return name.isEmpty ? trimmed : name
    }
}

// MARK: - View

struct AnalyzeView: View {
    @ObservedObject var model: VoidModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            content
        }
        .padding(20)
        .onAppear {
            if model.analyzeResult == nil && !model.analyzeScanning && !model.running && model.engineURL != nil {
                model.startAnalyze()
            }
        }
    }

    // MARK: Header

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
                Text("Analyze")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.voidInk)
                Text("Measure disk usage and find the big folders and files. This only reads sizes.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                if !model.analyzeBackStack.isEmpty {
                    Button {
                        model.analyzeBack()
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .buttonStyle(SoftButtonStyle())
                    .disabled(model.running || model.analyzeScanning)
                    .help("Go back to the previous folder")
                }

                Button {
                    model.run()
                } label: {
                    Label(primaryTitle, systemImage: primaryIcon)
                }
                .buttonStyle(SoftButtonStyle(prominent: true, tint: .voidViolet))
                .frame(minWidth: 104)
                .disabled(model.engineURL == nil)
                .help(model.analyzeScanning ? "Stop the scan" : "Measure again")

                Button {
                    model.openInTerminal()
                } label: {
                    Label("Terminal", systemImage: "terminal")
                }
                .buttonStyle(SoftButtonStyle())
                .disabled(model.engineURL == nil)
                .help("Open the terminal disk explorer (⇧⌘T)")
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(16)
        .voidGlass(cornerRadius: 22, tint: 0.10)
    }

    private var primaryTitle: String {
        if model.analyzeScanning { return "Stop" }
        return "Rescan"
    }

    private var primaryIcon: String {
        model.analyzeScanning ? "stop.fill" : "arrow.clockwise"
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let result = model.analyzeResult {
            resultsView(result)
        } else if model.analyzeScanning {
            scanningCard
        } else if let error = model.analyzeError, !error.isEmpty, error != "The scan was stopped." {
            errorCard(error)
        } else {
            idleCard
        }
    }

    private func resultsView(_ result: VoidAnalyzeResult) -> some View {
        let total = result.totalSize ?? result.entries.reduce(Int64(0)) { $0 + max(0, $1.size) }
        let entries = result.entries.sorted { $0.size > $1.size }
        let largeFiles = (result.largeFiles ?? []).sorted { $0.size > $1.size }
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if model.analyzeScanning {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Scanning \(model.analyzeTarget ?? "the machine")…")
                            .font(.callout)
                            .foregroundStyle(Color.voidMuted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                }

                summaryCard(result, total: total, entryCount: entries.count)
                entriesCard(entries, total: total, overview: result.overview == true)
                if !largeFiles.isEmpty {
                    largeFilesCard(largeFiles)
                }
            }
            .padding(.bottom, 4)
        }
    }

    // MARK: Summary

    private func summaryCard(_ result: VoidAnalyzeResult, total: Int64, entryCount: Int) -> some View {
        HStack(alignment: .bottom, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(VoidFormat.bytesFromInt(total))
                    .font(.system(size: 44, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidInk)
                Text(result.overview == true ? "used across the machine" : "in \(result.path)")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.voidMuted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 8) {
                Chip(result.displayTitle, icon: result.overview == true ? "internaldrive" : "folder.fill", tint: .voidCyan)
                HStack(spacing: 5) {
                    if let files = result.totalFiles, files > 0 {
                        Chip("\(files) files", icon: "doc.on.doc", tint: .voidMuted)
                    }
                    if let ms = result.durationMs, ms > 0 {
                        Chip(String(format: "%.1fs", Double(ms) / 1000.0), icon: "timer", tint: .voidMuted)
                    }
                }
                Button {
                    model.chooseAnalyzeFolder()
                } label: {
                    Label("Choose Folder", systemImage: "folder")
                }
                .buttonStyle(SoftButtonStyle())
                .disabled(model.running || model.analyzeScanning || model.engineURL == nil)
                .help("Pick any folder to measure its disk usage")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 20, tint: 0.05)
    }

    // MARK: Entries

    private func entriesCard(_ entries: [VoidAnalyzeEntry], total: Int64, overview: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle(overview ? "What takes the space" : "Folders and files")
                Text("\(entries.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
                Spacer(minLength: 8)
                if overview {
                    Button("Overview") {
                        model.analyzeOverview()
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.voidCyan)
                    .disabled(model.running || model.analyzeScanning)
                    .help("Return to the machine-wide overview")
                }
                if !entries.isEmpty {
                    Text("Click a folder to look inside")
                        .font(.caption2)
                        .foregroundStyle(Color.voidFaint)
                }
            }

            if entries.isEmpty {
                Text("No entries were reported for this location.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 20)
            } else {
                VStack(spacing: 3) {
                    ForEach(entries) { entry in
                        entryRow(entry, total: total)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 20, tint: 0.04)
    }

    private func entryRow(_ entry: VoidAnalyzeEntry, total: Int64) -> some View {
        let known = entry.size > 0
        let fraction = total > 0 && known ? min(1, Double(entry.size) / Double(total)) : 0
        let tint: Color = entry.isDir ? .voidViolet : .voidCyan
        return Button {
            if entry.isDir {
                model.analyzeOpen(entry.path)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: entry.isDir ? "folder.fill" : "doc.fill")
                    .font(.callout)
                    .foregroundStyle(tint)
                    .frame(width: 20)

                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.voidInk)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if entry.isDir, entry.path != entry.name {
                        Text(entry.path)
                            .font(.caption2)
                            .foregroundStyle(Color.voidFaint)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                MetricBar(fraction: fraction, tint: tint, height: 6)
                    .frame(width: 120)

                Text(known ? VoidFormat.bytesFromInt(entry.size) : "—")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidInk)
                    .frame(width: 78, alignment: .trailing)

                Text(known ? String(format: "%.0f%%", fraction * 100) : "")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
                    .frame(width: 42, alignment: .trailing)

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(entry.isDir ? Color.voidFaint : Color.clear)
                    .frame(width: 8)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                Color.white.opacity(entry.isDir ? 0.055 : 0.025),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!entry.isDir || model.running || model.analyzeScanning)
        .help(entry.isDir ? "Open \(entry.path)" : entry.path)
    }

    // MARK: Large files

    private func largeFilesCard(_ files: [VoidAnalyzeFile]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("Large files")
                Text("\(files.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
                Spacer(minLength: 8)
            }

            VStack(spacing: 2) {
                ForEach(Array(files.prefix(20).enumerated()), id: \.element.id) { index, file in
                    HStack(spacing: 10) {
                        Image(systemName: "doc.zipper")
                            .font(.callout)
                            .foregroundStyle(Color.voidGold)
                            .frame(width: 20)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(file.name)
                                .font(.callout.weight(.medium))
                                .foregroundStyle(Color.voidInk)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(file.path)
                                .font(.caption2)
                                .foregroundStyle(Color.voidFaint)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 8)
                        Text(VoidFormat.bytesFromInt(file.size))
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                            .foregroundStyle(Color.voidInk)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(index % 2 == 0 ? 0.035 : 0.0))
                    .help(file.path)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 20, tint: 0.04)
    }

    // MARK: States

    private var scanningCard: some View {
        VStack(spacing: 14) {
            VoidOrb(size: 100, glow: true)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text(model.analyzeTarget == nil ? "Measuring the machine…" : "Measuring \(model.analyzeTarget ?? "")…")
                    .font(.headline)
                    .foregroundStyle(Color.voidInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text("The engine is adding up folder sizes. The machine-wide overview can take a minute; a single folder is usually faster. Nothing is changed.")
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
                .fixedSize(horizontal: false, vertical: true)
            Button {
                model.stop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .buttonStyle(SoftButtonStyle())
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }

    private func errorCard(_ error: String) -> some View {
        VStack(spacing: 14) {
            VoidOrb(size: 88, glow: false)
            Text("The scan did not finish")
                .font(.headline)
                .foregroundStyle(Color.voidInk)
            Text(error)
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 480)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    model.startAnalyze()
                } label: {
                    Label("Try again", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SoftButtonStyle(prominent: true))
                Button {
                    model.chooseAnalyzeFolder()
                } label: {
                    Label("Choose Folder", systemImage: "folder")
                }
                .buttonStyle(SoftButtonStyle())
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }

    private var idleCard: some View {
        VStack(spacing: 14) {
            VoidOrb(size: 96, glow: false)
            Text("Ready to measure disk usage")
                .font(.headline)
                .foregroundStyle(Color.voidInk)
            Text("Press Rescan for the machine-wide overview, or choose a folder to look inside. Analyze only reads sizes.")
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 10) {
                Button {
                    model.startAnalyze()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .buttonStyle(SoftButtonStyle(prominent: true))
                .disabled(model.engineURL == nil)
                Button {
                    model.chooseAnalyzeFolder()
                } label: {
                    Label("Choose Folder", systemImage: "folder")
                }
                .buttonStyle(SoftButtonStyle())
                .disabled(model.engineURL == nil)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }
}
