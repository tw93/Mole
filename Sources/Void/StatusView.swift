import Foundation
import SwiftUI

/*
  Status as a native resource viewer.

  The engine streams one JSON snapshot at a time from
  `vo status --watch --interval 2s`. This view decodes each snapshot and draws
  real values from it: one calm summary strip with CPU, memory, disk and
  network, then four small detail cards (CPU cores, memory, storage, network),
  an optional battery and thermal card, and the top processes in a clean table.
  It is read-only; nothing here changes the system.
*/

// MARK: - Snapshot models

struct VoidStatusSnapshot: Decodable {
    let host: String?
    let platform: String?
    let uptime: String?
    let procs: UInt64?
    let healthScore: Int?
    let healthScoreMsg: String?
    let hardware: VoidStatusHardware?
    let cpu: VoidStatusCPU?
    let gpu: [VoidStatusGPU]?
    let memory: VoidStatusMemory?
    let disks: [VoidStatusDisk]?
    let diskIo: VoidStatusDiskIO?
    let network: [VoidStatusNetwork]?
    let networkHistory: VoidStatusNetworkHistory?
    let batteries: [VoidStatusBattery]?
    let thermal: VoidStatusThermal?
    let topProcesses: [VoidStatusProcess]?

    /// Decode one line of `status --watch` output (snake_case keys).
    nonisolated static func decode(_ data: Data) -> VoidStatusSnapshot? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(VoidStatusSnapshot.self, from: data)
    }
}

struct VoidStatusHardware: Decodable {
    let model: String?
    let cpuModel: String?
    let totalRam: String?
    let diskSize: String?
    let osVersion: String?
    let refreshRate: String?
}

struct VoidStatusCPU: Decodable {
    let usage: Double?
    let perCore: [Double]?
    let load1: Double?
    let load5: Double?
    let load15: Double?
    let coreCount: Int?
    let logicalCpu: Int?
    let pCoreCount: Int?
    let eCoreCount: Int?
}

struct VoidStatusGPU: Decodable {
    let name: String?
    let usage: Double?
    let memoryUsed: Double?
    let memoryTotal: Double?
    let coreCount: Int?
    let note: String?
}

struct VoidStatusMemory: Decodable {
    let used: UInt64?
    let total: UInt64?
    let available: UInt64?
    let usedPercent: Double?
    let swapUsed: UInt64?
    let swapTotal: UInt64?
    let cached: UInt64?
    let pressure: String?
}

struct VoidStatusDisk: Decodable {
    let mount: String?
    let device: String?
    let used: UInt64?
    let total: UInt64?
    let usedPercent: Double?
    let fstype: String?
    let external: Bool?
    let smartStatus: String?
    let purgeable: UInt64?
}

struct VoidStatusDiskIO: Decodable {
    let readRate: Double?
    let writeRate: Double?
}

struct VoidStatusNetwork: Decodable {
    let name: String?
    let rxRateMbs: Double?
    let txRateMbs: Double?
    let ip: String?
}

struct VoidStatusNetworkHistory: Decodable {
    let rxHistory: [Double]?
    let txHistory: [Double]?
}

struct VoidStatusBattery: Decodable {
    let percent: Double?
    let status: String?
    let timeLeft: String?
    let health: String?
    let cycleCount: Int?
    let capacity: Int?
}

struct VoidStatusThermal: Decodable {
    let cpuTemp: Double?
    let gpuTemp: Double?
    let batteryTemp: Double?
    let fanSpeed: Int?
    let fanCount: Int?
    let systemPower: Double?
    let adapterPower: Double?
    let batteryPower: Double?
}

struct VoidStatusProcess: Decodable, Identifiable {
    let pid: Int
    let name: String?
    let command: String?
    let cpu: Double?
    let memory: Double?
    let memoryBytes: UInt64?

    var id: Int { pid }
}

// MARK: - View

struct StatusView: View {
    @ObservedObject var model: VoidModel
    @State private var sort: ProcessSort = .cpu
    @State private var query = ""

    enum ProcessSort: String, CaseIterable, Identifiable {
        case cpu = "CPU"
        case memory = "Memory"
        case name = "Process"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            content
        }
        .padding(20)
        .onAppear {
            if !model.running && !model.statusLive && model.engineURL != nil {
                model.startStatusMonitor()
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
                Text("Status")
                    .font(.title2.weight(.bold))
                    .foregroundStyle(Color.voidInk)
                Text("A live view of CPU, memory, disk, network and the busiest processes.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            HStack(spacing: 10) {
                if model.statusLive {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.voidGood)
                            .frame(width: 6, height: 6)
                        Text("Live")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.voidGood)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))
                }

                Button {
                    model.run()
                } label: {
                    Label(model.statusLive ? "Stop" : "Run", systemImage: model.statusLive ? "stop.fill" : "play.fill")
                }
                .buttonStyle(SoftButtonStyle(prominent: true, tint: .voidViolet))
                .frame(minWidth: 112)
                .disabled(model.engineURL == nil)
                .help(model.statusLive ? "Stop the live monitor" : "Start the live monitor (⌘R)")

                Button {
                    model.openInTerminal()
                } label: {
                    Label("Terminal", systemImage: "terminal")
                }
                .buttonStyle(SoftButtonStyle())
                .disabled(model.engineURL == nil)
                .help("Open this tool in Terminal (⇧⌘T)")
            }
            .fixedSize(horizontal: true, vertical: false)
            .layoutPriority(1)
        }
        .padding(16)
        .voidGlass(cornerRadius: 22, tint: 0.10)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let snapshot = model.statusSnapshot {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    metaBar(snapshot)
                    overviewCard(snapshot)
                    detailGrid(snapshot)
                    processesCard(snapshot)
                }
                .padding(.bottom, 4)
            }
        } else if model.statusLive {
            loadingCard
        } else {
            idleCard
        }
    }

    // MARK: Meta line

    private func metaBar(_ snapshot: VoidStatusSnapshot) -> some View {
        HStack(spacing: 8) {
            Text(machineLine(snapshot))
                .font(.caption)
                .foregroundStyle(Color.voidMuted)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(machineLine(snapshot))

            if let error = model.statusError, !error.isEmpty {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(Color.voidWarn)
                    .help(error)
            }

            Spacer(minLength: 8)

            if let score = snapshot.healthScore, score > 0 {
                HStack(spacing: 5) {
                    Circle()
                        .fill(healthTint(score))
                        .frame(width: 6, height: 6)
                    Text("Health \(score)")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(healthTint(score))
                }
                .help(snapshot.healthScoreMsg ?? "System health score")
            }
        }
        .padding(.horizontal, 4)
    }

    private func machineLine(_ snapshot: VoidStatusSnapshot) -> String {
        var parts: [String] = []
        if let model = snapshot.hardware?.model, !model.isEmpty {
            parts.append(model)
        } else if let host = snapshot.host, !host.isEmpty {
            parts.append(host)
        }
        if let os = snapshot.hardware?.osVersion, !os.isEmpty {
            parts.append(os)
        }
        if let uptime = snapshot.uptime, !uptime.isEmpty {
            parts.append("Up \(uptime)")
        }
        if let procs = snapshot.procs, procs > 0 {
            parts.append("\(procs) processes")
        }
        return parts.joined(separator: " · ")
    }

    private func healthTint(_ score: Int) -> Color {
        if score >= 80 { return .voidGood }
        if score >= 60 { return .voidWarn }
        return .voidDanger
    }

    // MARK: Overview strip

    private func overviewCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let cpu = min(100, max(0, snapshot.cpu?.usage ?? 0))
        let coreCount = snapshot.cpu?.logicalCpu ?? snapshot.cpu?.coreCount ?? 0

        let mem = snapshot.memory
        let memTotal = mem?.total ?? 0
        let memUsed = mem?.used ?? 0
        let memPercent = min(100, max(0, mem?.usedPercent ?? (memTotal > 0 ? Double(memUsed) / Double(memTotal) * 100 : 0)))

        let disks = snapshot.disks ?? []
        let disk = disks.first(where: { ($0.mount ?? "") == "/" }) ?? disks.first
        let diskTotal = disk?.total ?? 0
        let diskUsed = disk?.used ?? 0
        let diskPercent = min(100, max(0, disk?.usedPercent ?? (diskTotal > 0 ? Double(diskUsed) / Double(diskTotal) * 100 : 0)))

        let interfaces = snapshot.network ?? []
        let rx = interfaces.reduce(0.0) { $0 + ($1.rxRateMbs ?? 0) }
        let tx = interfaces.reduce(0.0) { $0 + ($1.txRateMbs ?? 0) }

        return HStack(alignment: .top, spacing: 0) {
            statColumn(
                title: "CPU",
                value: String(format: "%.0f", cpu),
                unit: "%",
                fraction: cpu / 100,
                tint: heat(cpu),
                caption: coreCount > 0 ? "\(coreCount) logical cores" : "Overall load"
            )
            statDivider
            statColumn(
                title: "Memory",
                value: String(format: "%.0f", memPercent),
                unit: "%",
                fraction: memPercent / 100,
                tint: memPercent >= 90 ? .voidDanger : .voidCyan,
                caption: memTotal > 0 ? "\(VoidFormat.bytes(memUsed)) of \(VoidFormat.bytes(memTotal))" : "Used memory"
            )
            statDivider
            statColumn(
                title: "Storage",
                value: diskTotal > 0 ? String(format: "%.0f", diskPercent) : "—",
                unit: diskTotal > 0 ? "%" : "",
                fraction: diskPercent / 100,
                tint: diskPercent >= 92 ? .voidDanger : (diskPercent >= 80 ? .voidWarn : .voidViolet),
                caption: diskTotal > 0
                    ? "\(VoidFormat.bytes(max(0, diskTotal - diskUsed))) free of \(VoidFormat.bytes(diskTotal))"
                    : "No mounted volume"
            )
            statDivider
            statColumn(
                title: "Network",
                value: String(format: "↓ %.1f", rx),
                unit: "MB/s",
                fraction: nil,
                tint: .voidCyan,
                caption: String(format: "↑ %.1f MB/s up", tx)
            )
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 20, tint: 0.05)
    }

    private var statDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.08))
            .frame(width: 1, height: 62)
    }

    private func statColumn(title: String, value: String, unit: String, fraction: Double?, tint: Color, caption: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            PanelTitle(title)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(value)
                    .font(.system(size: 28, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidInk)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                if !unit.isEmpty {
                    Text(unit)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.voidMuted)
                        .lineLimit(1)
                }
            }
            if let fraction {
                MetricBar(fraction: fraction, tint: tint, height: 5)
            }
            Text(caption)
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(Color.voidFaint)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(caption)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func heat(_ percent: Double) -> Color {
        if percent >= 80 { return .voidDanger }
        if percent >= 55 { return .voidWarm }
        return .voidViolet
    }

    // MARK: Detail cards

    private func detailGrid(_ snapshot: VoidStatusSnapshot) -> some View {
        LazyVGrid(
            columns: [
                GridItem(.flexible(), spacing: 14, alignment: .top),
                GridItem(.flexible(), spacing: 14, alignment: .top)
            ],
            alignment: .leading,
            spacing: 14
        ) {
            coreCard(snapshot)
            memoryCard(snapshot)
            diskCard(snapshot)
            networkCard(snapshot)
            if let battery = snapshot.batteries?.first {
                powerCard(snapshot, battery: battery)
            }
        }
    }

    private func card<Content: View>(_ title: String, trailing: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle(title)
                Spacer(minLength: 8)
                if let trailing, !trailing.isEmpty {
                    Text(trailing)
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.voidMuted)
                        .lineLimit(1)
                }
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 18, tint: 0.04)
    }

    private func coreCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let cpu = snapshot.cpu
        let cores = cpu?.perCore ?? []
        let count = cpu?.logicalCpu ?? cpu?.coreCount ?? cores.count
        return card("CPU cores", trailing: count > 0 ? "\(count) logical" : nil) {
            if cores.isEmpty {
                MetricBar(fraction: min(1, max(0, (cpu?.usage ?? 0) / 100)), tint: .voidViolet, height: 6)
                Text("Per-core load is not available in this snapshot.")
                    .font(.caption)
                    .foregroundStyle(Color.voidMuted)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 10), spacing: 3)], spacing: 3) {
                    ForEach(Array(cores.enumerated()), id: \.offset) { _, value in
                        Capsule()
                            .fill(heat(value))
                            .frame(height: 18)
                    }
                }
                .padding(.vertical, 2)
            }
            if let load = cpu?.load1 {
                InfoRow("Load average", String(format: "%.2f  ·  %.2f  ·  %.2f", load, cpu?.load5 ?? 0, cpu?.load15 ?? 0))
            }
            if let gpu = snapshot.gpu?.first, let name = gpu.name, !name.isEmpty {
                InfoRow("GPU", name)
            }
        }
    }

    private func memoryCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let mem = snapshot.memory
        let used = mem?.used ?? 0
        let total = mem?.total ?? 0
        let pressure = mem?.pressure ?? ""
        return card("Memory", trailing: mem?.pressure.flatMap { $0.isEmpty ? nil : $0 }) {
            VStack(spacing: 8) {
                InfoRow("Used", total > 0 ? "\(VoidFormat.bytes(used)) of \(VoidFormat.bytes(total))" : "—")
                if let cached = mem?.cached, cached > 0 {
                    InfoRow("Cached files", VoidFormat.bytes(cached))
                }
                if let available = mem?.available, available > 0 {
                    InfoRow("Available", VoidFormat.bytes(available))
                }
                if let swapUsed = mem?.swapUsed, let swapTotal = mem?.swapTotal, swapTotal > 0 {
                    InfoRow("Swap", "\(VoidFormat.bytes(swapUsed)) of \(VoidFormat.bytes(swapTotal))")
                }
                if !pressure.isEmpty {
                    HStack {
                        Text("Pressure")
                            .font(.caption)
                            .foregroundStyle(Color.voidMuted)
                        Spacer(minLength: 8)
                        Text(pressure)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(pressureTint(pressure))
                    }
                }
            }
        }
    }

    private func pressureTint(_ pressure: String) -> Color {
        switch pressure.lowercased() {
        case "normal": return .voidGood
        case "warn", "warning": return .voidWarn
        case "critical": return .voidDanger
        default: return .voidMuted
        }
    }

    private func diskCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let disks = snapshot.disks ?? []
        let io = snapshot.diskIo
        let trailing: String? = io == nil
            ? nil
            : String(format: "R %.0f · W %.0f MB/s", io?.readRate ?? 0, io?.writeRate ?? 0)
        return card("Storage", trailing: trailing) {
            if disks.isEmpty {
                Text("The engine reported no mounted volumes.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
            } else {
                VStack(spacing: 9) {
                    ForEach(Array(disks.prefix(3).enumerated()), id: \.offset) { _, disk in
                        diskRow(disk)
                    }
                }
            }
        }
    }

    private func diskRow(_ disk: VoidStatusDisk) -> some View {
        let total = disk.total ?? 0
        let used = disk.used ?? 0
        let percent = min(100, max(0, disk.usedPercent ?? (total > 0 ? Double(used) / Double(total) * 100 : 0)))
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(disk.mount ?? disk.device ?? "Volume")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.voidInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if disk.external == true {
                    Text("External")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.voidCyan)
                }
                Spacer(minLength: 8)
                Text("\(VoidFormat.bytes(used)) / \(VoidFormat.bytes(total))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
                    .lineLimit(1)
            }
            MetricBar(fraction: percent / 100, tint: percent >= 92 ? .voidDanger : (percent >= 80 ? .voidWarn : .voidViolet), height: 5)
        }
    }

    private func networkCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let interfaces = snapshot.network ?? []
        let rx = snapshot.networkHistory?.rxHistory ?? []
        let tx = snapshot.networkHistory?.txHistory ?? []
        return card("Network") {
            if interfaces.isEmpty {
                Text("No active network interfaces.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
            } else {
                VStack(spacing: 9) {
                    ForEach(Array(interfaces.prefix(3).enumerated()), id: \.offset) { _, item in
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.name ?? "Interface")
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(Color.voidInk)
                                    .lineLimit(1)
                                if let ip = item.ip, !ip.isEmpty {
                                    Text(ip)
                                        .font(.caption2)
                                        .monospacedDigit()
                                        .foregroundStyle(Color.voidFaint)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(String(format: "↓ %.1f MB/s", item.rxRateMbs ?? 0))
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.voidCyan)
                                Text(String(format: "↑ %.1f MB/s", item.txRateMbs ?? 0))
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(Color.voidWarm)
                            }
                        }
                    }
                }
            }
            if rx.count > 1 || tx.count > 1 {
                ZStack {
                    Sparkline(values: rx, tint: .voidCyan)
                    Sparkline(values: tx, tint: .voidWarm)
                }
                .frame(height: 34)
                .padding(.top, 2)
            }
        }
    }

    private func powerCard(_ snapshot: VoidStatusSnapshot, battery: VoidStatusBattery) -> some View {
        let thermal = snapshot.thermal
        let percent = min(100, max(0, battery.percent ?? 0))
        let trailingParts = [battery.status, battery.timeLeft]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
        return card("Battery & thermals", trailing: trailingParts.joined(separator: " · ")) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(String(format: "%.0f", percent))
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(Color.voidInk)
                    Text("%")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Color.voidMuted)
                    Spacer(minLength: 8)
                    if let health = battery.health, !health.isEmpty {
                        Text(health)
                            .font(.caption)
                            .foregroundStyle(Color.voidMuted)
                    }
                }
                MetricBar(fraction: percent / 100, tint: percent <= 20 ? .voidWarn : .voidGood, height: 5)
                if let cycles = battery.cycleCount, cycles > 0 {
                    InfoRow("Cycle count", "\(cycles)")
                }
                if let temp = thermal?.cpuTemp, temp > 0 {
                    InfoRow("CPU temp", String(format: "%.0f °C", temp))
                }
                if let temp = thermal?.gpuTemp, temp > 0 {
                    InfoRow("GPU temp", String(format: "%.0f °C", temp))
                }
                if let speed = thermal?.fanSpeed, speed > 0 {
                    InfoRow("Fan", "\(speed) rpm")
                }
                if let watts = thermal?.systemPower, watts > 0 {
                    InfoRow("System power", String(format: "%.1f W", watts))
                }
            }
        }
    }

    // MARK: Processes

    private func processesCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let all = snapshot.topProcesses ?? []
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered: [VoidStatusProcess]
        if needle.isEmpty {
            filtered = all
        } else {
            filtered = all.filter {
                ($0.name ?? "").localizedCaseInsensitiveContains(needle)
                    || ($0.command ?? "").localizedCaseInsensitiveContains(needle)
                    || String($0.pid).contains(needle)
            }
        }
        let rows = sortedProcesses(filtered, snapshot: snapshot)
        let totalMemory = snapshot.memory?.total ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("Processes")
                Text("\(rows.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidFaint)
                Spacer(minLength: 8)
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption2)
                        .foregroundStyle(Color.voidFaint)
                    TextField("Filter", text: $query)
                        .textFieldStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(Color.voidInk)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .frame(width: 170)
                .background(Color.white.opacity(0.06), in: Capsule())
                .overlay(Capsule().strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
            }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    sortButton("Process", .name, align: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    sortButton("CPU", .cpu, align: .trailing)
                        .frame(width: 72, alignment: .trailing)
                    sortButton("Memory", .memory, align: .trailing)
                        .frame(width: 84, alignment: .trailing)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider().overlay(Color.white.opacity(0.08))

                if rows.isEmpty {
                    Text(all.isEmpty ? "The engine has not reported processes yet." : "No processes match \u{201C}\(query)\u{201D}.")
                        .font(.callout)
                        .foregroundStyle(Color.voidMuted)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 22)
                } else {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { _, proc in
                        processRow(proc, totalMemory: totalMemory)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 18, tint: 0.04)
    }

    private func sortButton(_ title: String, _ option: ProcessSort, align: Alignment) -> some View {
        Button {
            sort = option
        } label: {
            HStack(spacing: 3) {
                Text(title)
                    .font(.caption2.weight(.semibold))
                Image(systemName: sort == option ? "arrow.down" : "arrow.up.arrow.down")
                    .font(.system(size: 8, weight: .bold))
                    .opacity(sort == option ? 0.9 : 0.25)
            }
            .foregroundStyle(sort == option ? Color.voidCyan : Color.voidMuted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Sort by \(title)")
    }

    private func processRow(_ proc: VoidStatusProcess, totalMemory: UInt64) -> some View {
        let cpu = max(0, proc.cpu ?? 0)
        let bytes = processMemoryBytes(proc, totalMemory: totalMemory)
        let cpuTint: Color = cpu >= 50 ? .voidWarm : (cpu >= 10 ? .voidGold : .voidMuted)
        return HStack(spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(proc.name ?? "—")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.voidInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("\(proc.pid)")
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidFaint)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .help(proc.command ?? proc.name ?? "")

            Text(String(format: "%.1f%%", cpu))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(cpuTint)
                .frame(width: 72, alignment: .trailing)

            Text(bytes > 0 ? VoidFormat.bytes(bytes) : "—")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Color.voidMuted)
                .lineLimit(1)
                .frame(width: 84, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func processMemoryBytes(_ proc: VoidStatusProcess, totalMemory: UInt64) -> UInt64 {
        if let bytes = proc.memoryBytes, bytes > 0 { return bytes }
        let percent = max(0, proc.memory ?? 0)
        return UInt64(Double(totalMemory) * percent / 100.0)
    }

    private func sortedProcesses(_ items: [VoidStatusProcess], snapshot: VoidStatusSnapshot) -> [VoidStatusProcess] {
        let totalMemory = snapshot.memory?.total ?? 0
        switch sort {
        case .cpu:
            return items.sorted { ($0.cpu ?? 0) > ($1.cpu ?? 0) }
        case .memory:
            return items.sorted { processMemoryBytes($0, totalMemory: totalMemory) > processMemoryBytes($1, totalMemory: totalMemory) }
        case .name:
            return items.sorted { ($0.name ?? "").localizedCaseInsensitiveCompare($1.name ?? "") == .orderedAscending }
        }
    }

    // MARK: States

    private var loadingCard: some View {
        VStack(spacing: 14) {
            VoidOrb(size: 88, glow: true)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading system stats…")
                    .font(.headline)
                    .foregroundStyle(Color.voidInk)
            }
            Text("The first sample takes a moment. Gauges appear as soon as it arrives.")
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }

    private var idleCard: some View {
        VStack(spacing: 14) {
            VoidOrb(size: 92, glow: false)
            Text("System monitor is stopped")
                .font(.headline)
                .foregroundStyle(Color.voidInk)
            if let error = model.statusError, !error.isEmpty {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(Color.voidWarn)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Press Run to start the live monitor. It reads CPU, memory, disk, network, power and processes about every two seconds. Nothing is changed.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                model.startStatusMonitor()
            } label: {
                Label("Run", systemImage: "play.fill")
            }
            .buttonStyle(SoftButtonStyle(prominent: true))
            .disabled(model.engineURL == nil)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }
}

// MARK: - Sparkline

struct Sparkline: View {
    let values: [Double]
    let tint: Color

    var body: some View {
        Canvas { context, size in
            guard values.count > 1, size.width > 1, size.height > 1 else { return }
            let window = Array(values.suffix(90))
            let peak = max(window.max() ?? 1, 0.001)
            var path = Path()
            let step = size.width / CGFloat(max(window.count - 1, 1))
            for (index, value) in window.enumerated() {
                let x = CGFloat(index) * step
                let normalized = CGFloat(max(0, min(1, value / peak)))
                let y = size.height - normalized * (size.height - 2) - 1
                if index == 0 {
                    path.move(to: CGPoint(x: x, y: y))
                } else {
                    path.addLine(to: CGPoint(x: x, y: y))
                }
            }
            context.stroke(path, with: .color(tint), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
        }
        .accessibilityHidden(true)
    }
}
