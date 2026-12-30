import Testing
@testable import ChordCore

/// An `apps` or an `input-source` that limits nothing drops its row and says where. Read
/// as "no filter", it would make the row fire everywhere, the reverse of what the key is
/// for.
@Suite struct OpenScopeTests {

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

    @Test func anEmptyInputSourceListDropsTheBindingAndSaysWhere() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            name = "nowhere"
            input = "cmd - a"
            action-noop = true
            input-source = []
            """)
        #expect(r.config.bindings.isEmpty)
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.emptyInputSource])
        #expect(r.warnings[0].bindingName == "nowhere")
        #expect(
            r.warnings[0].message
                == "[[bindings]] 'nowhere' (config.toml:5:16): 'input-source' names no input "
                + "source, so the row is dropped — leave 'input-source' out to match every "
                + "input source")
    }

    /// sill passes over an element that is not a string, and that can leave nothing.
    @Test(arguments: [
        ("apps", ConfigWarning.Kind.emptyApps), ("input-source", .emptyInputSource)
    ])
    func aListWithoutAStringDropsTheBinding(
        _ key: String, _ kind: ConfigWarning.Kind
    ) throws {
        let r = try Config.parse(
            """
            [[bindings]]
            input = "cmd - a"
            action-noop = true
            \(key) = [1]
            """)
        #expect(r.config.bindings.isEmpty)
        #expect(r.droppedBindings == 1)
        #expect(Set(r.warnings.map(\.kind)) == [.fieldTypeMismatch, kind])
    }

    /// One report, and not sill's beside it, which says that the value is ignored.
    @Test(arguments: [
        (
            #"apps = "com.apple.Safari""#,
            "(config.toml:4:8): 'apps' must be an array of strings, so the row is dropped "
                + #"— write apps = ["com.apple.Safari"]"#
        ),
        (
            "apps = 3",
            "(config.toml:4:8): 'apps' must be an array of strings, so the row is dropped"
        ),
        (
            "input-source = 3",
            "(config.toml:4:16): 'input-source' must be a string or an array of strings, "
                + "so the row is dropped"
        ),
        (
            "input-source = { id = 1 }",
            "(config.toml:4:16): 'input-source' must be a string or an array of strings, "
                + "so the row is dropped"
        )
    ])
    func aValueOfAnotherTypeDropsTheBinding(_ scope: String, _ report: String) throws {
        let r = try Config.parse(
            """
            [[bindings]]
            input = "cmd - a"
            action-noop = true
            \(scope)
            """)
        #expect(r.config.bindings.isEmpty)
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.fieldTypeMismatch])
        #expect(r.warnings.first?.message == "[[bindings]] 'binding-1' \(report)")
    }

    /// Another mistake drops the row before the parser gets to `apps`, so sill's report
    /// is the only one about it.
    // bite-exempt: guards what merge() must keep, which main keeps too
    @Test func aRowDroppedForAnotherMistakeStillHasItsAppsReported() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            action-noop = true
            apps = "com.apple.Safari"
            """)
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.missingInput, .fieldTypeMismatch])
    }

    @Test func bothKeysAreReportedAndTheRowCountsOnce() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            input = "cmd - a"
            action-noop = true
            apps = "com.apple.Safari"
            input-source = []
            """)
        #expect(r.config.bindings.isEmpty)
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.fieldTypeMismatch, .emptyInputSource])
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
        let empty = try Config.parse(text)
        #expect(empty.config.bindings.isEmpty && empty.config.fallbacks.isEmpty)
        #expect(empty.droppedBindings == 1)
        #expect(empty.warnings.map(\.kind) == [.emptyApps])
        #expect(empty.warnings.first?.source?.line == 4)

        let text = text.replacing("apps = []", with: #"apps = "com.apple.Safari""#)
        let string = try Config.parse(text)
        #expect(string.config.bindings.isEmpty && string.config.fallbacks.isEmpty)
        #expect(string.droppedBindings == 1)
        #expect(string.warnings.map(\.kind) == [.fieldTypeMismatch])
        #expect(string.warnings.first?.source?.line == 4)
    }

    @Test func aTableIsReportedOnce() throws {
        let r = try Config.parse("[[bindings]]\ninput = 'f13'\naction-noop = true\n[bindings.apps]")
        #expect(r.warnings.map(\.kind) == [.fieldTypeMismatch])
    }

    @Test(arguments: [("[]", ConfigWarning.Kind.emptyInputSource), ("3", .fieldTypeMismatch)])
    func aRowThatExpandsReportsItsInputSourceOnce(
        _ value: String, _ kind: ConfigWarning.Kind
    ) throws {
        let fallback = try Config.parse(
            """
            [[fallbacks]]
            inputs = ["a", "b"]
            action-noop = true
            input-source = \(value)
            """)
        #expect(fallback.config.fallbacks.isEmpty)
        #expect(fallback.droppedBindings == 1)
        #expect(fallback.warnings.map(\.kind) == [kind])

        let perApp = try Config.parse(
            """
            [[bindings]]
            input = "cmd - a"
            action-noop = true
            input-source = \(value)

              [[bindings.per-app]]
              bundle-id = "com.apple.Safari"

              [[bindings.per-app]]
              bundle-id = "com.apple.Terminal"
            """)
        #expect(perApp.config.bindings.isEmpty)
        #expect(perApp.droppedBindings == 1)
        #expect(perApp.warnings.map(\.kind) == [kind])
        #expect(perApp.warnings.first?.source?.line == 4)
    }

    @Test func aPerAppEntryWithAnOpenInputSourceIsDroppedAlone() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            name = "tab"
            input = "cmd - a"
            action-noop = true

              [[bindings.per-app]]
              bundle-id = "com.apple.Safari"
              input-source = []

              [[bindings.per-app]]
              bundle-id = "com.apple.Terminal"
            """)
        #expect(r.config.bindings.map(\.apps) == [["com.apple.Terminal"]])
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [.emptyInputSource])
        #expect(r.warnings.first?.source?.line == 8)
    }

    @Test(arguments: [
        ("apps = []", ConfigWarning.Kind.emptyApps),
        (#"apps = "com.apple.Safari""#, .fieldTypeMismatch),
        ("input-source = []", .emptyInputSource)
    ])
    func aSequenceLosesOnlyTheChildThatIsOpen(
        _ scope: String, _ kind: ConfigWarning.Kind
    ) throws {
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
            \(scope)

            [[sequence.bindings]]
            name = "still here"
            input = "b"
            action-noop = true
            """)
        #expect(r.config.bindings.map(\.name) == ["leader [enter]", "still here"])
        #expect(r.droppedBindings == 1)
        #expect(r.warnings.map(\.kind) == [kind])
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
