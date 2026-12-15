import CLIKit
import Foundation
import Testing
@testable import ChordApp
@testable import ChordCore

// Free helpers. The `.disabled(if:)` traits below evaluate their condition
// without a suite instance, so the checks must live outside the type.
private func daemonStatusFileExists() -> Bool {
    FileManager.default.fileExists(atPath: Control.statusPath)
}
private func querySocketExists() -> Bool {
    FileManager.default.fileExists(atPath: QuerySchema.socketPath)
}

/// chord's command line through sill CLIKit: `ChordApp.grammar` resolved and
/// dispatched exactly as `main` does (`CLIKit.dispatch`), minus the one exit
/// site (`CLIKit.finish`). Every test here is data in / data out — no child
/// process, no exit. The rules themselves (one verb per domain, modifier
/// applicability, duplicate flags, hints, help layout) are pinned in sill's
/// own CLIKitTests; what is pinned here is chord's table and handlers.
@Suite @MainActor struct CLIDispatchTests {

    private func run(_ argv: [String]) -> CLIKit.Outcome? {
        CLIKit.dispatch(argv, ChordApp.grammar)
    }

    // MARK: - every route resolves (the table itself)

    /// Every verb of every domain resolves to itself, and every modifier a
    /// verb lists is accepted with it (with a value where its arity takes
    /// one). Building the grammar also runs CLIKit's consistency check,
    /// which crashes on a contradictory table.
    @Test func everyVerbAndModifierResolves() throws {
        let expected: [String: [String: [String]]] = [
            "config": [
                "--validate": ["--strict", "--json"],
                "--show": ["--json", "--include-dropped"],
                "--doctor": ["--json"],
                "--emit-schema": [],
                "--observe": []
            ],
            "daemon": [
                "--reload": ["--dry-run"],
                "--show": [], "--quit": [], "--pause": [], "--resume": [],
                "--toggle": [], "--watch": [], "--resign": []
            ],
            "query": [
                "--status": [], "--vars": [], "--loaded-bindings": [],
                "--recent-fires": ["--limit"]
            ]
        ]
        #expect(ChordApp.grammar.domains.map(\.name) == ["config", "daemon", "query"])
        for domain in ChordApp.grammar.domains {
            let verbs = try #require(expected[domain.name])
            #expect(Set(domain.verbs.map(\.flag)) == Set(verbs.keys), "\(domain.name)")
            for verb in domain.verbs {
                #expect(verb.modifiers == verbs[verb.flag], "\(domain.name) \(verb.flag)")
                var argv = [domain.name, verb.flag]
                for m in verb.modifiers {
                    argv.append(m)
                    if m == "--limit" { argv.append("5") }
                }
                let resolved = CLIKit.resolve(argv, ChordApp.grammar)
                guard case .success(.run(let inv)) = resolved else {
                    Issue.record("\(argv) did not resolve: \(resolved)")
                    continue
                }
                #expect(inv.domain == domain.name)
                #expect(inv.verb == verb.flag)
            }
        }
    }

    @Test func limitTakesItsValueVerbatim() {
        // A `-`-leading value after `--limit` is a value, not a flag (rule 7).
        let resolved = CLIKit.resolve(
            ["query", "--recent-fires", "--limit", "-3"], ChordApp.grammar)
        guard case .success(.run(let inv)) = resolved else {
            Issue.record("did not resolve: \(resolved)")
            return
        }
        #expect(inv.value("--limit") == "-3")
    }

    // MARK: - top level

    @Test func versionReportsCurrentString() {
        let out = run(["--version"])
        #expect(out?.exitCode == 0)
        #expect(out?.stdout == "chord \(ChordVersion.current)\n")
        #expect(out?.stderr == "")
        #expect(run(["-V"]) == out)
    }

    @Test func helpListsEveryDomainAndTheExitCodes() throws {
        let out = try #require(run(["--help"]))
        #expect(out.exitCode == 0)
        #expect(run(["-h"]) == out)
        let help = out.stdout
        #expect(help.hasPrefix("chord — global keyboard + mouse hotkey daemon for macOS\n"))
        for line in [
            "chord config --validate", "--strict", "chord config --doctor",
            "chord daemon --reload", "--dry-run", "chord query --recent-fires",
            "--limit N", "EXIT CODES", "CHORD_DEBUG", ChordConfig.path
        ] {
            #expect(help.contains(line), "help lacks \(line)")
        }
        // The migration notes of the flat-flag era are gone.
        #expect(!help.contains("was --"))
    }

    @Test func domainHelpIsHelpNotAUsageError() throws {
        let out = try #require(run(["config", "--help"]))
        #expect(out.exitCode == 0)
        #expect(out.stdout.hasPrefix("chord config — settings"))
        #expect(!out.stdout.contains("chord daemon --reload"))
        #expect(run(["query", "-h"])?.stdout.hasPrefix("chord query — ") == true)
    }

    /// Bare `chord` (no argv) is the server-mode signal: `dispatch` returns
    /// nil so `main` falls through to `runServer()`.
    @Test func bareArgvReturnsNilForServerMode() {
        #expect(run([]) == nil)
    }

    // MARK: - usage errors (exit 2, one `chord: …` line on stderr)

    @Test func flagBeforeDomainNamesItsHome() {
        let out = run(["--validate"])
        #expect(out?.exitCode == 2)
        #expect(
            out?.stderr
                == "chord: '--validate' needs a domain before it: "
                + "`chord config --validate`. See `chord --help`.\n")
        // `--show` lives in two domains; both are named.
        let show = run(["--show"])?.stderr ?? ""
        #expect(show.contains("`chord config --show` or `chord daemon --show`"))
    }

    @Test func bareModifierFlagRejected() {
        #expect(run(["--strict"])?.exitCode == 2)
        #expect(run(["--json"])?.exitCode == 2)
        #expect(run(["--bogus-flag"])?.exitCode == 2)
    }

    @Test func unknownDomainRejectedWithHint() {
        let out = run(["frobnicate"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("unknown domain 'frobnicate'") == true)
        #expect(run(["confg", "--validate"])?.stderr.contains("did you mean 'config'?") == true)
    }

    @Test func domainWithNoVerbRejected() {
        let out = run(["config"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("`chord config` needs a verb") == true)
        #expect(run(["query"])?.stderr.contains("`chord query` needs a verb") == true)
    }

    @Test func incompatibleVerbsRejected() {
        let out = run(["config", "--validate", "--doctor"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("takes one verb, got --validate --doctor") == true)
        #expect(run(["query", "--status", "--vars"])?.exitCode == 2)
    }

    @Test func duplicateFlagRejected() {
        let out = run(["daemon", "--reload", "--reload"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("'--reload' is given twice") == true)
    }

    /// `--json` is not a flag of the daemon domain at all.
    @Test func unknownModifierInDomainRejected() {
        let out = run(["daemon", "--quit", "--json"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("unknown flag '--json' for `chord daemon`") == true)
    }

    /// `--include-dropped` IS a config flag, but `--validate` does not take
    /// it: no silent no-op.
    @Test func recognisedModifierOnWrongVerbRejected() {
        let out = run(["config", "--validate", "--include-dropped"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("'--include-dropped' has no effect with --validate") == true)
        #expect(
            run(["query", "--status", "--limit", "5"])?.stderr
                .contains("'--limit' has no effect with --status") == true)
    }

    @Test func crossDomainFlagRejected() {
        let out = run(["config", "--reload"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("unknown flag '--reload'") == true)
    }

    @Test func limitWithoutValueRejected() {
        let out = run(["query", "--recent-fires", "--limit"])
        #expect(out?.exitCode == 2)
        #expect(out?.stderr.contains("'--limit' needs 1 value (N), got 0") == true)
    }

    /// What `--limit`'s value means is chord's: a non-integer or a
    /// non-positive one is a usage error, before any daemon contact.
    @Test func badLimitRejectedByTheHandler() {
        let abc = run(["query", "--recent-fires", "--limit", "abc"])
        #expect(abc?.exitCode == 2)
        #expect(
            abc?.stderr
                == "chord: --limit needs a positive integer, got 'abc'. "
                + "See `chord query --help`.\n")
        let negative = run(["query", "--recent-fires", "--limit", "-3"])
        #expect(negative?.exitCode == 2)
        #expect(negative?.stderr.contains("got '-3'") == true)
    }

    // MARK: - handlers that need no daemon

    @Test func validateAcceptsItsModifiers() {
        let out = run(["config", "--validate", "--strict", "--json"])
        #expect(out?.exitCode != 2, "--strict / --json must be honoured by config --validate")
    }

    @Test func showAcceptsItsModifiers() {
        #expect(run(["config", "--show", "--json", "--include-dropped"])?.exitCode != 2)
    }

    @Test func emitSchemaIsTheCommittedSchemaByteForByte() {
        let out = run(["config", "--emit-schema"])
        #expect(out?.exitCode == 0)
        #expect(out?.stdout == ChordConfigSchema.jsonSchema)
    }

    /// The report is the family's DoctorReport: a title, one line per check,
    /// exit 1 only when a verdict failed. Host state decides pass or fail,
    /// so only the shape is pinned.
    @Test func doctorIsADoctorReport() throws {
        let report = ChordApp.doctorReport()
        #expect(report.title == "chord doctor")
        #expect(
            report.checks.map(\.label)
                == ["Accessibility", "Input Monitoring", "Config", "Bindings", "Daemon"])
        #expect(report.checks.first { $0.label == "Input Monitoring" }?.status == .info)
        #expect(report.checks.first { $0.label == "Daemon" }?.status == .info)

        let text = try #require(run(["config", "--doctor"]))
        #expect(text.exitCode == report.exitCode)
        #expect(text.stdout.hasPrefix("chord doctor\n"))

        let json = try #require(run(["config", "--doctor", "--json"]))
        let object = try #require(
            JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        #expect(object["title"] as? String == "chord doctor")
        #expect((object["checks"] as? [Any])?.count == 5)
    }

    /// `daemon --reload --dry-run` diffs against the snapshot file with no
    /// IPC, so it never reports "no daemon".
    @Test func reloadDryRunDoesNotContactDaemon() {
        #expect(run(["daemon", "--reload", "--dry-run"])?.exitCode != 3)
    }

    // MARK: - handlers with no daemon running (exit 3)

    /// The control verbs post a `Control` notification and wait for the
    /// daemon's ack (status-file mtime). With no daemon the wait times out.
    @Test(
        .disabled(
            if: daemonStatusFileExists(),
            "host has /tmp/chord.status — assume daemon may be live"))
    func quitWithoutDaemonReportsNoDaemonRunning() {
        let out = run(["daemon", "--quit"])
        #expect(out?.exitCode == 3)
        #expect(out?.stderr == "chord: no daemon running\n")
    }

    /// `daemon --show` reports exit 3 when there is no status file.
    ///
    /// Start-clean precondition: a sibling suite that constructs a real
    /// `Controller` (e.g. ControllerSpineTests) writes `/tmp/chord.status` via
    /// `Control.writeStatus` and never removes it, so depending on parallel
    /// test ORDER this test could otherwise read that leftover and see exit 0.
    /// The `.disabled(if:)` guard already established no REAL daemon at
    /// discovery, so any status file present now is test pollution — safe to
    /// clear.
    @Test(
        .disabled(
            if: daemonStatusFileExists(),
            "host has /tmp/chord.status — would consume real status"))
    func showWithoutFileReportsExit3() {
        try? FileManager.default.removeItem(atPath: Control.statusPath)
        let out = run(["daemon", "--show"])
        #expect(out?.exitCode == 3)
        #expect(out?.stderr == "chord: no status file\n")
    }

    @Test(
        .disabled(
            if: querySocketExists(),
            "host has the query socket — a daemon may answer"))
    func queryWithoutDaemonReportsExit3() {
        let out = run(["query", "--status"])
        #expect(out?.exitCode == 3)
        #expect(out?.stderr == "chord: no daemon running\n")
        // A well-formed `--limit` gets past the handler's check: the only
        // failure left is the missing daemon, never a usage error.
        #expect(run(["query", "--recent-fires", "--limit", "10"])?.exitCode == 3)
    }
}
