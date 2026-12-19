// swift-tools-version:6.0
import PackageDescription

/*
  Void is split in two halves:

    - the engine: the shell libraries in lib/, the void entrypoint and the Go
      helpers in cmd/ (a fork of Mole). It does the actual cleaning, disk
      analysis and monitoring.
    - the app: Sources/Void, a SwiftUI front end that runs the engine and
      shows its output behind a Liquid Glass interface.

  Swift 5 language mode is deliberate: Process, Pipe and the AppKit types used
  by the app are not Sendable, so Swift 6 strict concurrency would only force
  unsafe workarounds around them. All UI state stays on the main actor.
*/
let package = Package(
    name: "Void",
    platforms: [.macOS("15.4")],
    targets: [
        .executableTarget(
            name: "Void",
            path: "Sources/Void",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
