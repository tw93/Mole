import AppKit
import Foundation
import SwiftUI

/*
  The tools the app can drive. Each case maps to a subcommand of the Void
  engine (the shell + Go code in lib/ and cmd/). Destructive tools run with
  --dry-run in the console; a real run starts here in the app after a
  confirmation sheet, with an optional Mac password for admin steps.
*/
enum VoidTool: String, CaseIterable, Identifiable {
    case clean
    case uninstall
    case optimize
    case analyze
    case purge
    case installer
    case slim
    case status
    case history
    case touchid

    var id: String { rawValue }

    var title: String {
        switch self {
        case .clean: return "Clean"
        case .uninstall: return "Uninstall"
        case .optimize: return "Optimize"
        case .analyze: return "Analyze"
        case .purge: return "Purge"
        case .installer: return "Installer"
        case .slim: return "Slim"
        case .status: return "Status"
        case .history: return "History"
        case .touchid: return "Touch ID"
        }
    }

    var detail: String {
        switch self {
        case .clean: return "Caches, logs and leftovers from removed apps."
        case .uninstall: return "Remove apps together with their leftover files."
        case .optimize: return "Refresh caches and services, repair safe issues."
        case .analyze: return "Measure disk usage and find the big folders."
        case .purge: return "Project build artifacts such as node_modules."
        case .installer: return "Old installers, disk images and archives."
        case .slim: return "Remove Intel code from universal apps."
        case .status: return "A live snapshot of CPU, memory, disk and power."
        case .history: return "Undo log of cleanup and uninstall operations."
        case .touchid: return "Touch ID for sudo, with a dry-run preview."
        }
    }

    var icon: String {
        switch self {
        case .clean: return "sparkles"
        case .uninstall: return "trash"
        case .optimize: return "wand.and.stars"
        case .analyze: return "chart.pie"
        case .purge: return "shippingbox"
        case .installer: return "archivebox"
        case .slim: return "scissors"
        case .status: return "waveform.path.ecg"
        case .history: return "clock.arrow.circlepath"
        case .touchid: return "touchid"
        }
    }

    /// Tools that change files or settings. They run in-app with a
    /// confirmation sheet when dry run is off.
    var isDestructive: Bool {
        switch self {
        case .clean, .uninstall, .optimize, .purge, .installer, .slim:
            return true
        default:
            return false
        }
    }

    var supportsDryRun: Bool { isDestructive }

    /// Arguments for the built-in console. Read-only tools ask for JSON where
    /// the engine provides it, so the output is plain text with no TUI.
    func arguments(dryRun: Bool) -> [String] {
        switch self {
        case .analyze: return ["analyze", "--json"]
        case .status: return ["status", "--json"]
        case .history: return ["history", "--json"]
        case .touchid: return ["touchid", "status"]
        default:
            return [rawValue] + (dryRun ? ["--dry-run"] : [])
        }
    }

    /// Arguments for an interactive run in Terminal.
    var interactiveArguments: [String] {
        switch self {
        case .touchid: return ["touchid"]
        default: return [rawValue]
        }
    }
}

struct SystemFact: Identifiable {
    let id = UUID()
    let icon: String
    let text: String
}

/// One item the engine reported as removed during a live clean.
struct VoidRemovedItem: Identifiable, Equatable {
    let id = UUID()
    let name: String
    let path: String
    let sizeText: String
    let bytes: Int64
}

enum VoidRunPhase: Equatable {
    case idle
    case running
    case finished
}

/// State the engine reports over the progress stream.
enum VoidRunState: Equatable {
    case working
    case blocked(String)
    case waiting
    case finished
    case failed

    /// Plain words for the stage, the list header and VoiceOver.
    var statusText: String {
        switch self {
        case .working: return "Sending to Void\u{2026}"
        case .blocked(let kind):
            switch kind {
            case "auth": return "Waiting for admin access\u{2026}"
            case "permission": return "Waiting for permission\u{2026}"
            default: return "Waiting for the engine\u{2026}"
            }
        case .waiting: return "Waiting\u{2026}"
        case .finished: return "Done"
        case .failed: return "Finished with errors"
        }
    }
}

/// The result of one live clean, shown on the result screen.
struct VoidLiveResult: Equatable {
    let bytes: Int64
    let items: Int
    let optimizations: Int
    let elapsed: Double
    let exitCode: Int32
    let cancelled: Bool
    let failed: Bool
}

/// A live run that is waiting for the user on the confirmation sheet.
struct VoidPendingRun: Identifiable {
    enum Kind {
        case batch([VoidTool])
        case console(tool: VoidTool, arguments: [String])
        case uninstall(names: [String], dryRun: Bool)
    }

    let id = UUID()
    let kind: Kind
    let title: String
    let summary: String

    var isBatch: Bool {
        if case .batch = kind { return true }
        return false
    }

    var isPreview: Bool {
        if case .uninstall(_, let dryRun) = kind { return dryRun }
        return false
    }

    var actionTitle: String {
        switch kind {
        case .batch: return "Send to Void"
        case .uninstall(_, let dryRun): return dryRun ? "Preview" : "Uninstall"
        case .console: return "Run"
        }
    }
}

/// One app from `vo uninstall --list` (JSON when stdout is piped).
struct VoidUninstallApp: Identifiable, Decodable, Hashable {
    let name: String
    let bundleID: String
    let source: String
    let uninstallName: String
    let path: String
    let size: String

    var id: String { path + "|" + uninstallName }

    /// The size text the engine gave, as bytes, for sorting and totals.
    var sizeBytes: Int64 { VoidModel.parseHumanSize(size) }

    enum CodingKeys: String, CodingKey {
        case name
        case bundleID = "bundle_id"
        case source
        case uninstallName = "uninstall_name"
        case path
        case size
    }
}

/// One tool run behind the Void stage: which tool, and the exact engine
/// arguments that run it without a terminal.
struct VoidRunSpec: Identifiable {
    let id = UUID()
    let tool: VoidTool
    let arguments: [String]

    init(tool: VoidTool, arguments: [String]? = nil) {
        self.tool = tool
        self.arguments = arguments ?? Self.defaultArguments(for: tool)
    }

    static func defaultArguments(for tool: VoidTool) -> [String] {
        switch tool {
        case .clean: return ["clean"]
        case .optimize: return ["optimize"]
        case .purge: return ["purge", "--yes"]
        case .installer: return ["installer", "--yes"]
        case .slim: return ["slim", "--yes"]
        case .uninstall: return ["uninstall", "--yes"]
        default: return [tool.rawValue]
        }
    }
}

/// The steps in a run that need admin rights. When the password field is left
/// blank these steps are skipped, and the app says so before and after the run.
enum VoidAdminPlan {
    static func steps(for kind: VoidPendingRun.Kind) -> [String] {
        switch kind {
        case .batch(let tools):
            var steps: [String] = []
            if tools.contains(.clean) {
                steps.append("System caches and logs in protected folders")
            }
            if tools.contains(.optimize) {
                steps.append("System maintenance tasks such as DNS and system cache refreshes")
            }
            if tools.contains(.uninstall) {
                steps.append("System-level app files and login items")
            }
            return steps
        case .console(let tool, _):
            switch tool {
            case .clean:
                return ["System caches and logs in protected folders"]
            case .optimize:
                return ["System maintenance tasks such as DNS and system cache refreshes"]
            case .uninstall:
                return ["System-level app files and login items"]
            default:
                return []
            }
        case .uninstall(_, let dryRun):
            return dryRun ? [] : ["System-level app files and login items"]
        }
    }
}

struct VoidEngineError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Hands the Mac password to sudo to start an admin session. The password is
/// written to sudo's stdin and never stored, logged or shown.
enum VoidSudo {
    nonisolated static func establish(password: String) -> String? {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        proc.arguments = ["-S", "-p", "", "-v"]
        let input = Pipe()
        let errors = Pipe()
        proc.standardInput = input
        proc.standardOutput = Pipe()
        proc.standardError = errors
        do {
            try proc.run()
        } catch {
            return "Could not start sudo."
        }
        if let data = (password + "\n").data(using: .utf8) {
            input.fileHandleForWriting.write(data)
        }
        try? input.fileHandleForWriting.close()
        let errorData = errors.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        if proc.terminationStatus == 0 { return nil }
        let reason = String(decoding: errorData, as: UTF8.self)
        if reason.localizedCaseInsensitiveContains("incorrect") || reason.localizedCaseInsensitiveContains("sorry") {
            return "That password was not accepted. Try again, or leave it blank to skip admin steps."
        }
        return "Admin access was not granted. Leave the password blank to run without admin steps."
    }
}

@MainActor
final class VoidModel: ObservableObject {
    // MARK: Selection and options
    @Published var selected: VoidTool = .clean
    @Published var dryRun = true

    // MARK: Run state
    @Published var running = false
    @Published var output = ""
    @Published var exitCode: Int32?
    @Published var elapsed: Double = 0

    // MARK: Live clean ("the Void")
    @Published var voidPhase: VoidRunPhase = .idle
    @Published var voidStatus: VoidRunState = .working
    @Published var removedItems: [VoidRemovedItem] = []
    /// Every progress event, including batch markers ("owner command: ...").
    /// The stage spawns one chip per event.
    @Published var removedEvents: Int = 0
    /// Items the engine removed. Batch markers are not counted, so the running
    /// counter matches the engine's final item count.
    @Published var removedCount: Int = 0
    @Published var removedBytes: Int64 = 0
    @Published var finalBytes: Int64 = 0
    @Published var finalItems: Int = 0
    @Published var showVoidResult = false
    @Published var pendingRun: VoidPendingRun?
    @Published var uninstallPickerOpen = false
    @Published var liveResult: VoidLiveResult?
    /// Set when a run started without a password and skipped admin steps.
    @Published var adminNotice: String?

    // MARK: Scan
    @Published var showScan = true
    @Published var scanPhase: VoidScanPhase = .idle
    @Published var scanClean: VoidCleanScan?
    @Published var scanOptimize: VoidOptimizeScan?
    @Published var scanCleanSelected = false
    @Published var scanOptimizeSelected = false
    @Published var scanError: String?

    // MARK: Live system monitor (Status)
    @Published var statusSnapshot: VoidStatusSnapshot?
    @Published var statusLive = false
    @Published var statusError: String?

    // MARK: Disk usage viewer (Analyze)
    @Published var analyzeResult: VoidAnalyzeResult?
    @Published var analyzeScanning = false
    @Published var analyzeError: String?
    /// The folder being looked at. nil is the machine-wide overview.
    @Published var analyzeTarget: String?
    /// Previous targets for the Back button; nil entries are the overview.
    @Published var analyzeBackStack: [String?] = []

    // MARK: Environment
    @Published var facts: [SystemFact] = []
    @Published var engineError: String?

    private var process: Process?
    private var startedAt: Date?
    private var timer: Timer?
    private let maxOutputCharacters = 240_000
    private var outBuffer: [UInt8] = []
    private var errBuffer: [UInt8] = []
    private var stopRequested = false
    private var doneBytes: Int64 = 0
    private var doneItems: Int = 0
    private var batchRuns: [VoidRunSpec] = []
    private var batchIndex = 0
    private var batchBytes: Int64 = 0
    private var batchItems: Int = 0
    private var batchOptimizations = 0
    private var toolBaseBytes: Int64 = 0
    private var toolBaseItems = 0
    private var scanTask: Task<Void, Never>?
    private var statusProcess: Process?
    private var statusBuffer = ""
    private var statusStopRequested = false
    private var analyzeProcess: Process?
    private var analyzeStopRequested = false

    var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }

    var actionTitle: String {
        if running { return "Stop" }
        if selected == .clean && !dryRun { return "Send to Void" }
        if selected == .status { return statusLive ? "Stop" : "Run" }
        if selected == .analyze { return analyzeScanning ? "Stop" : "Run" }
        return "Run"
    }

    // MARK: - Engine location

    /// The engine lives in Void.app/Contents/Resources/engine/void. When the
    /// app runs from a checkout (`swift run`), fall back to the repository
    /// root so development works without a bundle.
    var engineURL: URL? {
        if let env = ProcessInfo.processInfo.environment["VOID_ENGINE"], FileManager.default.isExecutableFile(atPath: env) {
            return URL(fileURLWithPath: env)
        }
        if let resources = Bundle.main.resourceURL {
            let bundled = resources.appendingPathComponent("engine/void")
            if FileManager.default.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("void")
        if FileManager.default.isExecutableFile(atPath: local.path) {
            return local
        }
        return nil
    }

    // MARK: - Lifecycle

    func startup() {
        if facts.isEmpty { refreshFacts() }
        guard engineURL != nil else {
            let message = "The Void engine was not found. Run ./build.sh to build Void.app, or set VOID_ENGINE to the void script."
            engineError = message
            if scanPhase == .idle {
                scanPhase = .failed
                scanError = message
            }
            return
        }
        engineError = nil
        if scanPhase == .idle, !running {
            startScan()
        }
    }

    func select(_ tool: VoidTool) {
        guard selected != tool else { return }
        if running { stop() }
        selected = tool
        showScan = false
        output = ""
        exitCode = nil
        elapsed = 0
        resetVoidRun()
        // Destructive tools start in preview mode; read-only tools do not use it.
        if tool.supportsDryRun { dryRun = true }
    }

    func refreshFacts() {
        var items: [SystemFact] = []

        let os = Self.capture("/usr/bin/sw_vers", ["-productVersion"])
        if !os.isEmpty {
            items.append(SystemFact(icon: "apple.logo", text: "macOS \(os)"))
        }

        #if arch(arm64)
        items.append(SystemFact(icon: "cpu", text: "Apple Silicon"))
        #else
        items.append(SystemFact(icon: "cpu", text: "Intel"))
        #endif

        if let free = Self.freeDiskSpace() {
            items.append(SystemFact(icon: "internaldrive", text: "\(free) free"))
        }

        facts = items
    }

    // MARK: - Run in the console

    /// Start or stop the current tool. Every tool runs in this app. A live
    /// destructive run asks on the confirmation sheet first: Uninstall opens
    /// the app picker, Clean runs behind the Void stage, and the other tools
    /// stream their output in the console.
    func run() {
        if running {
            stop()
            return
        }
        if selected == .status {
            startStatusMonitor()
            return
        }
        if selected == .analyze {
            startAnalyze()
            return
        }
        if selected == .uninstall {
            uninstallPickerOpen = true
            return
        }
        if selected.isDestructive && !dryRun {
            requestLiveRun(selected)
            return
        }
        startConsoleRun()
    }

    /// Build the confirmation for a live run of one tool.
    func requestLiveRun(_ tool: VoidTool) {
        guard !running else { return }
        guard engineURL != nil else {
            startup()
            return
        }
        let title: String
        let summary: String
        let kind: VoidPendingRun.Kind
        switch tool {
        case .clean:
            title = "Send these items to Void?"
            summary = "Void will clean the caches, logs and leftovers the engine picks for your user. It checks every item again at run time."
            kind = .batch([.clean])
        case .optimize:
            title = "Run Optimize?"
            summary = "Void will refresh caches and services and repair safe maintenance settings. It checks every task again at run time."
            kind = .console(tool: .optimize, arguments: ["optimize"])
        case .purge:
            title = "Run Purge?"
            summary = "Void will remove old project build artifacts such as node_modules and build folders. It checks every path again at run time."
            kind = .console(tool: .purge, arguments: ["purge", "--yes"])
        case .installer:
            title = "Run Installer cleanup?"
            summary = "Void will remove the old installers, disk images and archives it finds in your Downloads and other common folders. It checks every file again at run time."
            kind = .console(tool: .installer, arguments: ["installer", "--yes"])
        case .slim:
            title = "Run Slim?"
            summary = "Void will remove Intel code from every eligible universal app. Each original app moves to the Trash after its slimmed copy passes signing checks."
            kind = .console(tool: .slim, arguments: ["slim", "--yes"])
        default:
            return
        }
        pendingRun = VoidPendingRun(kind: kind, title: title, summary: summary)
    }

    /// Confirm a pending run. An empty password skips admin steps; a non-empty
    /// one starts a sudo session first and keeps the sheet open on failure.
    func confirmPendingRun(password: String) async -> String? {
        guard let pending = pendingRun, !running else { return nil }
        if !password.isEmpty {
            let failure = await Task.detached(priority: .userInitiated) {
                VoidSudo.establish(password: password)
            }.value
            if let failure { return failure }
        }
        pendingRun = nil
        let steps = VoidAdminPlan.steps(for: pending.kind)
        var skipNotice: String?
        if password.isEmpty && !steps.isEmpty && !pending.isPreview {
            skipNotice = "Admin steps were skipped (no password): " + steps.joined(separator: "; ") + "."
        }
        switch pending.kind {
        case .batch(let tools):
            showScan = false
            startVoidBatch(tools)
        case .console(let tool, let arguments):
            showScan = false
            resetVoidRun()
            selected = tool
            dryRun = false
            startVoidBatch(runs: [VoidRunSpec(tool: tool, arguments: arguments)])
        case .uninstall(let names, let isDryRun):
            showScan = false
            resetVoidRun()
            selected = .uninstall
            dryRun = isDryRun
            var args = ["uninstall", "--yes"]
            if isDryRun { args.append("--dry-run") }
            args.append("--")
            args.append(contentsOf: names)
            if isDryRun {
                startConsoleRun(arguments: args)
            } else {
                startVoidBatch(runs: [VoidRunSpec(tool: .uninstall, arguments: args)])
            }
        }
        adminNotice = skipNotice
        return nil
    }

    /// Ask to uninstall the apps chosen in the picker. With dry run on, this
    /// only previews them in the console.
    func requestUninstall(_ apps: [VoidUninstallApp]) {
        guard !apps.isEmpty, !running else { return }
        let names = apps.map(\.uninstallName)
        let shown = apps.prefix(6).map(\.name).joined(separator: ", ")
        let extra = apps.count > 6 ? " and \(apps.count - 6) more" : ""
        let summary: String
        if dryRun {
            summary = "Preview uninstalling \(apps.count) \(apps.count == 1 ? "app" : "apps"): \(shown)\(extra). Nothing will be removed."
        } else {
            summary = "Uninstall \(apps.count) \(apps.count == 1 ? "app" : "apps"): \(shown)\(extra). The apps and their leftovers go to the Trash so they can be recovered."
        }
        pendingRun = VoidPendingRun(
            kind: .uninstall(names: names, dryRun: dryRun),
            title: dryRun ? "Preview uninstall?" : "Uninstall these apps?",
            summary: summary
        )
    }

    /// Read the installed apps from the engine's read-only JSON listing.
    nonisolated static func fetchUninstallApps(engine: URL) throws -> [VoidUninstallApp] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [engine.path, "uninstall", "--list"]
        proc.currentDirectoryURL = engine.deletingLastPathComponent()
        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(path)"
        proc.environment = env
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        proc.standardInput = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            throw VoidEngineError(message: "Could not start the Void engine: \(error.localizedDescription)")
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let text = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw VoidEngineError(message: text.isEmpty ? "The engine could not list installed apps." : text)
        }
        do {
            let apps = try JSONDecoder().decode([VoidUninstallApp].self, from: data)
            return apps.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            throw VoidEngineError(message: "Could not read the app list from the engine.")
        }
    }

    private func startConsoleRun(arguments: [String]? = nil) {
        guard let engine = engineURL else {
            startup()
            return
        }

        startup()
        let args = arguments ?? selected.arguments(dryRun: dryRun)

        output = ""
        exitCode = nil
        elapsed = 0
        running = true
        startedAt = Date()

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [engine.path] + args
        proc.currentDirectoryURL = engine.deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(path)"
        proc.environment = env

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        proc.standardInput = FileHandle.nullDevice

        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            Task { @MainActor [weak self] in
                self?.append(text)
            }
        }

        proc.terminationHandler = { [weak self] finished in
            pipe.fileHandleForReading.readabilityHandler = nil
            let rest = pipe.fileHandleForReading.readDataToEndOfFile()
            let text = String(decoding: rest, as: UTF8.self)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !text.isEmpty { self.append(text) }
                self.finish(process: finished)
            }
        }

        do {
            try proc.run()
        } catch {
            pipe.fileHandleForReading.readabilityHandler = nil
            running = false
            exitCode = -1
            output = "Could not start the Void engine: \(error.localizedDescription)\n"
            return
        }

        process = proc
        startTimer()
    }

    func stop() {
        if statusLive {
            statusStopRequested = true
            statusLive = false
            let proc = statusProcess
            statusProcess = nil
            proc?.terminate()
            running = false
            timer?.invalidate()
            timer = nil
            return
        }
        if analyzeScanning {
            analyzeStopRequested = true
            analyzeScanning = false
            let proc = analyzeProcess
            analyzeProcess = nil
            proc?.terminate()
            running = false
            timer?.invalidate()
            timer = nil
            if analyzeResult == nil { analyzeError = "The scan was stopped." }
            return
        }
        guard let proc = process, proc.isRunning else { return }
        if voidPhase == .running { stopRequested = true }
        proc.terminate()
    }

    func clearOutput() {
        if running { return }
        output = ""
        exitCode = nil
        elapsed = 0
    }

    private func append(_ text: String) {
        output += text
        if output.count > maxOutputCharacters {
            output = String(output.suffix(maxOutputCharacters))
        }
    }

    private func finish(process proc: Process) {
        timer?.invalidate()
        timer = nil
        if let startedAt {
            elapsed = Date().timeIntervalSince(startedAt)
        }
        exitCode = proc.terminationStatus
        running = false
        self.process = nil
        refreshFacts()
    }

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startedAt = self.startedAt else { return }
                self.elapsed = Date().timeIntervalSince(startedAt)
            }
        }
    }

    // MARK: - Scan

    /// A read-only scan. Clean and Optimize run their preview modes, so the
    /// screen can show real sizes and counts without touching a file.
    func startScan() {
        guard !running, scanPhase != .scanning else { return }
        scanTask?.cancel()
        scanPhase = .scanning
        scanError = nil
        scanClean = nil
        scanOptimize = nil
        scanCleanSelected = false
        scanOptimizeSelected = false
        guard let engine = engineURL else {
            scanPhase = .failed
            scanError = engineError ?? "The Void engine was not found."
            return
        }

        scanTask = Task { [weak self] in
            let cleanRun = await Task.detached(priority: .userInitiated) {
                VoidScanRunner.run(engine: engine, arguments: ["clean", "--dry-run"])
            }.value
            if Task.isCancelled { return }
            let optimizeRun = await Task.detached(priority: .userInitiated) {
                VoidScanRunner.run(engine: engine, arguments: ["optimize", "--dry-run"])
            }.value
            if Task.isCancelled { return }
            guard let self else { return }
            self.applyScan(cleanRun: cleanRun, optimizeRun: optimizeRun)
        }
    }

    private func applyScan(cleanRun: VoidScanRunner.Result, optimizeRun: VoidScanRunner.Result) {
        let clean = VoidScanParser.parseClean(cleanRun.output)
        let optimize = VoidScanParser.parseOptimize(output: optimizeRun.output, exitCode: optimizeRun.code)
        scanClean = clean
        scanOptimize = optimize
        scanCleanSelected = (clean?.items ?? 0) > 0
        scanOptimizeSelected = (optimize?.tasks ?? 0) > 0

        if clean == nil && optimize == nil {
            scanPhase = .failed
            let detail = VoidScanParser.lastLine(cleanRun.output) ?? "The engine gave no output."
            scanError = "Void could not read a scan. \(detail)"
        } else {
            scanPhase = .ready
        }
    }

    /// The tools that Send to Void will run, in order.
    func selectedBatchTools() -> [VoidTool] {
        var tools: [VoidTool] = []
        if scanCleanSelected, (scanClean?.items ?? 0) > 0 {
            tools.append(.clean)
        }
        if scanOptimizeSelected, let optimize = scanOptimize, optimize.available, optimize.tasks > 0 {
            tools.append(.optimize)
        }
        return tools
    }

    var hasVoidSelection: Bool { !selectedBatchTools().isEmpty }

    func requestVoidBatch() {
        guard !running, hasVoidSelection else { return }
        pendingRun = VoidPendingRun(
            kind: .batch(selectedBatchTools()),
            title: "Send these items to Void?",
            summary: batchSummaryText
        )
    }

    func startSelectedVoidBatch() {
        let tools = selectedBatchTools()
        guard !running, !tools.isEmpty else { return }
        showScan = false
        startVoidBatch(tools)
    }

    var batchSummaryText: String {
        var parts: [String] = []
        if scanCleanSelected, let clean = scanClean, clean.items > 0 {
            parts.append("Clean \(clean.items) \(clean.items == 1 ? "item" : "items") (\(Self.formatVoidSize(clean.bytes)))")
        }
        if scanOptimizeSelected, let optimize = scanOptimize, optimize.available, optimize.tasks > 0 {
            parts.append("Optimize \(optimize.tasks) \(optimize.tasks == 1 ? "task" : "tasks")")
        }
        let list = parts.joined(separator: " and ")
        return (list.isEmpty ? "Nothing is selected." : list + ".") + " Void checks every item again at run time."
    }

    /// Back from the result screen to a fresh read-only scan.
    func returnToScan() {
        resetVoidRun()
        showScan = true
        startScan()
    }

    /// Slim has its own button. Open its read-only preview in the console.
    func openSlimPreview() {
        resetVoidRun()
        showScan = false
        selected = .slim
        dryRun = true
        output = ""
        exitCode = nil
        elapsed = 0
        run()
    }

    // MARK: - Live clean ("the Void")

    /// Run a batch of tools in order behind the Void stage. The engine does the
    /// deleting in its own process; this app only reads the progress stream.
    /// Totals add up across tools, and the chips keep coming.
    func startVoidBatch(_ tools: [VoidTool]) {
        startVoidBatch(runs: tools.map { VoidRunSpec(tool: $0) })
    }

    /// Run one or more tool runs behind the Void stage, each with its own
    /// engine arguments. Purge, Installer, Slim and Uninstall use --yes so the
    /// engine runs unattended after the app's confirmation sheet.
    func startVoidBatch(runs: [VoidRunSpec]) {
        guard !running, !runs.isEmpty else { return }
        guard let engine = engineURL else {
            startup()
            return
        }

        if scanPhase == .scanning {
            scanTask?.cancel()
            scanPhase = .idle
        }
        resetVoidRun()
        output = ""
        exitCode = nil
        elapsed = 0
        running = true
        startedAt = Date()
        stopRequested = false
        voidPhase = .running
        voidStatus = .working
        batchRuns = runs
        batchIndex = 0
        batchBytes = 0
        batchItems = 0
        batchOptimizations = 0
        launchVoidTool(runs[0], engine: engine)
        if running { startTimer() }
    }

    /// A plain live Clean still uses this path.
    func startLiveClean() {
        startVoidBatch([.clean])
    }

    private func launchVoidTool(_ run: VoidRunSpec, engine: URL) {
        doneBytes = 0
        doneItems = 0
        toolBaseBytes = removedBytes
        toolBaseItems = removedCount
        voidStatus = .working

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [engine.path] + run.arguments
        proc.currentDirectoryURL = engine.deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        env["VOID_PROGRESS_STREAM"] = "1"
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(path)"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        // Closed stdin keeps the engine in non-interactive mode: no prompts,
        // no terminal control codes, and no sudo request from the app.
        proc.standardInput = FileHandle.nullDevice

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor [weak self] in self?.consume(data, isError: false) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor [weak self] in self?.consume(data, isError: true) }
        }

        proc.terminationHandler = { [weak self] finished in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let outRest = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errRest = errPipe.fileHandleForReading.readDataToEndOfFile()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !outRest.isEmpty { self.consume(outRest, isError: false) }
                if !errRest.isEmpty { self.consume(errRest, isError: true) }
                self.flushBuffers()
                self.finishVoidTool(process: finished)
            }
        }

        do {
            try proc.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            running = false
            exitCode = -1
            stopRequested = false
            let message = "Could not start the Void engine: \(error.localizedDescription)"
            engineError = message
            output = message + "\n"
            finishVoidBatch(failed: true)
            return
        }

        process = proc
    }

    /// Leave the stage or result screen and return to the Clean console view.
    func resetVoidRun() {
        voidPhase = .idle
        voidStatus = .working
        removedItems = []
        removedEvents = 0
        removedCount = 0
        removedBytes = 0
        doneBytes = 0
        doneItems = 0
        finalBytes = 0
        finalItems = 0
        showVoidResult = false
        liveResult = nil
        outBuffer = []
        errBuffer = []
        stopRequested = false
        adminNotice = nil
        batchRuns = []
        batchIndex = 0
        batchBytes = 0
        batchItems = 0
        batchOptimizations = 0
        toolBaseBytes = 0
        toolBaseItems = 0
    }

    /// Open the History tool from the result screen.
    func showHistory() {
        resetVoidRun()
        if running { stop() }
        showScan = false
        selected = .history
        output = ""
        exitCode = nil
        elapsed = 0
        run()
    }

    private func consume(_ data: Data, isError: Bool) {
        let bytes = [UInt8](data)
        if isError {
            errBuffer.append(contentsOf: bytes)
        } else {
            outBuffer.append(contentsOf: bytes)
        }
        var buffer = isError ? errBuffer : outBuffer
        while let newline = buffer.firstIndex(of: 10) {
            let lineBytes = buffer[..<newline]
            buffer.removeFirst(newline + 1)
            let line = String(decoding: lineBytes, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
            if isError {
                handleErrorLine(line)
            } else {
                append(line + "\n")
            }
        }
        if isError {
            errBuffer = buffer
        } else {
            outBuffer = buffer
        }
    }

    private func flushBuffers() {
        if !errBuffer.isEmpty {
            let line = String(decoding: errBuffer, as: UTF8.self).replacingOccurrences(of: "\r", with: "")
            errBuffer = []
            if !line.isEmpty { handleErrorLine(line) }
        }
        if !outBuffer.isEmpty {
            let rest = String(decoding: outBuffer, as: UTF8.self)
            outBuffer = []
            if !rest.isEmpty {
                append(rest.hasSuffix("\n") ? rest : rest + "\n")
            }
        }
    }

    /// Engine events arrive on stderr as tab-separated lines that start with
    /// @@VOID_. Everything else is ordinary engine output for the console.
    private func handleErrorLine(_ line: String) {
        guard line.hasPrefix("@@VOID_") else {
            append(line + "\n")
            return
        }
        let parts = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        switch parts.first ?? "" {
        case "@@VOID_STATUS":
            handleStatus(parts.count > 1 ? parts[1] : "", parts.count > 2 ? parts[2] : "")
        case "@@VOID_REMOVED":
            handleRemoved(path: parts.count > 1 ? parts[1] : "", detail: parts.count > 2 ? parts[2] : "")
        case "@@VOID_DONE":
            doneItems = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
            doneBytes = parts.count > 2 ? Self.parseHumanSize(parts[2]) : 0
        default:
            break
        }
    }

    private func handleStatus(_ state: String, _ kind: String) {
        switch state {
        case "working": voidStatus = .working
        case "blocked": voidStatus = .blocked(kind)
        case "idle": voidStatus = .waiting
        case "done": voidStatus = .finished
        case "error": voidStatus = .failed
        default: break
        }
    }

    private func handleRemoved(path: String, detail: String) {
        guard !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        var name = url.lastPathComponent
        if name.isEmpty || name == "/" { name = path }
        let item = VoidRemovedItem(name: name, path: path, sizeText: detail, bytes: Self.parseHumanSize(detail))
        removedItems.append(item)
        if removedItems.count > 400 {
            removedItems.removeFirst(removedItems.count - 400)
        }
        removedEvents += 1
        // "owner command: ..." marks a batch (a tool cache) rather than a
        // single item; the engine's final item count leaves those out too.
        if !detail.hasPrefix("owner command") {
            removedCount += 1
        }
        removedBytes += item.bytes
    }

    private func finishVoidTool(process proc: Process) {
        timer?.invalidate()
        timer = nil
        if let startedAt {
            elapsed = Date().timeIntervalSince(startedAt)
        }
        exitCode = proc.terminationStatus
        running = false
        process = nil
        refreshFacts()

        // The user moved to another tool while the engine was stopping.
        guard voidPhase == .running else { return }

        // The engine's session total is authoritative. If a tool does not
        // write one, use what its own removed events added.
        let tool = batchRuns[batchIndex].tool
        batchBytes += doneBytes > 0 ? doneBytes : max(0, removedBytes - toolBaseBytes)
        if tool == .optimize {
            // Optimize reports maintenance tasks, not removed items.
            batchOptimizations += doneItems
        } else {
            batchItems += doneItems > 0 ? doneItems : max(0, removedCount - toolBaseItems)
        }
        let cancelled = stopRequested
        let failed = proc.terminationStatus != 0 && !cancelled

        if !cancelled, !failed, batchIndex + 1 < batchRuns.count, let engine = engineURL {
            batchIndex += 1
            running = true
            launchVoidTool(batchRuns[batchIndex], engine: engine)
            if running { startTimer() }
            return
        }

        finishVoidBatch(failed: failed)
    }

    private func finishVoidBatch(failed: Bool) {
        let bytes = batchBytes > 0 ? batchBytes : removedBytes
        let items = batchItems > 0 ? batchItems : removedCount
        finalBytes = bytes
        finalItems = items
        let cancelled = stopRequested
        liveResult = VoidLiveResult(
            bytes: bytes,
            items: items,
            optimizations: batchOptimizations,
            elapsed: elapsed,
            exitCode: exitCode ?? 0,
            cancelled: cancelled,
            failed: failed && !cancelled
        )
        voidStatus = (failed && !cancelled) ? .failed : .finished
        voidPhase = .finished

        if failed || cancelled {
            showVoidResult = true
        } else {
            // Let the ring give its soft pulse before the result screen.
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 950_000_000)
                guard let self, self.voidPhase == .finished else { return }
                self.showVoidResult = true
            }
        }
    }

    /// Parse the human sizes the engine writes ("3.1MB", "41KB", "512B",
    /// "1.00GB"). Text that is not a size ("owner command: npm cache",
    /// "symlink") counts as zero bytes; the item still counts as an item.
    nonisolated static func parseHumanSize(_ text: String) -> Int64 {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !trimmed.isEmpty else { return 0 }
        var number = ""
        var unit = ""
        var seenUnit = false
        for ch in trimmed {
            if !seenUnit, ch.isNumber || ch == "." || ch == "," {
                if ch != "," { number.append(ch) }
            } else if !seenUnit, ch == " " {
                continue
            } else {
                seenUnit = true
                unit.append(ch)
            }
        }
        guard let value = Double(number), value > 0 else { return 0 }
        let multiplier: Double
        switch unit {
        case "TB", "T": multiplier = 1_000_000_000_000
        case "GB", "G": multiplier = 1_000_000_000
        case "MB", "M": multiplier = 1_000_000
        case "KB", "K": multiplier = 1_000
        default: multiplier = 1
        }
        return Int64((value * multiplier).rounded())
    }

    /// Display sizes in the same decimal units the engine uses.
    nonisolated static func formatVoidSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 B" }
        let value = Double(bytes)
        if value >= 1_000_000_000_000 { return trimZeros(String(format: "%.2f", value / 1_000_000_000_000)) + " TB" }
        if value >= 1_000_000_000 { return trimZeros(String(format: "%.2f", value / 1_000_000_000)) + " GB" }
        if value >= 1_000_000 { return trimZeros(String(format: "%.1f", value / 1_000_000)) + " MB" }
        if value >= 1_000 { return String(format: "%.0f KB", value / 1_000) }
        return String(format: "%.0f B", value)
    }

    nonisolated private static func trimZeros(_ text: String) -> String {
        var value = text
        while value.hasSuffix("0") { value.removeLast() }
        if value.hasSuffix(".") { value.removeLast() }
        return value
    }

    // MARK: - Status (live system monitor)

    /// Start the live system monitor. The engine streams one JSON snapshot at
    /// a time with `status --watch --interval 2s`, and StatusView draws it as
    /// gauges and a process list. This only reads system stats.
    func startStatusMonitor() {
        if statusLive { stop(); return }
        guard !running else { return }
        guard let engine = engineURL else {
            startup()
            return
        }
        statusError = nil
        statusStopRequested = false
        statusBuffer = ""
        statusLive = true
        running = true
        startedAt = Date()
        elapsed = 0

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [engine.path, "status", "--watch", "--interval", "2s"]
        proc.currentDirectoryURL = engine.deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(path)"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor [weak self] in self?.consumeStatus(data) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor [weak self] in
                if !text.isEmpty { self?.statusError = text }
            }
        }
        proc.terminationHandler = { [weak self] finished in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            let rest = outPipe.fileHandleForReading.readDataToEndOfFile()
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !rest.isEmpty { self.consumeStatus(rest, flush: true) }
                guard self.statusProcess === finished else { return }
                self.timer?.invalidate()
                self.timer = nil
                if let startedAt = self.startedAt {
                    self.elapsed = Date().timeIntervalSince(startedAt)
                }
                self.statusLive = false
                self.running = false
                self.statusProcess = nil
                if !self.statusStopRequested && self.statusSnapshot == nil && self.statusError == nil {
                    self.statusError = "Status exited (code \(finished.terminationStatus))."
                }
                self.statusStopRequested = false
            }
        }

        do {
            try proc.run()
        } catch {
            statusLive = false
            running = false
            statusError = "Could not start the Void engine: \(error.localizedDescription)"
            return
        }
        statusProcess = proc
        startTimer()
    }

    private func consumeStatus(_ data: Data, flush: Bool = false) {
        statusBuffer += String(decoding: data, as: UTF8.self)
        var lines = statusBuffer.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if flush {
            statusBuffer = ""
        } else {
            statusBuffer = lines.popLast() ?? ""
        }
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let raw = trimmed.data(using: .utf8) else { continue }
            if let snapshot = VoidStatusSnapshot.decode(raw) {
                statusSnapshot = snapshot
                statusError = nil
            }
        }
    }

    // MARK: - Analyze (disk usage viewer)

    /// Run the read-only disk usage scan for the current folder, or the
    /// machine-wide overview when no folder is set.
    func startAnalyze() {
        if analyzeScanning { stop(); return }
        guard !running else { return }
        runAnalyze(target: analyzeTarget)
    }

    /// Go back to the machine-wide overview.
    func analyzeOverview() {
        guard !running, !analyzeScanning else { return }
        analyzeBackStack.removeAll()
        analyzeTarget = nil
        runAnalyze(target: nil)
    }

    /// Open a folder from the list and show what is inside it.
    func analyzeOpen(_ path: String) {
        guard !running, !analyzeScanning else { return }
        analyzeBackStack.append(analyzeTarget)
        analyzeTarget = path
        runAnalyze(target: path)
    }

    /// Go back to the previous folder or to the overview.
    func analyzeBack() {
        guard !running, !analyzeScanning, !analyzeBackStack.isEmpty else { return }
        let previous = analyzeBackStack.removeLast()
        analyzeTarget = previous
        runAnalyze(target: previous)
    }

    /// Let the user pick a folder to analyze. Only reads folder sizes.
    func chooseAnalyzeFolder() {
        guard !running, !analyzeScanning else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: analyzeTarget ?? NSHomeDirectory())
        panel.prompt = "Analyze"
        panel.message = "Choose a folder to measure disk usage. Nothing is changed."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        analyzeBackStack.append(analyzeTarget)
        analyzeTarget = url.path
        runAnalyze(target: url.path)
    }

    private func runAnalyze(target: String?) {
        guard let engine = engineURL else {
            startup()
            return
        }
        analyzeError = nil
        analyzeStopRequested = false
        analyzeScanning = true
        running = true
        startedAt = Date()
        elapsed = 0
        exitCode = nil

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        var args = ["analyze", "--json"]
        if let target, !target.isEmpty { args.append(target) }
        proc.arguments = [engine.path] + args
        proc.currentDirectoryURL = engine.deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        let path = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(path)"
        proc.environment = env

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice

        proc.terminationHandler = { [weak self] finished in
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            Task { @MainActor [weak self] in
                guard let self, self.analyzeProcess === finished else { return }
                self.finishAnalyze(out: outData, err: errData, status: finished.terminationStatus)
            }
        }

        do {
            try proc.run()
        } catch {
            analyzeScanning = false
            running = false
            analyzeError = "Could not start the Void engine: \(error.localizedDescription)"
            return
        }
        analyzeProcess = proc
        startTimer()
    }

    private func finishAnalyze(out: Data, err: Data, status: Int32) {
        timer?.invalidate()
        timer = nil
        if let startedAt {
            elapsed = Date().timeIntervalSince(startedAt)
        }
        exitCode = status
        analyzeScanning = false
        running = false
        analyzeProcess = nil
        refreshFacts()

        if analyzeStopRequested {
            analyzeStopRequested = false
            if analyzeResult == nil {
                analyzeError = "The scan was stopped."
            }
            return
        }
        if let result = VoidAnalyzeResult.decode(out) {
            analyzeResult = result
            analyzeError = nil
            return
        }
        let errText = String(decoding: err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let outText = String(decoding: out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        output = errText.isEmpty ? outText : errText
        if status == 0 {
            analyzeError = "The engine returned no disk data for this folder."
        } else {
            analyzeError = errText.isEmpty
                ? (outText.isEmpty ? "Analyze failed (exit \(status))." : outText)
                : errText
        }
    }

    // MARK: - Run in Terminal (optional fallback)

    /// Open Terminal with the tool's interactive command, for pickers that
    /// only exist in a real terminal. The app itself never needs this to run
    /// a tool.
    func openInTerminal() {
        if running { stop() }
        guard let engine = engineURL else {
            startup()
            return
        }

        let args = selected.interactiveArguments.map(Self.shellQuote).joined(separator: " ")
        let script = """
        #!/bin/bash
        # Generated by Void.app
        clear
        exec \(Self.shellQuote(engine.path)) \(args)
        """

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("Void-\(selected.rawValue)-\(UUID().uuidString.prefix(6)).command")
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            NSWorkspace.shared.open(file)
        } catch {
            engineError = "Could not open Terminal: \(error.localizedDescription)"
        }
    }

    // MARK: - Helpers

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func capture(_ path: String, _ arguments: [String]) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = arguments
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return ""
        }
    }

    static func freeDiskSpace() -> String? {
        let url = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage else { return nil }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useGB, .useTB]
        return formatter.string(fromByteCount: bytes)
    }
}
