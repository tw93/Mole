import Foundation

/*
  The Scan screen reads two read-only previews from the engine:

    - `void clean --dry-run`, which also writes a per-item preview file with a
      section for each cleanup area and a summary at the end;
    - `void optimize --dry-run`, whose summary says how many safe maintenance
      tasks it would apply.

  Nothing is removed here. The reports give the real sizes and counts the Scan
  screen shows, and the selected groups become the batch that Send to Void runs.
*/

enum VoidScanPhase: Equatable {
    case idle
    case scanning
    case ready
    case failed
}

struct VoidScanSection: Identifiable, Equatable {
    let name: String
    let items: Int
    let bytes: Int64
    var id: String { name }
}

struct VoidCleanScan: Equatable {
    let bytes: Int64
    let items: Int
    let sections: [VoidScanSection]
}

struct VoidOptimizeScan: Equatable {
    let tasks: Int
    let available: Bool
    let note: String
}

enum VoidScanRunner {
    struct Result {
        let code: Int32
        let output: String
    }

    /// Run one read-only preview and return its combined output. stdout and
    /// stderr share one pipe so a full stderr pipe cannot block the process
    /// while this side waits for stdout to close.
    nonisolated static func run(engine: URL, arguments: [String]) -> Result {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/bash")
        proc.arguments = [engine.path] + arguments
        proc.currentDirectoryURL = engine.deletingLastPathComponent()

        var env = ProcessInfo.processInfo.environment
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        proc.environment = env
        proc.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe

        do {
            try proc.run()
        } catch {
            return Result(code: -1, output: "Could not start the engine: \(error.localizedDescription)")
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        return Result(code: proc.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }
}

enum VoidScanParser {
    /// Read the preview file the clean dry run names in its output, then parse
    /// that file. It has sections, one path per item, and a summary at the end.
    nonisolated static func parseClean(_ output: String) -> VoidCleanScan? {
        guard let path = previewPath(in: output),
              let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return parseCleanPreview(text)
    }

    nonisolated static func parseCleanPreview(_ text: String) -> VoidCleanScan {
        var sections: [VoidScanSection] = []
        var current: String?
        var sectionItems = 0
        var sectionBytes: Int64 = 0
        var totalItems = 0
        var totalBytes: Int64 = 0

        func flushSection() {
            guard let name = current, sectionItems > 0 else { return }
            sections.append(VoidScanSection(name: name, items: sectionItems, bytes: sectionBytes))
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("=== ") && line.hasSuffix(" ===") {
                flushSection()
                current = String(line.dropFirst(4).dropLast(4))
                sectionItems = 0
                sectionBytes = 0
                continue
            }
            if line.hasPrefix("#") {
                if line.hasPrefix("# Potential cleanup:") {
                    totalBytes = VoidModel.parseHumanSize(String(line.dropFirst("# Potential cleanup:".count)))
                } else if line.hasPrefix("# Items:") {
                    totalItems = Int(String(line.dropFirst("# Items:".count)).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                continue
            }
            guard !line.isEmpty, current != nil else { continue }
            sectionItems += 1
            sectionBytes += VoidModel.parseHumanSize(entrySize(line))
        }
        flushSection()

        let summedBytes = sections.reduce(Int64(0)) { $0 + $1.bytes }
        let summedItems = sections.reduce(0) { $0 + $1.items }
        return VoidCleanScan(
            bytes: max(totalBytes, summedBytes),
            items: max(totalItems, summedItems),
            sections: sections
        )
    }

    /// The dry-run summary says "Would apply N optimizations" when it worked.
    /// A non-zero exit or a missing summary means the tool cannot run here, and
    /// the row shows the last thing the engine said (for example, a missing
    /// dependency).
    nonisolated static func parseOptimize(output: String, exitCode: Int32) -> VoidOptimizeScan? {
        let clean = stripANSI(output)
        if exitCode == 0 {
            var tasks = 0
            for line in clean.split(separator: "\n") {
                if line.lowercased().contains("would apply"),
                   let number = firstNumber(in: String(line)) {
                    tasks = number
                    break
                }
            }
            return VoidOptimizeScan(
                tasks: tasks,
                available: true,
                note: tasks > 0 ? "\(tasks) safe maintenance tasks" : "Nothing to do"
            )
        }
        return VoidOptimizeScan(tasks: 0, available: false, note: lastLine(clean) ?? "Optimize is not available.")
    }

    nonisolated static func lastLine(_ text: String) -> String? {
        let lines = stripANSI(text)
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let last = lines.last else { return nil }
        return String(last.prefix(160))
    }

    private nonisolated static func previewPath(in output: String) -> String? {
        for line in output.split(separator: "\n") {
            guard let range = line.range(of: "Detailed file list: ") else { continue }
            return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    private nonisolated static func entrySize(_ line: String) -> String {
        guard let range = line.range(of: "  # ", options: .backwards) else { return "" }
        return String(line[range.upperBound...])
    }

    private nonisolated static func firstNumber(in text: String) -> Int? {
        var digits = ""
        for ch in text {
            if ch.isNumber {
                digits.append(ch)
            } else if !digits.isEmpty {
                break
            }
        }
        return Int(digits)
    }

    private nonisolated static func stripANSI(_ text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: "\u{001B}\\[[0-9;]*m") else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "")
    }
}
