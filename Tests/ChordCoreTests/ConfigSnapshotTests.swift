import Foundation
import Testing
@testable import ChordCore

/// What chord reads out of a few whole files, written down beside them in
/// `Tests/Fixtures/ConfigSnapshots`: the loaded config, value by value, and
/// everything reported about the file. A change to how config.toml is read
/// shows up in a pull request as a change to those `.txt` files.
///
/// After an intended change, write them again and read the difference:
/// `CHORD_WRITE_SNAPSHOTS=1 swift test --filter ConfigSnapshotTests`.
// bite-exempt: it records what main already reads, so it passes before the change too
@Suite struct ConfigSnapshotTests {
    private static let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // Tests/ChordCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // <repo root>
    private static let snapshots = repo.appendingPathComponent("Tests/Fixtures/ConfigSnapshots")

    // bite-exempt: it records what main already reads, so it passes before the change too
    @Test(arguments: ["template", "every-key", "out-of-range", "wrong-types", "broken-structure"])
    func readsAsWrittenDown(_ name: String) throws {
        let file =
            name == "template"
            ? Self.repo.appendingPathComponent("config.toml")
            : Self.snapshots.appendingPathComponent("\(name).toml")
        let result = try Config.parse(String(contentsOf: file, encoding: .utf8))
        let actual = describe(result)
        let snapshot = Self.snapshots.appendingPathComponent("\(name).txt")
        if ProcessInfo.processInfo.environment["CHORD_WRITE_SNAPSHOTS"] != nil {
            try actual.write(to: snapshot, atomically: true, encoding: .utf8)
        }
        let expected = try String(contentsOf: snapshot, encoding: .utf8)
        let difference = actual.split(separator: "\n", omittingEmptySubsequences: false)
            .difference(from: expected.split(separator: "\n", omittingEmptySubsequences: false))
        #expect(
            difference.isEmpty,
            "\(name).txt (- written down, + read now):\n\(lines(difference))")
    }

    /// The reports come first, in the order of the file, because the order in
    /// which chord finds them is not part of what it promises. A dictionary has
    /// no order at all, so the alias tables are printed by name.
    private func describe(_ result: Config.ParseResult) -> String {
        let reports = result.warnings
            .map { warning in
                let line = warning.source?.line ?? 0
                let column = warning.source?.column ?? 0
                let binding = warning.bindingName.map { " <\($0)>" } ?? ""
                return (
                    line, column,
                    "\(line):\(column) \(warning.kind.rawValue)\(binding) \(warning.message)"
                )
            }
            .sorted { $0 < $1 }
            .map(\.2)
        var config = result.config
        let aliases =
            config.actionAliases.sorted { $0.key < $1.key }.map { "@\($0.key) = \($0.value)" }
            + config.inputAliases.sorted { $0.key < $1.key }.map { "$\($0.key) = \($0.value)" }
        config.actionAliases = [:]
        config.inputAliases = [:]
        var values = ""
        dump(config, to: &values)
        return (["dropped: \(result.droppedBindings)"] + reports + aliases)
            .joined(separator: "\n") + "\n" + values
    }

    private func lines(_ difference: CollectionDifference<Substring>) -> String {
        difference.map { change in
            switch change {
            case .insert(_, let line, _): "+ \(line)"
            case .remove(_, let line, _): "- \(line)"
            }
        }.joined(separator: "\n")
    }
}
