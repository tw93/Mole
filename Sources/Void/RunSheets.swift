import AppKit
import SwiftUI

/*
  Sheets for live runs.

  RunConfirmSheet is the one place the app asks before it changes anything.
  It repeats what the engine will do, lists the steps that need admin rights,
  and offers an optional password field: a non-empty password starts a sudo
  session so admin steps can run without another prompt. A blank password runs
  the same tool without admin steps, and the sheet says which steps are skipped.

  UninstallPickerSheet lists the installed apps from the engine's read-only
  JSON output, so apps can be uninstalled here without a terminal picker. It
  shows app icons, sorts by size or name, and can select all matches.
*/

struct RunConfirmSheet: View {
    @ObservedObject var model: VoidModel
    let pending: VoidPendingRun
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorText: String?
    @State private var busy = false
    @FocusState private var passwordFocused: Bool

    private var adminSteps: [String] {
        VoidAdminPlan.steps(for: pending.kind)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                VoidOrb(size: 46, glow: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pending.title)
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color.voidInk)
                    Text(pending.summary)
                        .font(.callout)
                        .foregroundStyle(Color.voidMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().overlay(Color.white.opacity(0.12))

            adminSection

            if let errorText {
                Label(errorText, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Color.voidWarn)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Spacer(minLength: 8)
                Button("Cancel") {
                    password = ""
                    dismiss()
                }
                .buttonStyle(SoftButtonStyle())
                .keyboardShortcut(.cancelAction)
                .disabled(busy)

                Button {
                    submit()
                } label: {
                    HStack(spacing: 6) {
                        if busy {
                            ProgressView().controlSize(.mini)
                        }
                        Text(pending.actionTitle)
                    }
                }
                .buttonStyle(SoftButtonStyle(prominent: true, tint: pending.isBatch ? .voidWarm : .voidViolet))
                .keyboardShortcut(.defaultAction)
                .disabled(busy)
            }
        }
        .padding(22)
        .frame(width: 500)
        .background(VoidBackdrop())
        .preferredColorScheme(.dark)
        .onAppear {
            if !adminSteps.isEmpty { passwordFocused = true }
        }
    }

    // MARK: Admin section

    @ViewBuilder
    private var adminSection: some View {
        if adminSteps.isEmpty {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.callout)
                    .foregroundStyle(Color.voidGood)
                VStack(alignment: .leading, spacing: 3) {
                    Text("No admin steps")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.voidInk)
                    Text("This run works as your normal user and needs no password. Protected paths are still checked by the engine.")
                        .font(.caption)
                        .foregroundStyle(Color.voidMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.voidGood.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.voidGood.opacity(0.24), lineWidth: 1)
            )
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.voidWarn)
                    Text("Admin steps in this run")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.voidMuted)
                }

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(adminSteps, id: \.self) { step in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: password.isEmpty ? "minus.circle.fill" : "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(password.isEmpty ? Color.voidFaint : Color.voidGood)
                                .padding(.top, 1)
                            Text(step)
                                .font(.caption)
                                .foregroundStyle(password.isEmpty ? Color.voidMuted : Color.voidInk)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            Text(password.isEmpty ? "will be skipped" : "needs password")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(password.isEmpty ? Color.voidWarn : Color.voidGood)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(10)
                .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 11, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )

                SecureField("Mac password (optional)", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($passwordFocused)
                    .disabled(busy)
                    .onSubmit { submit() }

                if password.isEmpty {
                    Label("Leave it blank to skip the admin steps above. Void will do the rest as your user.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.voidWarn)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Label("The password starts one admin session for the steps above. It goes only to sudo and is never stored or shown.", systemImage: "key.fill")
                        .font(.caption)
                        .foregroundStyle(Color.voidMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func submit() {
        guard !busy else { return }
        busy = true
        errorText = nil
        let secret = password
        Task { @MainActor in
            let failure = await model.confirmPendingRun(password: secret)
            busy = false
            password = ""
            if let failure {
                errorText = failure
            } else {
                dismiss()
            }
        }
    }
}

struct UninstallPickerSheet: View {
    @ObservedObject var model: VoidModel
    @Environment(\.dismiss) private var dismiss
    @State private var apps: [VoidUninstallApp] = []
    @State private var chosen: Set<String> = []
    @State private var query = ""
    @State private var sort: SortOption = .size
    @State private var icons: [String: NSImage] = [:]
    @State private var loading = true
    @State private var loadError: String?

    enum SortOption: String, CaseIterable, Identifiable {
        case size = "Size"
        case name = "Name"
        var id: String { rawValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose apps to uninstall")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color.voidInk)
                    Text(model.dryRun
                         ? "Dry run is on: the selected apps are only previewed in the console."
                         : "Selected apps and their leftovers go to the Trash after you confirm. They play out behind the Void stage.")
                        .font(.caption)
                        .foregroundStyle(Color.voidMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Close") { dismiss() }
                    .buttonStyle(SoftButtonStyle())
            }

            HStack(spacing: 10) {
                TextField("Search apps", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .disabled(loading || loadError != nil)
                Picker("Sort", selection: $sort) {
                    ForEach(SortOption.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 150)
                .disabled(loading || loadError != nil)
                .help("Sort the list by app size (largest first) or name")
            }

            Group {
                if loading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Reading installed apps\u{2026}")
                            .font(.callout)
                            .foregroundStyle(Color.voidMuted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let loadError {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(Color.voidWarn)
                        Text(loadError)
                            .font(.callout)
                            .foregroundStyle(Color.voidMuted)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Try again") { Task { await load() } }
                            .buttonStyle(SoftButtonStyle())
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredApps.isEmpty {
                    Text(apps.isEmpty ? "The engine found no apps to list." : "No apps match \u{201C}\(query)\u{201D}.")
                        .font(.callout)
                        .foregroundStyle(Color.voidMuted)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    appList
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().overlay(Color.white.opacity(0.12))

            HStack(spacing: 10) {
                Text(selectionSummary)
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
                    .lineLimit(1)
                Button("Select All") {
                    chosen.formUnion(filteredApps.map(\.id))
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.voidCyan)
                .disabled(loading || loadError != nil || filteredApps.isEmpty)
                .help("Select every app shown in the list")
                Button("Clear") {
                    chosen.removeAll()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.voidMuted)
                .disabled(chosen.isEmpty)
                .help("Clear the selection")
                Spacer(minLength: 8)
                Button("Cancel") { dismiss() }
                    .buttonStyle(SoftButtonStyle())
                Button {
                    let picked = apps.filter { chosen.contains($0.id) }
                    dismiss()
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 350_000_000)
                        model.requestUninstall(picked)
                    }
                } label: {
                    Label(model.dryRun ? "Preview selected" : "Uninstall selected", systemImage: model.dryRun ? "eye" : "trash")
                }
                .buttonStyle(SoftButtonStyle(prominent: true, tint: model.dryRun ? .voidViolet : .voidWarm))
                .disabled(chosen.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 620, height: 610)
        .background(VoidBackdrop())
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private var selectionSummary: String {
        if chosen.isEmpty { return "0 selected" }
        let bytes = apps.reduce(Int64(0)) { $0 + (chosen.contains($1.id) ? $1.sizeBytes : 0) }
        let sizeText = bytes > 0 ? " · \(VoidModel.formatVoidSize(bytes))" : ""
        return "\(chosen.count) selected\(sizeText)"
    }

    private var filteredApps: [VoidUninstallApp] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: [VoidUninstallApp]
        if needle.isEmpty {
            base = apps
        } else {
            base = apps.filter {
                $0.name.localizedCaseInsensitiveContains(needle)
                    || $0.bundleID.localizedCaseInsensitiveContains(needle)
                    || $0.path.localizedCaseInsensitiveContains(needle)
            }
        }
        switch sort {
        case .size:
            return base.sorted {
                if $0.sizeBytes != $1.sizeBytes { return $0.sizeBytes > $1.sizeBytes }
                return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        case .name:
            return base.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
    }

    private func icon(for app: VoidUninstallApp) -> NSImage {
        if let cached = icons[app.id] { return cached }
        return NSWorkspace.shared.icon(forFile: app.path)
    }

    private var appList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                ForEach(filteredApps) { app in
                    let isOn = chosen.contains(app.id)
                    Button {
                        if isOn { chosen.remove(app.id) } else { chosen.insert(app.id) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(isOn ? Color.voidWarm : Color.voidFaint)
                            Image(nsImage: icon(for: app))
                                .resizable()
                                .interpolation(.high)
                                .frame(width: 28, height: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(Color.voidInk)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(app.bundleID.isEmpty ? app.path : "\(app.bundleID) · \(app.path)")
                                    .font(.caption2)
                                    .foregroundStyle(Color.voidMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 2) {
                                if !app.size.isEmpty {
                                    Text(app.size)
                                        .font(.caption.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Color.voidInk)
                                }
                                if app.source != "App" {
                                    Text(app.source)
                                        .font(.caption2)
                                        .foregroundStyle(Color.voidCyan)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isOn ? Color.voidWarm.opacity(0.10) : Color.white.opacity(0.04))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(app.path)
                }
            }
        }
    }

    private func load() async {
        loading = true
        loadError = nil
        guard let engine = model.engineURL else {
            loading = false
            loadError = model.engineError ?? "The Void engine was not found."
            return
        }
        do {
            let listed = try await Task.detached(priority: .userInitiated) {
                try VoidModel.fetchUninstallApps(engine: engine)
            }.value
            var loaded: [String: NSImage] = [:]
            for app in listed {
                loaded[app.id] = NSWorkspace.shared.icon(forFile: app.path)
            }
            icons = loaded
            apps = listed
            loading = false
        } catch {
            loading = false
            loadError = error.localizedDescription
        }
    }
}
