// swift-tools-version:6.0
//
// chord — global keyboard + mouse hotkey daemon for macOS.
//
// Architecture is hexagonal (Ports & Adapters), mirroring wand /
// facet's three-layer split. See docs/architecture.md for the
// diagram.
//
//   ChordCore           pure logic: binding model, TOML config,
//                       event-to-binding matching, key-name lookup
//                       (incl. F13–F24). No AppKit, no CGEvent.
//
//   ChordAdapterMacOS   real-world glue: CGEventTap capture of
//                       keyboard + mouse, NSWorkspace frontmost
//                       tracking, accessibility + Input Monitoring
//                       prompts, opt-in vendor-HID v-key read
//                       (VKeyHIDSource via IOHIDManager — usage page
//                       0xFF31, gated by configDeclaresVKeys()),
//                       action dispatch (CGEvent post, shell exec).
//                       The ONLY place CGEvent / AppKit / IOKit
//                       types appear.
//
//   ChordAdapterTest    synthetic EventSource for integration tests
//                       of the matcher pipeline without real HID
//                       hardware.
//
//   ChordApp            executable: @main, CLI argv, Controller
//                       orchestration, DNC IPC for --reload /
//                       --quit.
//
// Tests live under Tests/<Module>Tests. GUI is deliberately absent
// — the app is config.toml-driven (no settings window).

import PackageDescription

let package = Package(
    name: "chord",
    // macOS-26 floor, inherited from sill. sill v2.0.0 raised its own floor to
    // 26 for the SwiftUI migration, so any consumer that steps past sill 1.x
    // adopts it too — this is that step (family policy t-tbar D2 / t-fs7p).
    // Spelled as a string because `.v26` does not exist in this toolchain's
    // PackageDescription.
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "chord", targets: ["ChordApp"]),
        .library(name: "ChordCore", targets: ["ChordCore"]),
    ],
    dependencies: [
        // swift-toml-edit — the family's one TOML implementation. sill's ConfigSchema
        // parses config.toml with it; ChordCore reads the rows out of the tree it
        // returns. sill requires it too, so its major moves together with sill's.
        .package(url: "https://github.com/akira-toriyama/swift-toml-edit.git",
                 .upToNextMajor(from: "3.0.2")),
        // sill — the shared swift-app-family library (atelier). chord draws nothing, so
        // it takes only the parts without a theme:
        //   CLIKit        the command-line grammar behind `ChordApp.grammar`
        //                 (docs/clikit.md in sill).
        //   ConfigSchema  one declaration of config.toml that decodes it, checks it and
        //                 emits its JSON Schema (docs/config-schema.md).
        //   Glob          the `*` / `?` match on bundle ids and input sources.
        //   LogKit        the process logger (`/tmp/chord.log`, CHORD_DEBUG).
        //   FileWatch     the config auto-reload watcher.
        //   DaemonKit     the daemon's link to its CLI (`ChordApp.link`): the lock, the
        //                 control post, the status file, `daemon --resign`
        //                 (docs/daemon-link.md).
        .package(url: "https://github.com/akira-toriyama/sill.git",
                 revision: "8ee7f7af0250fa6d36f38608ab143b110866ad1c"),
    ],
    targets: [
        .target(
            name: "ChordCore",
            dependencies: [
                .product(name: "Toml", package: "swift-toml-edit"),
                .product(name: "ConfigSchema", package: "sill"),
                .product(name: "Glob", package: "sill"),
                // LogKit: the family's two-level logger. ChordCore owns the
                // process-wide `log` (Logging.swift) so every layer — the
                // tap thread included — logs through one handle.
                .product(name: "LogKit", package: "sill"),
            ]),
        .target(name: "ChordAdapterMacOS", dependencies: ["ChordCore"]),
        .target(name: "ChordAdapterTest", dependencies: ["ChordCore"]),
        .executableTarget(
            name: "ChordApp",
            dependencies: [
                "ChordCore",
                "ChordAdapterMacOS",
                // CLIKit: the family's command-line grammar. chord declares
                // its vocabulary, summaries and handlers (`ChordApp.grammar`);
                // the rules — one verb per domain, modifier applicability,
                // usage errors, help, the exit — are sill's (the D4 line:
                // mechanism in sill, policy in the app).
                .product(name: "CLIKit", package: "sill"),
                // FileWatch: the config auto-reload watcher (path-following,
                // waits for a missing file, trailing debounce). The
                // Controller owns it; Core stays free of file-system sources.
                .product(name: "FileWatch", package: "sill"),
                // DaemonKit: the daemon's link to its CLI. runServer claims
                // /tmp/chord.lock, the Controller observes the control
                // commands, a client verb checks the lock before it posts.
                .product(name: "DaemonKit", package: "sill"),
            ]),
        .testTarget(
            name: "ChordCoreTests",
            dependencies: [
                "ChordCore",
                .product(name: "Toml", package: "swift-toml-edit"),
            ]),
        .testTarget(
            name: "ChordIntegrationTests",
            // ChordApp is included so CLIDispatchTests can
            // `@testable import ChordApp` and dispatch `ChordApp.grammar`
            // through CLIKit without spawning a child process. The
            // `@main enum ChordApp` shape was specifically chosen to keep
            // @testable import working (Main.swift docstring).
            dependencies: [
                "ChordCore", "ChordAdapterTest", "ChordApp",
                .product(name: "CLIKit", package: "sill"),
                .product(name: "DaemonKit", package: "sill"),
            ]),
    ]
)
