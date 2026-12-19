import Foundation
import SwiftUI

/*
  Status as a native resource viewer.

  The engine streams one JSON snapshot per line from
  `vo status --watch --interval 2s`. This view decodes each snapshot and draws
  real values from it: CPU load per core, memory use, disk use and I/O, network
  rates with a small history graph, battery and thermals, and the top processes
  in a sortable list. It is read-only; nothing here changes the system.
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
        case name = "Name"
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
                Text("A live view of CPU, memory, disk, network, power and the busiest processes.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 12)

            HStack(spacing: 10) {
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
                    topRow(snapshot)
                    HStack(alignment: .top, spacing: 14) {
                        cpuCard(snapshot)
                        memoryCard(snapshot)
                    }
                    HStack(alignment: .top, spacing: 14) {
                        diskCard(snapshot)
                        networkCard(snapshot)
                    }
                    if let battery = snapshot.batteries?.first {
                        powerCard(snapshot, battery: battery)
                    }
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

    private func topRow(_ snapshot: VoidStatusSnapshot) -> some View {
        HStack(spacing: 8) {
            if let name = snapshot.hardware?.model ?? snapshot.host, !name.isEmpty {
                Chip(name, icon: "laptopcomputer", tint: .voidInk)
            }
            if let os = snapshot.hardware?.osVersion, !os.isEmpty {
                Chip(os, icon: "apple.logo", tint: .voidMuted)
            }
            if let uptime = snapshot.uptime, !uptime.isEmpty {
                Chip("up \(uptime)", icon: "clock", tint: .voidMuted)
            }
            if let procs = snapshot.procs, procs > 0 {
                Chip("\(procs) processes", icon: "square.stack.3d.up", tint: .voidMuted)
            }
            Spacer(minLength: 8)
            if let score = snapshot.healthScore, score > 0 {
                Chip("health \(score)", icon: "heart.fill", tint: score >= 80 ? .voidGood : (score >= 60 ? .voidWarn : .voidDanger))
            }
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
            }
        }
    }

    // MARK: CPU

    private func cpuCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let cpu = snapshot.cpu
        let cores = cpu?.perCore ?? []
        let usage = min(100, max(0, cpu?.usage ?? 0))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("CPU")
                Spacer(minLength: 8)
                if let count = cpu?.logicalCpu ?? cpu?.coreCount, count > 0 {
                    Text("\(count) cores")
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.voidMuted)
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(String(format: "%.0f", usage))
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidInk)
                Text("%")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Color.voidMuted)
                Spacer(minLength: 8)
                if let load = cpu?.load1 {
                    Text(String(format: "load %.2f  %.2f  %.2f", load, cpu?.load5 ?? 0, cpu?.load15 ?? 0))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.voidMuted)
                        .lineLimit(1)
                }
            }

            if cores.isEmpty {
                MetricBar(fraction: usage / 100, tint: heat(usage))
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 9), spacing: 3)], spacing: 3) {
                    ForEach(Array(cores.enumerated()), id: \.offset) { _, value in
                        Capsule()
                            .fill(heat(value))
                            .frame(height: 18)
                    }
                }
                Text("Load per logical core, newest sample.")
                    .font(.caption2)
                    .foregroundStyle(Color.voidFaint)
            }

            if let gpu = snapshot.gpu?.first, let name = gpu.name, !name.isEmpty {
                InfoRow("GPU", name + (gpu.note.map { $0.isEmpty ? "" : " · " + $0 } ?? ""))
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 18, tint: 0.04)
    }

    private func heat(_ percent: Double) -> Color {
        if percent >= 75 { return .voidDanger }
        if percent >= 40 { return .voidWarm }
        if percent >= 15 { return .voidViolet }
        return .voidCyan.opacity(0.75)
    }

    // MARK: Memory

    private func memoryCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let mem = snapshot.memory
        let used = mem?.used ?? 0
        let total = mem?.total ?? 0
        let percent = mem?.usedPercent ?? (total > 0 ? Double(used) / Double(total) * 100 : 0)
        let clamped = min(100, max(0, percent))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("Memory")
                Spacer(minLength: 8)
                if let pressure = mem?.pressure, !pressure.isEmpty {
                    Chip(pressure, icon: "gauge", tint: pressureTint(pressure))
                }
            }

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(String(format: "%.0f", clamped))
                    .font(.system(size: 36, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidInk)
                Text("% used")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.voidMuted)
                Spacer(minLength: 8)
                if let available = mem?.available, available > 0 {
                    Text("\(VoidFormat.bytes(available)) free")
                        .font(.caption.weight(.medium))
                        .monospacedDigit()
                        .foregroundStyle(Color.voidMuted)
                }
            }

            MetricBar(fraction: clamped / 100, tint: clamped >= 90 ? .voidDanger : (clamped >= 75 ? .voidWarn : .voidCyan))

            InfoRow("Used", "\(VoidFormat.bytes(used)) of \(VoidFormat.bytes(total))")
            if let cached = mem?.cached, cached > 0 {
                InfoRow("Cached files", VoidFormat.bytes(cached))
            }
            if let swapUsed = mem?.swapUsed, let swapTotal = mem?.swapTotal, swapTotal > 0 {
                InfoRow("Swap", "\(VoidFormat.bytes(swapUsed)) of \(VoidFormat.bytes(swapTotal))")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 18, tint: 0.04)
    }

    private func pressureTint(_ pressure: String) -> Color {
        switch pressure.lowercased() {
        case "normal": return .voidGood
        case "warn", "warning": return .voidWarn
        case "critical": return .voidDanger
        default: return .voidMuted
        }
    }

    // MARK: Disk

    private func diskCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let disks = snapshot.disks ?? []
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("Disk")
                Spacer(minLength: 8)
                if let io = snapshot.diskIo {
                    Text(String(format: "R %.0f · W %.0f MB/s", io.readRate ?? 0, io.writeRate ?? 0))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(Color.voidMuted)
                        .lineLimit(1)
                }
            }

            if disks.isEmpty {
                Text("The engine reported no mounted volumes.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
            } else {
                ForEach(Array(disks.prefix(4).enumerated()), id: \.offset) { _, disk in
                    diskRow(disk)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 18, tint: 0.04)
    }

    private func diskRow(_ disk: VoidStatusDisk) -> some View {
        let total = disk.total ?? 0
        let used = disk.used ?? 0
        let percent = disk.usedPercent ?? (total > 0 ? Double(used) / Double(total) * 100 : 0)
        let clamped = min(100, max(0, percent))
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(disk.mount ?? disk.device ?? "Volume")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(Color.voidInk)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if disk.external == true {
                    Text("external")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.voidCyan)
                }
                Spacer(minLength: 8)
                Text("\(VoidFormat.bytes(used)) of \(VoidFormat.bytes(total))")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
                    .lineLimit(1)
            }
            MetricBar(fraction: clamped / 100, tint: clamped >= 92 ? .voidDanger : (clamped >= 80 ? .voidWarn : .voidViolet), height: 6)
        }
        .padding(.vertical, 2)
    }

    // MARK: Network

    private func networkCard(_ snapshot: VoidStatusSnapshot) -> some View {
        let interfaces = snapshot.network ?? []
        let rx = snapshot.networkHistory?.rxHistory ?? []
        let tx = snapshot.networkHistory?.txHistory ?? []
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("Network")
                Spacer(minLength: 8)
                if !rx.isEmpty || !tx.isEmpty {
                    HStack(spacing: 8) {
                        Text("↓").foregroundStyle(Color.voidCyan)
                        Text("↑").foregroundStyle(Color.voidWarm)
                    }
                    .font(.caption.weight(.bold))
                }
            }

            if interfaces.isEmpty {
                Text("No active network interfaces.")
                    .font(.callout)
                    .foregroundStyle(Color.voidMuted)
            } else {
                ForEach(Array(interfaces.prefix(4).enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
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
                        VStack(alignment: .trailing, spacing: 2) {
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
                    .padding(.vertical, 2)
                }
            }

            if rx.count > 1 || tx.count > 1 {
                ZStack {
                    Sparkline(values: rx, tint: .voidCyan)
                    Sparkline(values: tx, tint: .voidWarm)
                }
                .frame(height: 38)
                .padding(.top, 2)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 18, tint: 0.04)
    }

    // MARK: Power and thermals

    private func powerCard(_ snapshot: VoidStatusSnapshot, battery: VoidStatusBattery) -> some View {
        let thermal = snapshot.thermal
        let percent = min(100, max(0, battery.percent ?? 0))
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                PanelTitle("Power & thermals")
                Spacer(minLength: 8)
                if let status = battery.status, !status.isEmpty {
                    Chip(status, icon: "bolt.fill", tint: percent <= 20 ? .voidWarn : .voidGood)
                }
            }

            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(String(format: "%.0f", percent))
                            .font(.system(size: 30, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.voidInk)
                        Text("% battery")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Color.voidMuted)
                        if let left = battery.timeLeft, !left.isEmpty {
                            Text("· \(left)")
                                .font(.caption)
                                .foregroundStyle(Color.voidMuted)
                        }
                    }
                    MetricBar(fraction: percent / 100, tint: percent <= 20 ? .voidWarn : .voidGood, height: 6)
                    if let cycles = battery.cycleCount, cycles > 0 {
                        InfoRow("Cycle count", "\(cycles)")
                    }
                    if let health = battery.health, !health.isEmpty {
                        InfoRow("Health", health)
                    }
                }

                Spacer(minLength: 8)

                VStack(alignment: .leading, spacing: 8) {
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
                .frame(maxWidth: 230)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .voidGlass(cornerRadius: 18, tint: 0.04)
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
                PanelTitle("Top processes")
                Text("\(rows.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
                Spacer(minLength: 8)
                TextField("Filter processes", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 180)
            }

            VStack(spacing: 2) {
                HStack(spacing: 8) {
                    sortButton("Process", .name, align: .leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text("PID")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.voidMuted)
                        .frame(width: 62, alignment: .trailing)
                    sortButton("CPU", .cpu, align: .trailing)
                        .frame(width: 70, alignment: .trailing)
                    sortButton("Memory", .memory, align: .trailing)
                        .frame(width: 92, alignment: .trailing)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)

                Divider().overlay(Color.white.opacity(0.08))

                if rows.isEmpty {
                    Text(all.isEmpty ? "The engine has not reported processes yet." : "No processes match \u{201C}\(query)\u{201D}.")
                        .font(.callout)
                        .foregroundStyle(Color.voidMuted)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 18)
                } else {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, proc in
                        processRow(proc, totalMemory: totalMemory, striped: index % 2 == 0)
                    }
                }
            }
            .background(Color.white.opacity(0.03), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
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
                    .opacity(sort == option ? 1 : 0.35)
            }
            .foregroundStyle(sort == option ? Color.voidCyan : Color.voidMuted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Sort by \(title)")
    }

    private func processRow(_ proc: VoidStatusProcess, totalMemory: UInt64, striped: Bool) -> some View {
        let cpu = max(0, proc.cpu ?? 0)
        let bytes = processMemoryBytes(proc, totalMemory: totalMemory)
        let memPercent = totalMemory > 0 ? Double(bytes) / Double(totalMemory) * 100 : max(0, proc.memory ?? 0)
        let cpuTint: Color = cpu >= 50 ? .voidWarm : (cpu >= 10 ? .voidGold : .voidMuted)
        return HStack(spacing: 8) {
            Text(proc.name ?? "—")
                .font(.callout.weight(.medium))
                .foregroundStyle(Color.voidInk)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(proc.command ?? proc.name ?? "")
            Text("\(proc.pid)")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Color.voidFaint)
                .frame(width: 62, alignment: .trailing)
            Text(String(format: "%.1f%%", cpu))
                .font(.caption.weight(.medium))
                .monospacedDigit()
                .foregroundStyle(cpuTint)
                .frame(width: 70, alignment: .trailing)
            Text("\(VoidFormat.bytes(bytes)) · \(String(format: "%.1f%%", memPercent))")
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(Color.voidMuted)
                .lineLimit(1)
                .frame(width: 92, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Color.white.opacity(striped ? 0.035 : 0.0))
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
            VoidOrb(size: 92, glow: true)
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Reading system stats…")
                    .font(.headline)
                    .foregroundStyle(Color.voidInk)
            }
            Text("The engine takes its first sample now. Gauges appear as soon as it arrives.")
                .font(.callout)
                .foregroundStyle(Color.voidMuted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .voidGlass(cornerRadius: 22, tint: 0.05)
    }

    private var idleCard: some View {
        VStack(spacing: 14) {
            VoidOrb(size: 96, glow: false)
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
                    .frame(maxWidth: 440)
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
