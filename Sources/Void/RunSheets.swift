import SwiftUI

/*
  Sheets for live runs.

  RunConfirmSheet is the one place the app asks before it changes anything.
  It repeats what the engine will do, and offers an optional password field:
  a non-empty password starts a sudo session so admin steps can run without
  another prompt. A blank password runs the same tool without admin steps.

  UninstallPickerSheet lists the installed apps from the engine's read-only
  JSON output, so apps can be uninstalled here without a terminal picker.
*/

struct RunConfirmSheet: View {
    @ObservedObject var model: VoidModel
    let pending: VoidPendingRun
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var errorText: String?
    @State private var busy = false
    @FocusState private var passwordFocused: Bool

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

            VStack(alignment: .leading, spacing: 6) {
                Text("Admin access (optional)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.voidMuted)
                SecureField("Mac password", text: $password)
                    .textFieldStyle(.roundedBorder)
                    .focused($passwordFocused)
                    .disabled(busy)
                    .onSubmit { submit() }
                Text("Some steps need administrator rights. Enter your Mac password to include them. It goes only to sudo and is never stored. Leave it blank to run without admin steps.")
                    .font(.caption)
                    .foregroundStyle(Color.voidMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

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
        .frame(width: 480)
        .background(VoidBackdrop())
        .preferredColorScheme(.dark)
        .onAppear { passwordFocused = true }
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
    @State private var loading = true
    @State private var loadError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Choose apps to uninstall")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(Color.voidInk)
                    Text(model.dryRun
                         ? "Dry run is on: the selected apps are only previewed in the console."
                         : "Selected apps and their leftovers go to the Trash after you confirm.")
                        .font(.caption)
                        .foregroundStyle(Color.voidMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Button("Close") { dismiss() }
                    .buttonStyle(SoftButtonStyle())
            }

            TextField("Search apps", text: $query)
                .textFieldStyle(.roundedBorder)
                .disabled(loading || loadError != nil)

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
                Text("\(chosen.count) selected")
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.voidMuted)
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
        .frame(width: 580, height: 580)
        .background(VoidBackdrop())
        .preferredColorScheme(.dark)
        .task { await load() }
    }

    private var filteredApps: [VoidUninstallApp] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return apps }
        return apps.filter {
            $0.name.localizedCaseInsensitiveContains(needle)
                || $0.bundleID.localizedCaseInsensitiveContains(needle)
                || $0.path.localizedCaseInsensitiveContains(needle)
        }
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
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.name)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(Color.voidInk)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(app.path)
                                    .font(.caption2)
                                    .foregroundStyle(Color.voidMuted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            VStack(alignment: .trailing, spacing: 2) {
                                if !app.size.isEmpty {
                                    Text(app.size)
                                        .font(.caption)
                                        .monospacedDigit()
                                        .foregroundStyle(Color.voidMuted)
                                }
                                if app.source != "App" {
                                    Text(app.source)
                                        .font(.caption2)
                                        .foregroundStyle(Color.voidFaint)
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
            apps = listed
            loading = false
        } catch {
            loading = false
            loadError = error.localizedDescription
        }
    }
}
