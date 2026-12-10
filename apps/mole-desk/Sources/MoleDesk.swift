import AppKit
import SwiftUI

enum Section: String, CaseIterable, Identifiable {
    case overview, clean, disk, apps, maintenance

    var id: Self { self }

    var title: String {
        switch self {
        case .overview: "Обзор"
        case .clean: "Очистка"
        case .disk: "Диск"
        case .apps: "Приложения"
        case .maintenance: "Обслуживание"
        }
    }

    var symbol: String {
        switch self {
        case .overview: "gauge.with.dots.needle.67percent"
        case .clean: "sparkles"
        case .disk: "internaldrive"
        case .apps: "square.grid.2x2"
        case .maintenance: "wrench.and.screwdriver"
        }
    }

    var subtitle: String {
        switch self {
        case .overview: "Загрузка системы и место на диске"
        case .clean: MoleCommand.clean.description
        case .disk: "Посмотрите, какие файлы и папки занимают место."
        case .apps: "Установленные приложения, которые обнаружил Mole."
        case .maintenance: "Обслуживание macOS, папок проектов и установщиков."
        }
    }
}

@main
struct MoleDeskApp: App {
    var body: some Scene {
        Window("Mole Desk", id: "main") {
            Dashboard()
                .frame(minWidth: 820, minHeight: 610)
        }
        .defaultSize(width: 980, height: 720)
    }
}

struct Dashboard: View {
    private let accent = Color(red: 0.17, green: 0.56, blue: 0.44)
    @State private var section: Section? = .overview
    @State private var mole = Mole()
    @State private var version: String?
    @State private var busy: Section?
    @State private var operationError: String?
    @State private var errorSection: Section?
    @State private var confirmation: MoleCommand?
    @State private var showConfirmation = false
    @State private var status: MacStatus?
    @State private var report: DiskReport?
    @State private var folder = Mole.home
    @State private var installed: [InstalledApp]?
    @State private var search = ""
    @State private var tool: MoleCommand = .optimize
    @State private var previews: [MoleCommand: String] = [:]

    private var current: Section { section ?? .overview }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 11) {
                    Image(systemName: "square.stack.3d.up.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(accent.gradient, in: RoundedRectangle(cornerRadius: 10))
                    Text("Mole Desk").font(.title3.weight(.semibold))
                    Spacer(minLength: 0)
                }
                .padding(16)

                List(Section.allCases, selection: $section) { item in
                    Label(item.title, systemImage: item.symbol)
                        .padding(.vertical, 4)
                        .tag(item)
                }
                .listStyle(.sidebar)

                HStack(spacing: 7) {
                    Circle().fill(mole == nil ? Color.orange : accent).frame(width: 6, height: 6)
                    Text(version ?? (mole == nil ? "Mole CLI не найден" : "Mole CLI"))
                        .font(.caption.monospaced())
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.secondary)
                .padding(16)
            }
            .navigationSplitViewColumnWidth(min: 185, ideal: 198, max: 230)
        } detail: {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    if mole == nil {
                        missingMole
                    } else {
                        if errorSection == current, let operationError {
                            Panel {
                                Label("Сбой команды", systemImage: "exclamationmark.triangle")
                                    .font(.headline)
                                ScrollView {
                                    Text(operationError).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .frame(maxHeight: 140)
                            }
                        }
                        switch current {
                        case .overview: overview
                        case .clean: commandPanel(.clean)
                        case .disk: disk
                        case .apps: apps
                        case .maintenance: maintenance
                        }
                    }
                }
                .frame(maxWidth: 980, alignment: .leading)
                .padding(30)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .tint(accent)
        .task {
            await loadVersion()
            refreshOverview()
        }
        .onChange(of: section) { _, value in
            if value == .apps, installed == nil { refreshApps() }
        }
        .alert(confirmation?.title ?? "Выполнить команду?", isPresented: $showConfirmation, presenting: confirmation) { action in
            Button("Отмена", role: .cancel) {}
            Button("Запустить в Терминале", role: action == .optimize ? nil : .destructive) {
                perform {
                    try await $0.openTerminal(action)
                    previews[action] = nil
                }
            }
        } message: { action in
            if action == .clean {
                Text("Mole повторно проверит систему и может безвозвратно удалить найденные файлы. Список может отличаться от предварительного просмотра.")
            } else {
                Text("Mole запустит обслуживание macOS в Терминале и при необходимости запросит права администратора.")
            }
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 15) {
            Image(systemName: current.symbol)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(accent)
                .frame(width: 53, height: 53)
                .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                Text(current.title).font(.system(size: 34, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(current.subtitle).foregroundStyle(.secondary)
            }
            Spacer()
            if let busy {
                ProgressView().controlSize(.small).accessibilityLabel("Выполняется: \(busy.title)")
            }
        }
    }

    private var missingMole: some View {
        Panel {
            Text("Установите Mole CLI").font(.headline)
            Text("В Терминале выполните команду Homebrew, затем обновите подключение.")
                .foregroundStyle(.secondary)
            Text("brew install mole").font(.body.monospaced()).textSelection(.enabled)
            Button("Обновить подключение", systemImage: "arrow.clockwise") {
                mole = Mole()
                Task {
                    await loadVersion()
                    refreshOverview()
                }
            }
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(status?.host?.isEmpty == false ? status?.host ?? "Этот Mac" : "Этот Mac")
                    .font(.title2.weight(.semibold))
                Spacer()
                Button("Обновить", systemImage: "arrow.clockwise", action: refreshOverview)
                    .disabled(busy != nil)
            }
            if let status {
                let storage = status.disks?.first(where: { $0.mount == "/" })
                HStack(alignment: .top, spacing: 12) {
                    metric("Процессор", icon: "cpu", value: status.cpu?.usage, detail: nil)
                    metric("Память", icon: "memorychip", value: status.memory?.used_percent,
                           detail: status.memory?.total.map(bytes))
                    metric("Диск", icon: "internaldrive", value: storage?.used_percent,
                           detail: storage.map { "\(bytes(max(0, $0.total - $0.used))) свободно" })
                }
                if let score = status.health_score {
                    Panel {
                        Label("Оценка Mole", systemImage: "heart.text.square")
                            .font(.headline)
                        Text("\(score) из 100").font(.title2.monospacedDigit())
                        if let uptime = status.uptime, !uptime.isEmpty {
                            Text("Время работы: \(uptime)").foregroundStyle(.secondary)
                        }
                    }
                }
            } else if busy == .overview {
                Text("Собираю показатели…").foregroundStyle(.secondary)
            }
        }
    }

    private func metric(_ title: String, icon: String, value: Double?, detail: String?) -> some View {
        Panel {
            Label(title, systemImage: icon).foregroundStyle(.secondary)
            Text(value.map { "\(Int($0.rounded()))%" } ?? "—")
                .font(.system(size: 30, weight: .semibold, design: .rounded).monospacedDigit())
            if let value {
                ProgressView(value: min(max(value / 100, 0), 1)).labelsHidden()
            }
            Text(detail ?? " ").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var disk: some View {
        VStack(alignment: .leading, spacing: 14) {
            Panel {
                Text(folder.path).font(.body.monospaced()).textSelection(.enabled)
                    .lineLimit(2).truncationMode(.middle)
                HStack {
                    Button("Сканировать", systemImage: "magnifyingglass") { scan(folder) }
                        .buttonStyle(.borderedProminent)
                    Button("Выбрать папку…", systemImage: "folder", action: chooseFolder)
                    if let report {
                        Button("На уровень выше", systemImage: "arrow.up") {
                            scan(URL(fileURLWithPath: report.path).deletingLastPathComponent())
                        }
                        .disabled(report.path == "/")
                    }
                }
                .disabled(busy != nil)
            }

            if let report {
                let entries = (report.entries ?? []).sorted { $0.size > $1.size }
                Panel {
                    HStack {
                        Text("Содержимое папки").font(.headline)
                        Spacer()
                        Text(scanSize(report.total_size ?? 0, status: report.scan_status))
                            .font(.headline.monospacedDigit())
                    }
                    if report.scan_status == "partial" || report.scan_status == "unavailable" {
                        Label("Mole смог прочитать только часть данных. Проверьте права доступа к папке.",
                              systemImage: "exclamationmark.circle")
                            .foregroundStyle(.secondary)
                    }
                    if entries.isEmpty {
                        Text("Mole не нашёл записей в этой папке.").foregroundStyle(.secondary)
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(entries, id: \.id) { entry in
                            HStack {
                                Image(systemName: entry.is_dir ? "folder" : "doc")
                                    .foregroundStyle(accent).frame(width: 20)
                                Text(entry.name).lineLimit(1).help(entry.path)
                                Spacer()
                                Text(scanSize(entry.size, status: entry.scan_status))
                                    .monospacedDigit().foregroundStyle(.secondary)
                                Button {
                                    if entry.is_dir {
                                        scan(URL(fileURLWithPath: entry.path, isDirectory: true))
                                    } else {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
                                    }
                                } label: {
                                    Image(systemName: entry.is_dir ? "chevron.right" : "arrow.up.forward.app")
                                }
                                .help(entry.is_dir ? "Сканировать папку" : "Показать в Finder")
                                .accessibilityLabel(entry.is_dir ? "Сканировать папку \(entry.name)" : "Показать \(entry.name) в Finder")
                                .buttonStyle(.borderless)
                                .disabled(busy != nil)
                            }
                            .padding(.vertical, 9)
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private var apps: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                TextField("Поиск по названию", text: $search)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Поиск по названию")
                Button("Обновить", systemImage: "arrow.clockwise", action: refreshApps)
                Button("Открыть удаление", systemImage: "terminal") { launch(.uninstall) }
                    .help("Откроет интерактивный выбор приложений в Терминале")
            }
            .disabled(busy != nil)
            if let installed {
                let filtered = installed.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }
                Panel {
                    if filtered.isEmpty {
                        Text(search.isEmpty ? "Mole не нашёл приложений." : "По этому запросу ничего не найдено.")
                            .foregroundStyle(.secondary)
                    }
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { app in
                            HStack {
                                Image(systemName: "app").foregroundStyle(accent)
                                Text(app.name).lineLimit(1).help(app.path)
                                Spacer()
                                if let size = app.size, size != "--", !size.isEmpty {
                                    Text(size).foregroundStyle(.secondary).monospacedDigit()
                                }
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: app.path)])
                                } label: {
                                    Image(systemName: "arrow.up.forward.app")
                                }
                                .accessibilityLabel("Показать \(app.name) в Finder")
                                .help("Показать в Finder")
                                .buttonStyle(.borderless)
                            }
                            .padding(.vertical, 9)
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private var maintenance: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Задача", selection: $tool) {
                ForEach([MoleCommand.optimize, .purge, .installer], id: \.self) { command in
                    Text(command.title).tag(command)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            commandPanel(tool)
        }
    }

    private func commandPanel(_ command: MoleCommand) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            Panel {
                Label(command.title, systemImage: command.symbol).font(.headline)
                if command != .clean { Text(command.description).foregroundStyle(.secondary) }
                Text("Сначала запустите предварительный просмотр. Саму операцию Mole выполнит в Терминале.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Предпросмотр", systemImage: "magnifyingglass") {
                        previews[command] = nil
                        perform { mole in
                            previews[command] = try await mole.run([command.rawValue, "--dry-run"])
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    if previews[command] != nil {
                        Button("Продолжить в Терминале", systemImage: "terminal") { launch(command) }
                    }
                }
                .disabled(busy != nil)
            }
            if let preview = previews[command] {
                Panel {
                    HStack {
                        Text("Отчёт Mole").font(.headline)
                        Spacer()
                        if command == .clean, preview.contains("Detailed file list:"),
                           FileManager.default.isReadableFile(atPath: Mole.previewFile.path) {
                            Button("Открыть список файлов", systemImage: "doc.text") {
                                NSWorkspace.shared.open(Mole.previewFile)
                            }
                        }
                    }
                    Text(preview.isEmpty ? "Mole не вывел результатов." : preview)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func loadVersion() async {
        guard let mole, let details = try? await mole.run(["--version"]) else { return }
        version = details.split(separator: "\n").first.map(String.init)
    }

    private func perform(_ action: @escaping @MainActor (Mole) async throws -> Void) {
        guard let mole, busy == nil else { return }
        let origin = current
        busy = origin
        operationError = nil
        errorSection = nil
        Task { @MainActor in
            defer { busy = nil }
            do {
                try await action(mole)
            } catch {
                operationError = error.localizedDescription
                errorSection = origin
            }
        }
    }

    private func refreshOverview() {
        perform { mole in status = try await mole.json(MacStatus.self, ["status", "--json"]) }
    }

    private func refreshApps() {
        perform { mole in installed = try await mole.json([InstalledApp].self, ["uninstall", "--list"]) }
    }

    private func scan(_ target: URL) {
        guard busy == nil else { return }
        folder = target
        report = nil
        perform { mole in report = try await mole.json(DiskReport.self, ["analyze", "--json", target.path]) }
    }

    private func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.directoryURL = folder
        picker.prompt = "Сканировать"
        picker.begin { response in
            if response == .OK, let url = picker.url { scan(url) }
        }
    }

    private func scanSize(_ size: Int64, status: String?) -> String {
        switch status {
        case "unavailable": "Не измерено"
        case "partial": "≥ " + bytes(size)
        default: bytes(size)
        }
    }

    private func launch(_ command: MoleCommand) {
        if command == .clean || command == .optimize {
            confirmation = command
            showConfirmation = true
        } else {
            perform {
                try await $0.openTerminal(command)
                previews[command] = nil
            }
        }
    }
}

private struct Panel<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            content
        }
        .padding(17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(.primary.opacity(0.08))
                .allowsHitTesting(false)
        }
    }
}
