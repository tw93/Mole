import SwiftUI

/*
  Void — deep clean, uninstall, optimize, analyze disk and monitor your Mac,
  behind a Liquid Glass interface. The cleaning itself is done by the Void
  engine (the shell + Go code forked from Mole); this app is its native home.

  One window:
    - left sidebar: the tools, and a short summary of this Mac
    - right console: the selected tool, dry-run switch, run controls and the
      live output of the engine
*/
@main
struct VoidApp: App {
    @StateObject private var model = VoidModel()

    var body: some Scene {
        WindowGroup("Void") {
            RootView(model: model)
                .frame(minWidth: 980, minHeight: 640)
                .preferredColorScheme(.dark)
        }
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) { }
            CommandMenu("Run") {
                Button(model.showScan ? "Scan" : model.actionTitle) {
                    if model.showScan {
                        model.startScan()
                    } else {
                        model.run()
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.engineURL == nil)
                Button("Send to Void") { model.requestVoidBatch() }
                    .keyboardShortcut("v", modifiers: [.command, .shift])
                    .disabled(!model.hasVoidSelection || model.running)
                Button("Stop") { model.stop() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!model.running)
                Divider()
                Button("Open in Terminal") { model.openInTerminal() }
                    .keyboardShortcut("t", modifiers: [.command, .shift])
                    .disabled(model.engineURL == nil)
                Button("Clear Output") { model.clearOutput() }
                    .keyboardShortcut("k", modifiers: .command)
                    .disabled(model.running || model.output.isEmpty)
                Divider()
                ForEach(Array(VoidTool.allCases.enumerated()), id: \.element.id) { item in
                    if item.offset < 9 {
                        Button(item.element.title) { model.select(item.element) }
                            .keyboardShortcut(KeyEquivalent(Character("\(item.offset + 1)")), modifiers: .command)
                    }
                }
            }
        }
    }
}

struct RootView: View {
    @ObservedObject var model: VoidModel

    var body: some View {
        HStack(spacing: 0) {
            SidebarView(model: model)
                .frame(width: 292)
            Divider()
                .overlay(Color.white.opacity(0.10))
            if model.voidPhase == .running {
                VoidRunView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.showScan {
                ScanView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if model.voidPhase == .finished {
                VoidRunView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ConsoleView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(VoidBackdrop())
        .task { model.startup() }
        .alert("Send these items to Void?", isPresented: $model.confirmLiveClean) {
            Button("Cancel", role: .cancel) { }
            Button("Clean Now", role: .destructive) { model.startLiveClean() }
        } message: {
            Text("Void will clean the caches, logs and leftovers the engine picks for your user. A dry run shows the list first. If an admin-level cache needs access, Void asks with a native password dialog.")
        }
        .alert("Send to Void?", isPresented: $model.confirmVoidBatch) {
            Button("Cancel", role: .cancel) { }
            Button("Send Now", role: .destructive) { model.startSelectedVoidBatch() }
        } message: {
            Text(model.batchSummaryText)
        }
    }
}
