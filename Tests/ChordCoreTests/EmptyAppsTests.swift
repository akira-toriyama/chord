import Testing
@testable import ChordCore

/// An `apps` that names no app drops its row and says where. Read as "no filter", it
/// would make the row fire in every app, the reverse of what the key is for.
@Suite struct EmptyAppsTests {

    @Test func anEmptyListDropsTheBindingAndSaysWhere() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            name = "nowhere"
            input = "cmd - a"
            action-noop = true
            apps = []

            [[bindings]]
            name = "still here"
            input = "cmd - b"
            action-noop = true
            """)
        #expect(r.config.bindings.map(\.name) == ["still here"])
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.emptyApps])
        #expect(r.warnings[0].bindingName == "nowhere")
        #expect(
            r.warnings[0].message
                == "[[bindings]] 'nowhere' (config.toml:5:8): 'apps' names no app, "
                + "so the row is dropped — leave 'apps' out to match every app")
    }

    /// sill passes over an element that is not a string, and that can leave nothing.
    @Test func aListWithoutAStringDropsTheBinding() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            input = "cmd - a"
            action-noop = true
            apps = [1]
            """)
        #expect(r.config.bindings.isEmpty)
        #expect(r.droppedBindings == 1)
        #expect(Set(r.warnings.map(\.kind)) == [.fieldTypeMismatch, .emptyApps])
    }

    @Test(arguments: [
        """
        [[fallbacks]]
        input = "*"
        action-noop = true
        apps = []
        """,
        """
        [[fallbacks]]
        inputs = ["a", "b"]
        action-noop = true
        apps = []
        """,
        """
        [[remap]]
        modifiers = "ctrl"
        map = { b = "left", f = "right" }
        apps = []
        """
    ])
    func everyRowThatTakesAppsIsDroppedWithOneReport(_ text: String) throws {
        let r = try Config.parse(text)
        #expect(r.config.bindings.isEmpty && r.config.fallbacks.isEmpty)
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.emptyApps])
        #expect(r.warnings.first?.source?.line == 4)
    }

    @Test func aSequenceLosesOnlyTheChildThatNamesNoApp() throws {
        let r = try Config.parse(
            """
            [[sequence]]
            name = "leader"
            prefix = "cmd - g"
            timeout-ms = 600

            [[sequence.bindings]]
            name = "nowhere"
            input = "a"
            action-noop = true
            apps = []

            [[sequence.bindings]]
            name = "still here"
            input = "b"
            action-noop = true
            """)
        #expect(r.config.bindings.map(\.name) == ["leader [enter]", "still here"])
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.emptyApps])
    }

    @Test(arguments: ["", #"apps = ["*"]"#])
    func aBindingWithoutAFilterMatchesEveryApp(_ apps: String) throws {
        let r = try Config.parse(
            """
            [[bindings]]
            input = "cmd - a"
            action-noop = true
            \(apps)
            """)
        #expect(r.warnings.isEmpty)
        #expect(r.config.bindings.map(\.apps) == [nil])
    }
}
