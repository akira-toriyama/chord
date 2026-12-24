import AppKit
import ChordAdapterMacOS
import ChordCore
import CLIKit
import DaemonKit
import Foundation

/// `@main enum ChordApp` (not a top-level `main.swift`) — keeps
/// `@testable import ChordApp` working for the Swift Testing target
/// (CLIDispatchTests' CLI coverage). Same trap wand / facet /
/// ws-tabs documented.
@main
enum ChordApp {
    @MainActor
    static func main() {
        // Bare `chord` runs the daemon. Every other argv is a yabai-style
        // `chord <domain> --<verb> [--modifier …]` command resolved against
        // `grammar`; `CLIKit.finish` writes its outcome and exits — the one
        // exit site of the CLI.
        let argv = Array(CommandLine.arguments.dropFirst())
        if let outcome = CLIKit.dispatch(argv, grammar) { CLIKit.finish(outcome) }
        runServer()
    }

    /// chord's whole command line, declared once (sill CLIKit). How argv
    /// resolves, which handler runs, `--help` (whole and per domain), the
    /// usage errors and the EXIT CODES table are all derived from this one
    /// table; chord keeps only the vocabulary, the summaries, what a value
    /// means (`--limit`), and each handler. Adding a flag means adding it
    /// here — never an `if argv.contains(...)` in `main`.
    static let grammar = CLIKit.Grammar(
        tool: "chord", version: version,
        summary: "global keyboard + mouse hotkey daemon for macOS",
        bare: "run the daemon",
        domains: [
            CLIKit.Domain(
                "config", "settings (standalone, no daemon required)",
                verbs: [
                    CLIKit.Verb(
                        "--validate", "parse config.toml; exit 0 when it is clean",
                        modifiers: ["--strict", "--json"], run: validate),
                    CLIKit.Verb(
                        "--show", "the parsed config, human-readable",
                        modifiers: ["--json", "--include-dropped"], run: show),
                    CLIKit.Verb(
                        "--doctor", "health report: Accessibility / config / daemon",
                        modifiers: ["--json"], run: doctor),
                    CLIKit.Verb(
                        "--emit-schema", "config.toml JSON Schema for editors (Draft-07)",
                        run: emitSchema),
                    CLIKit.Verb(
                        "--observe",
                        "stream pressed keycodes / mouse / modifier sides live\n"
                            + "(discovery; nothing is consumed; Ctrl-C to stop)",
                        run: observe)
                ],
                modifiers: [
                    CLIKit.Modifier("--strict", "warnings and dropped bindings fail with exit 1"),
                    CLIKit.Modifier("--json", "machine-readable JSON on stdout"),
                    CLIKit.Modifier("--include-dropped", "also list dropped bindings")
                ]),
            CLIKit.Domain(
                "daemon", "lifecycle (a control verb with no daemon running exits 3)",
                verbs: [
                    CLIKit.Verb(
                        "--reload", "tell the running daemon to reload config",
                        modifiers: ["--dry-run"], needsDaemon: true, run: reload),
                    CLIKit.Verb(
                        "--show", "print the last status line", needsDaemon: true, run: showStatus),
                    CLIKit.Verb(
                        "--quit", "tell the running daemon to exit", needsDaemon: true, run: quit),
                    CLIKit.Verb(
                        "--pause", "suspend all bindings (passthrough mode)", needsDaemon: true,
                        run: pause),
                    CLIKit.Verb("--resume", "re-enable bindings", needsDaemon: true, run: resume),
                    CLIKit.Verb(
                        "--toggle", "flip paused ↔ resumed (handy as a hotkey)", needsDaemon: true,
                        run: toggle),
                    CLIKit.Verb(
                        "--watch",
                        "live per-event trace (subscribes via\n/tmp/chord-watch.log; Ctrl-C to exit)",
                        run: watch),
                    CLIKit.Verb(
                        "--resign",
                        "re-sign Chord.app with chord-dev + restart\n"
                            + "(run once after `brew install` / upgrade)",
                        run: resign)
                ],
                modifiers: [
                    CLIKit.Modifier(
                        "--dry-run", "preview what --reload would change (no daemon needed)")
                ]),
            CLIKit.Domain(
                "query", "read live daemon state as JSON (no daemon running exits 3)",
                verbs: [
                    CLIKit.Verb(
                        "--status", "paused / ax-granted / uptime / config-loaded-at",
                        needsDaemon: true, run: query),
                    CLIKit.Verb(
                        "--vars", "current state-variable values", needsDaemon: true, run: query),
                    CLIKit.Verb(
                        "--loaded-bindings", "bindings / fallbacks / alias counts",
                        needsDaemon: true, run: query),
                    CLIKit.Verb(
                        "--recent-fires", "recently fired bindings (newest first)",
                        modifiers: ["--limit"], needsDaemon: true, run: query)
                ],
                modifiers: [
                    CLIKit.Modifier("--limit", .takes("N"), "cap to the N most recent")
                ])
        ],
        exitCodes: [
            1: "the command failed (stderr says why): config.toml is invalid or\n"
                + "unreadable, --validate --strict found warnings / drops, a\n"
                + "--doctor check failed, --observe / --watch / --resign could not\n"
                + "run, or the running daemon did not answer a query"
        ],
        footer: """
            ENVIRONMENT
              CHORD_DEBUG    set (any value) to log debug lines and mirror
                             /tmp/chord.log to stderr

            CONFIG
              \(ChordConfig.path)
              See https://github.com/akira-toriyama/chord
            """)

    /// The version that package.sh and the Homebrew formula stamp into
    /// Chord.app and link into the binary. Started through Homebrew's
    /// `bin/chord` symlink, chord does not find Chord.app, and `Bundle.main`
    /// reads the plist in the binary. A plain `swift build` links no plist, so
    /// its binary says it is a development build instead of a stale number.
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "(development build)"
    }

    // MARK: - config domain (standalone — no daemon contact)

    @MainActor
    private static func validate(_ inv: CLIKit.Invocation) -> CLIKit.Outcome {
        .code(runValidate(strict: inv.has("--strict"), json: inv.has("--json")))
    }

    @MainActor
    private static func show(_ inv: CLIKit.Invocation) -> CLIKit.Outcome {
        .code(runList(json: inv.has("--json"), includeDropped: inv.has("--include-dropped")))
    }

    @MainActor
    private static func doctor(_ inv: CLIKit.Invocation) -> CLIKit.Outcome {
        doctorReport().outcome(json: inv.has("--json"))
    }

    /// `chord config --emit-schema` — print the config.toml INPUT JSON Schema
    /// (Draft-07) for taplo editor completion. Generated from
    /// `ChordConfigSchema`, the declaration that also reads the file. No daemon
    /// contact, no config read. DISTINCT from `config --show --json`, which
    /// emits the chord.bindings.v4 parse-OUTPUT wire format.
    /// Regenerate the committed copy: `chord config --emit-schema > config.schema.json`.
    @MainActor
    private static func emitSchema(_: CLIKit.Invocation) -> CLIKit.Outcome {
        CLIKit.Outcome(exitCode: CLIKit.ExitCode.ok, stdout: ChordConfigSchema.jsonSchema)
    }

    @MainActor
    private static func observe(_: CLIKit.Invocation) -> CLIKit.Outcome {
        .code(ObserveCommand.run())
    }

    // MARK: - daemon domain (lifecycle)

    /// The control verbs: each checks that a daemon holds the lock (exit 3
    /// with the family's message when none does), posts its command over
    /// the link and exits 0 with no output. A post is fire-and-forget; the
    /// daemon's status line (`daemon --show`) says what it did.
    @MainActor
    private static func reload(_ inv: CLIKit.Invocation) -> CLIKit.Outcome {
        if inv.has("--dry-run") { return .code(runReloadDryRun()) }
        return link.send(ControlCommand.reload.rawValue)
    }

    @MainActor
    private static func quit(_: CLIKit.Invocation) -> CLIKit.Outcome {
        link.send(ControlCommand.quit.rawValue)
    }

    @MainActor
    private static func pause(_: CLIKit.Invocation) -> CLIKit.Outcome {
        link.send(ControlCommand.pause.rawValue)
    }

    @MainActor
    private static func resume(_: CLIKit.Invocation) -> CLIKit.Outcome {
        link.send(ControlCommand.resume.rawValue)
    }

    /// `daemon --toggle` reads the running daemon's status line and posts
    /// the opposite of what it says, then names the state it asked for
    /// (`chord: paused` / `chord: resumed`) — a hotkey script's only way to
    /// learn which way it flipped. The daemon (`Control.writeStatus`) always
    /// prefixes an ISO8601 timestamp + tab and the paused payload is
    /// "paused bindings=N", so a `"\tpaused "` substring is the only signal
    /// of paused state — `--resume` and `fired …` both overwrite the line.
    @MainActor
    private static func toggle(_: CLIKit.Invocation) -> CLIKit.Outcome {
        if let refused = link.requireRunning() { return refused }
        let isPaused = (link.readStatus() ?? "").contains("\tpaused ")
        let command: ControlCommand = isPaused ? .resume : .pause
        link.post(command.rawValue)
        return .ok("chord: \(isPaused ? "resumed" : "paused")")
    }

    /// `daemon --show` writes the running daemon's last status line
    /// verbatim. With no daemon it is exit 3: the file outlives the daemon
    /// and would describe a dead one.
    @MainActor
    private static func showStatus(_: CLIKit.Invocation) -> CLIKit.Outcome {
        link.showStatus()
    }

    @MainActor
    private static func watch(_: CLIKit.Invocation) -> CLIKit.Outcome {
        .code(runWatch())
    }

    /// The identity is `SIGNING_CN` in app.vars, and the other agent is the
    /// one that scripts/install-launchagent.sh installs.
    @MainActor
    private static func resign(_: CLIKit.Invocation) -> CLIKit.Outcome {
        link.resign(
            bundle: "Chord.app", identity: "chord-dev", otherAgents: ["com.chord.chord"])
    }

    // MARK: - query domain (read-only, over the AF_UNIX query socket)

    /// `query` domain — read-only live state over the AF_UNIX
    /// request/response socket. The verb stem IS the wire endpoint
    /// (`--vars` → `vars`), so CLI and protocol can't drift. Output is
    /// the daemon's JSON reply verbatim (chord.query.v1); exit 3 when no
    /// daemon holds the lock, exit 1 when the running daemon does not
    /// answer on the socket. DISTINCT from `daemon --show` (the one-line
    /// status file) and `config --show --json` (the parsed-config
    /// OUTPUT) — this is daemon runtime state.
    @MainActor
    private static func query(_ inv: CLIKit.Invocation) -> CLIKit.Outcome {
        guard let endpoint = QuerySchema.Endpoint(rawValue: String(inv.verb.dropFirst(2))) else {
            preconditionFailure("chord: query verb \(inv.verb) names no QuerySchema endpoint")
        }
        // CLIKit takes `--limit`'s value verbatim (a `-3` is a value, not a
        // flag) and only where `--recent-fires` is the verb; what the value
        // means is chord's to check.
        var limit: Int? = nil
        if let raw = inv.value("--limit") {
            guard let n = Int(raw), n > 0 else {
                return .fail(
                    CLIKit.ExitCode.usage,
                    "chord: --limit needs a positive integer, got '\(raw)'. "
                        + "See `chord query --help`.")
            }
            limit = n
        }
        if let refused = link.requireRunning() { return refused }
        guard let reply = Control.query(QuerySchema.Request(endpoint: endpoint, limit: limit))
        else {
            return .fail(
                1, "chord: the daemon is running but did not answer on \(QuerySchema.socketPath)")
        }
        // The daemon's reply already ends with a newline.
        return CLIKit.Outcome(exitCode: CLIKit.ExitCode.ok, stdout: reply)
    }

    // MARK: - daemon boot
    //
    // Unlike the CLI handlers above this is the long-running path;
    // exit() inside runServer is reserved for startup-fatal conditions
    // (another daemon holds the lock, no Accessibility grant, Controller
    // refuses to start) and is
    // intentionally NOT routed through CLIKit.finish — there is no caller
    // to test, and a real app.run() never returns anyway.

    @MainActor
    private static func runServer() {
        // Become THE daemon before anything a second one would fight over
        // (the event taps, the query socket, the status file): hold
        // /tmp/chord.lock for the life of the process (sill DaemonKit).
        // While another chord daemon holds it, this one exits 1 and says
        // which pid has it.
        do {
            try link.claim(trace: { log.line("daemon-link: \($0)") })
        } catch {
            log.line("chord: \(error) — exiting")
            fputs("chord: \(error)\n", stderr)
            exit(1)
        }

        // Only completion in the editor depends on it.
        do {
            if try ChordConfigSchema.install() { log.line("config-schema: written") }
        } catch {
            log.line("config-schema: not written: \(error.localizedDescription)")
        }

        if !Permissions.isAccessibilityTrusted() {
            log.line("startup: accessibility not granted — prompting")
            _ = Permissions.promptForAccessibility()
            fputs(
                "chord: needs Accessibility access. Grant chord in "
                    + "System Settings → Privacy & Security → Accessibility, " + "then relaunch.\n",
                stderr)
            exit(1)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)  // LSUIElement runtime form

        let controller = Controller()
        do {
            try controller.start()
        } catch {
            fputs("chord: failed to start — \(error)\n", stderr)
            exit(1)
        }

        log.line("ready")
        app.run()
    }

    /// `config --validate` parses `~/.config/chord/config.toml` and prints
    /// a per-config summary.
    ///
    /// Exit codes:
    ///   0 — clean, or (without `--strict`) only warnings / drops
    ///   1 — the config is invalid: `--strict` tripped (at least one
    ///       warning OR drop), or config.toml cannot be read or parsed
    ///
    /// Without `--strict` chord stays "lenient by default" (drops a
    /// bad binding, keeps the rest) — same posture as wand / facet.
    /// Add `--strict` in CI to make a typo fail the pipeline.
    static func runValidate(
        strict: Bool, json: Bool, path: String = ChordConfig.path
    ) -> Int32 {
        do {
            let res = try Config.load(path: path)
            if json {
                // JSON mode: emit document with `validation` block
                // on stdout, no stderr noise (the JSON has all the
                // info a CI consumer needs). Exit code unchanged.
                let doc = BindingsSchema.makeDocument(
                    from: res, validationStrict: strict)
                let data = try BindingsSchema.encodeJSON(doc)
                if let s = String(data: data, encoding: .utf8) {
                    print(s)
                }
                return doc.validation?.ok == true ? 0 : 1
            }
            for w in res.warnings { print("warning: \(w.message)") }
            let undef = res.warnings.lazy
                .filter { $0.kind == .undefinedActionAlias }
                .count
            print(
                "parsed: \(res.config.bindings.count) bindings, "
                    + "\(res.config.fallbacks.count) fallbacks, "
                    + "\(res.config.actionAliases.count) action-aliases; "
                    + "dropped: \(res.droppedBindings), " + "undefined-action-aliases: \(undef), "
                    + "warnings: \(res.warnings.count)")
            if strict && (res.warnings.count > 0 || res.droppedBindings > 0) {
                fputs(
                    "chord: --strict: \(res.warnings.count) warnings, "
                        + "\(res.droppedBindings) dropped — failing.\n", stderr)
                return 1
            }
            return res.droppedBindings == 0 ? 0 : (strict ? 1 : 0)
        } catch {
            if json {
                // Still emit something parseable so CI consumers
                // don't choke on empty stdout. Use a minimal
                // error envelope; the full schema-validation path
                // doesn't fit (we don't have a parse result).
                let err = [
                    "schema": BindingsSchema.version,
                    "error": "\(error)"
                ]
                if let data = try? JSONSerialization.data(
                    withJSONObject: err,
                    options: [.sortedKeys, .prettyPrinted]),
                    let s = String(data: data, encoding: .utf8)
                {
                    print(s)
                }
                return 1
            }
            fputs("chord: \(error)\n", stderr)
            return 1
        }
    }

    /// `chord config --show [--json] [--include-dropped]`
    ///
    /// Default is a human-readable text table. `--json` emits the
    /// `chord.bindings.v4` schema document on stdout (machine-
    /// readable). `--include-dropped` adds a `DROPPED` section to
    /// the text output or populates `dropped[]` in JSON (it's
    /// populated regardless of the flag, actually — the flag only
    /// controls text display).
    ///
    /// Exit codes:
    ///   0 — listed successfully
    ///   1 — config.toml cannot be read or parsed
    private static func runList(json: Bool, includeDropped: Bool) -> Int32 {
        do {
            let res = try Config.load()
            if json {
                let doc = BindingsSchema.makeDocument(from: res)
                let data = try BindingsSchema.encodeJSON(doc)
                if let s = String(data: data, encoding: .utf8) {
                    print(s)
                }
            } else {
                printListText(res, includeDropped: includeDropped)
            }
            return 0
        } catch {
            fputs("chord: \(error)\n", stderr)
            return 1
        }
    }

    /// Plain-text rendering of the parse result. Same information
    /// as `config --show --json`, formatted for a human terminal.
    private static func printListText(
        _ res: Config.ParseResult,
        includeDropped: Bool
    ) {
        if let p = res.sourcePath { print("source: \(p)") }
        print("options:")
        print("  passthrough_unmatched: \(res.config.options.passthroughUnmatched)")
        print("  exclude_apps: \(res.config.options.excludeApps)")
        if !res.config.actionAliases.isEmpty {
            print("action-aliases (\(res.config.actionAliases.count)):")
            for k in res.config.actionAliases.keys.sorted() {
                print("  @\(k) → \(res.config.actionAliases[k] ?? "")")
            }
        }
        if let battery = res.config.battery {
            print("battery:")
            print("  threshold: \(battery.threshold)%")
            print("  action-shell: \(battery.actionShell)")
        }
        printBindingSection("bindings", rows: res.config.bindings)
        if !res.config.fallbacks.isEmpty {
            printBindingSection("fallbacks", rows: res.config.fallbacks)
        }
        if includeDropped && !res.warnings.isEmpty {
            print("dropped / warnings (\(res.warnings.count)):")
            for w in res.warnings {
                let lineTag =
                    w.source.map {
                        ":\($0.line)" + ($0.column.map { ":\($0)" } ?? "")
                    } ?? ""
                print("  [\(w.kind.rawValue)\(lineTag)] \(w.message)")
            }
        }
    }

    private static func printBindingSection(
        _ label: String,
        rows: [Binding]
    ) {
        print("\(label) (\(rows.count)):")
        for b in rows {
            let lineTag = b.sourceLine.map { ":L\($0)" } ?? ""
            let appsTag = b.apps.map { " apps=\($0)" } ?? ""
            let actionDesc: String
            switch b.action {
            case .keys: actionDesc = "keys → \(b.actionRaw ?? "")"
            case .shell:
                let aliasTag = b.aliasName.map { " (alias @\($0))" } ?? ""
                actionDesc = "shell → \(b.actionRaw ?? "")\(aliasTag)"
            case .noop: actionDesc = "noop"
            case .setVariable(let n, let v):
                actionDesc = "set-variable → \(n)=\(v)"
            case .toggleVariable(let n):
                actionDesc = "toggle-variable → \(n)"
            case .dragScroll(let spec):
                actionDesc =
                    "drag-scroll → speed=\(spec.speed) axis=\(spec.axis.rawValue)"
                    + (spec.invert ? " inverted" : "")
            }
            print("  \(b.name)\(lineTag)")
            print("    input:  \(b.inputRaw)")
            print("    action: \(actionDesc)\(appsTag)")
            for extra in b.extraDownActions {
                if case .keys(let mods, let code) = extra {
                    print("    + keys: \(describeKeys(mods, code))")
                }
            }
        }
    }

    /// Human-readable form of a chained `.keys` action for `config --show`
    /// text. Collapses L/R sides to the logical modifier — the plain
    /// output is for humans; the JSON wire form carries the exact bits.
    private static func describeKeys(
        _ mods: Modifiers,
        _ code: UInt16
    ) -> String {
        var parts: [String] = []
        if mods.contains(.cmd) || mods.contains(.lcmd)
            || mods.contains(.rcmd)
        {
            parts.append("cmd")
        }
        if mods.contains(.opt) || mods.contains(.lopt)
            || mods.contains(.ropt)
        {
            parts.append("opt")
        }
        if mods.contains(.ctrl) || mods.contains(.lctrl)
            || mods.contains(.rctrl)
        {
            parts.append("ctrl")
        }
        if mods.contains(.shift) || mods.contains(.lshift)
            || mods.contains(.rshift)
        {
            parts.append("shift")
        }
        if mods.contains(.fn) { parts.append("fn") }
        let key = KeyCodes.name(forCode: code)
        return parts.isEmpty
            ? key
            : parts.joined(separator: " + ") + " - " + key
    }

    /// `chord daemon --watch` — live per-event trace (chord 0.9.0+).
    /// Truncates `/tmp/chord-watch.log` (= "subscribe" signal) and
    /// then `tail -F`s it to stderr. The running daemon emits one
    /// line per event while the file exists. Exit on Ctrl-C; the
    /// file is left behind so a subsequent `chord daemon --watch` keeps
    /// receiving lines. To stop the daemon from writing, the user
    /// can `rm /tmp/chord-watch.log`.
    ///
    /// Exit codes:
    ///   0 — clean exit (Ctrl-C, tail terminated)
    ///   1 — couldn't spawn `tail` / filesystem error
    private static func runWatch() -> Int32 {
        let path = WatchLog.path
        // Truncate / create the file. Daemon checks existence on each
        // event; presence is enough to enable per-event logging.
        guard FileManager.default.createFile(atPath: path, contents: nil)
        else {
            fputs("chord: daemon --watch: cannot create \(path)\n", stderr)
            return 1
        }
        fputs(
            "chord: daemon --watch — tailing \(path) (Ctrl-C to exit; "
                + "rm the file to silence the daemon)\n", stderr)
        let tail = Process()
        tail.executableURL = URL(fileURLWithPath: "/usr/bin/tail")
        // `-F` follows by name (handles truncate / rotate), `-n0`
        // suppresses the historical lines so the watch starts from
        // the moment the user invoked it.
        tail.arguments = ["-F", "-n", "0", path]
        tail.standardOutput = FileHandle.standardError
        tail.standardError = FileHandle.standardError
        do {
            try tail.run()
            tail.waitUntilExit()
        } catch {
            fputs("chord: daemon --watch: failed to spawn tail — \(error)\n", stderr)
            return 1
        }
        return 0
    }

    /// `config --doctor` — the health report, in the family's one layout and
    /// JSON shape (sill CLIKit `DoctorReport`). Exit 1 only when a verdict
    /// fails: Accessibility is missing, config.toml does not load, or a
    /// binding was dropped. Input Monitoring, the config file's presence and
    /// the daemon's liveness are facts (`·`) that never fail the report:
    /// Input Monitoring is needed only by v-key bindings and `[battery]`, a
    /// missing config is a valid empty daemon, and doctor also runs where no
    /// daemon is expected (CI, a fresh install).
    @MainActor
    static func doctorReport() -> CLIKit.DoctorReport {
        var checks: [CLIKit.DoctorReport.Check] = []

        let ax = Permissions.isAccessibilityTrusted()
        checks.append(
            .verdict(
                ax, "Accessibility",
                ax
                    ? "granted"
                    : "not granted — grant chord in System Settings → "
                        + "Privacy & Security → Accessibility"))

        let im = Permissions.isInputMonitoringTrusted()
        checks.append(
            .info(
                "Input Monitoring",
                im ? "granted" : "not granted (only needed for v-key bindings and [battery])"))

        let path = ChordConfig.path
        let present = FileManager.default.fileExists(atPath: path)
        checks.append(
            .info(
                "Config",
                present ? path : "\(path) — missing (curl the template, see the README)"))

        do {
            let res = try Config.load()
            var detail =
                "\(res.config.bindings.count) loaded, "
                + "\(res.config.fallbacks.count) fallbacks, "
                + "\(res.config.actionAliases.count) action-aliases, "
                + "\(res.droppedBindings) dropped"
            if res.droppedBindings > 0 {
                detail += "\n`chord config --validate` says why"
            } else if present && res.config.bindings.isEmpty && res.config.fallbacks.isEmpty {
                // The shipped template is all-commented by design — a brand-new
                // install would otherwise look broken. Name the next step.
                detail +=
                    "\nno active bindings: the shipped template is all-commented —"
                    + "\nuncomment patterns, then `chord daemon --reload`"
            }
            checks.append(.verdict(res.droppedBindings == 0, "Bindings", detail))
        } catch {
            checks.append(.verdict(false, "Bindings", "config.toml does not load: \(error)"))
        }

        // Liveness is the lock the daemon holds (sill DaemonKit): running
        // (with its pid) or not is a fact; a lock file that cannot be read
        // fails the report.
        checks.append(link.doctorCheck())

        return CLIKit.DoctorReport("chord doctor", checks)
    }
}
