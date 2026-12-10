import AppKit
import Foundation

struct MoleError: LocalizedError {
    let detail: String
    var errorDescription: String? { detail }

    init(_ detail: String) { self.detail = detail }
}

struct Mole {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let path = "/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/local/sbin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let previewFile = home.appendingPathComponent(".config/mole/clean-list.txt")

    let executable: URL

    init?() {
        let directories = ["/opt/homebrew/bin", "/usr/local/bin", Self.home.appendingPathComponent(".local/bin").path]
        guard let url = directories.map({ URL(fileURLWithPath: $0).appendingPathComponent("mole") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else { return nil }
        executable = url
    }

    func run(_ arguments: [String]) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: temporary) }
            let stdout = temporary.appendingPathComponent("stdout")
            let stderr = temporary.appendingPathComponent("stderr")
            try Data().write(to: stdout)
            try Data().write(to: stderr)
            let output = try FileHandle(forWritingTo: stdout)
            defer { try? output.close() }
            let errors = try FileHandle(forWritingTo: stderr)
            defer { try? errors.close() }

            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            process.currentDirectoryURL = Self.home
            process.environment = ProcessInfo.processInfo.environment.merging([
                "PATH": executable.deletingLastPathComponent().path + ":" + Self.path,
                "TERM": "dumb",
                "NO_COLOR": "1",
                "MO_NO_OPLOG": "1",
            ]) { _, value in value }
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output
            process.standardError = errors
            try process.run()
            process.waitUntilExit()

            let result = Self.plainText(String(decoding: try Data(contentsOf: stdout), as: UTF8.self))
            let diagnostics = Self.plainText(String(decoding: try Data(contentsOf: stderr), as: UTF8.self))
            guard process.terminationStatus == 0 else {
                let detail = [result, diagnostics].filter { !$0.isEmpty }.joined(separator: "\n\n")
                throw MoleError("Mole завершил команду с кодом \(process.terminationStatus).\n\n\(detail)")
            }
            if arguments.contains("--json") || arguments.contains("--list") { return result }
            return [result, diagnostics].filter { !$0.isEmpty }.joined(separator: "\n\n")
        }.value
    }

    func json<T: Decodable>(_ type: T.Type, _ arguments: [String]) async throws -> T {
        let result = try await run(arguments)
        do {
            return try JSONDecoder().decode(type, from: Data(result.utf8))
        } catch {
            throw MoleError("Не удалось прочитать отчёт Mole.\n\n\(error.localizedDescription)")
        }
    }

    private static func plainText(_ input: String) -> String {
        input.replacingOccurrences(of: "\u{001B}\\[[0-?]*[ -/]*[@-~]", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @MainActor
    func openTerminal(_ command: MoleCommand) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let script = directory.appendingPathComponent("Mole.command")
        let path = executable.deletingLastPathComponent().path + ":" + Self.path
        do {
            let body = """
            #!/bin/bash
            /bin/rm -f -- "$0"
            /bin/rmdir -- "${0%/*}"
            export PATH=\(Self.quote(path))
            cd -- "$HOME" || exit 1
            exec \(Self.quote(executable.path)) \(command.rawValue)

            """
            try Data(body.utf8).write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app", isDirectory: true)
            _ = try await NSWorkspace.shared.open([script], withApplicationAt: terminal, configuration: .init())
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

enum MoleCommand: String {
    case clean, optimize, uninstall, purge, installer

    var title: String {
        switch self {
        case .clean: "Очистка"
        case .optimize: "Обслуживание"
        case .uninstall: "Удаление приложений"
        case .purge: "Артефакты сборки"
        case .installer: "Старые установщики"
        }
    }

    var symbol: String {
        switch self {
        case .clean: "sparkles"
        case .optimize: "wrench.and.screwdriver"
        case .uninstall: "app.dashed"
        case .purge: "hammer"
        case .installer: "shippingbox"
        }
    }

    var description: String {
        switch self {
        case .clean: "Найдите кэши, журналы и остатки удалённых приложений."
        case .optimize: "Просмотрите, какие задачи обслуживания macOS предлагает Mole."
        case .uninstall: "Выберите приложения и проверьте связанные файлы в меню Mole."
        case .purge: "Найдите артефакты сборки в папках проектов."
        case .installer: "Найдите скачанные образы дисков и пакеты установки."
        }
    }
}

struct MacStatus: Decodable {
    struct CPU: Decodable { let usage: Double? }
    struct Memory: Decodable {
        let used: Int64?
        let total: Int64?
        let used_percent: Double?
    }
    struct Disk: Decodable {
        let mount: String
        let used: Int64
        let total: Int64
        let used_percent: Double
    }

    let host: String?
    let health_score: Int?
    let cpu: CPU?
    let memory: Memory?
    let disks: [Disk]?
    let uptime: String?
}

struct DiskReport: Decodable {
    struct Entry: Decodable, Identifiable {
        let name: String
        let path: String
        let size: Int64
        let is_dir: Bool
        let scan_status: String?
        var id: String { path }
    }

    let path: String
    let entries: [Entry]?
    let total_size: Int64?
    let scan_status: String?
}

struct InstalledApp: Decodable, Identifiable {
    let name: String
    let path: String
    let source: String
    let size: String?
    var id: String { path }
}

func bytes(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
}
