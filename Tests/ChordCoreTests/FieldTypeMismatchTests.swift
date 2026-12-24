import Testing
@testable import ChordCore

/// A key that is there with a value of another TOML type keeps its default, and is
/// reported once, as `field-type-mismatch`. A valid config has none of them.
@Suite struct FieldTypeMismatchTests {

    private func mismatches(_ r: Config.ParseResult) -> [ConfigWarning] {
        r.warnings.filter { $0.kind == .fieldTypeMismatch }
    }

    @Test func optionsPassthroughUnmatchedWrongType() throws {
        let r = try Config.parse(
            """
            [options]
            passthrough-unmatched = "true"
            """)
        // Default preserved (default is `true`) — the bogus value never took.
        #expect(r.config.options.passthroughUnmatched == true)
        let m = mismatches(r)
        #expect(m.count == 1)
        #expect(
            m[0].message
                == "options.passthrough-unmatched (config.toml:2:25): expected boolean, so the default is used"
        )
    }

    @Test func optionsFnAutoArrowsWrongType() throws {
        let r = try Config.parse(
            """
            [options]
            fn-auto-arrows = 1
            """)
        // Default is `true` — preserved on a type miss.
        #expect(r.config.options.fnAutoArrows == true)
        let m = mismatches(r)
        #expect(m.count == 1)
        #expect(
            m[0].message
                == "options.fn-auto-arrows (config.toml:2:18): expected boolean, so the default is used"
        )
    }

    @Test func optionsExcludeAppsNonArray() throws {
        let r = try Config.parse(
            """
            [options]
            exclude-apps = "com.apple.Safari"
            """)
        #expect(r.config.options.excludeApps.isEmpty)
        let m = mismatches(r)
        #expect(m.count == 1)
        #expect(
            m[0].message
                == "options.exclude-apps (config.toml:2:16): expected array of strings, so the default is used"
        )
    }

    @Test func optionsExcludeAppsNonStringElements() throws {
        let r = try Config.parse(
            """
            [options]
            exclude-apps = ["com.apple.Safari", 7, true]
            """)
        // The string element still loads; the bad ones are dropped.
        #expect(r.config.options.excludeApps == ["com.apple.Safari"])
        let m = mismatches(r)
        #expect(
            m.map(\.message) == [
                "options.exclude-apps[1] (config.toml:2:16): expected string, so it is ignored",
                "options.exclude-apps[2] (config.toml:2:16): expected string, so it is ignored"
            ])
    }

    @Test func bindingPassthroughWrongType() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            name = "pt"
            input = "cmd - a"
            action-shell = "echo hi"
            passthrough = "yes"
            """)
        // Binding still loads — only the field is ignored.
        #expect(r.config.bindings.count == 1)
        #expect(r.droppedBindings == 0)
        let m = mismatches(r)
        #expect(m.count == 1)
        #expect(
            m[0].message
                == "bindings[0].passthrough (config.toml:5:15): expected boolean, so the default is used"
        )
        #expect(m[0].bindingName == "pt")
    }

    @Test func bindingInputSourceWrongType() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            name = "is"
            input = "cmd - a"
            action-shell = "echo hi"
            input-source = 3
            """)
        #expect(r.config.bindings.count == 1)
        #expect(r.config.bindings[0].inputSource == nil)
        let m = mismatches(r)
        #expect(m.count == 1)
        #expect(
            m[0].message
                == "bindings[0].input-source (config.toml:5:16): expected string or array of strings, so it is ignored"
        )
    }

    @Test func bindingInputSourceNonStringElements() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            name = "is"
            input = "cmd - a"
            action-shell = "echo hi"
            input-source = ["com.apple.Terminal", 9]
            """)
        #expect(r.config.bindings.count == 1)
        #expect(r.config.bindings[0].inputSource == ["com.apple.Terminal"])
        let m = mismatches(r)
        #expect(
            m.map(\.message) == [
                "bindings[0].input-source[1] (config.toml:5:16): expected string, so it is ignored"
            ])
    }

    /// The parsers of the rows pass over these. The binding loads without the key, so
    /// the report is the only trace.
    @Test(arguments: [
        ("apps", "\"com.apple.Safari\""), ("when-var", "3"), ("hold-while", "3"),
        ("name", "7"), ("action-toggle-var", "3")
    ])
    func rowKeysNoParserReportsAreReported(_ key: String, _ value: String) throws {
        let r = try Config.parse(
            """
            [[bindings]]
            input = "cmd - a"
            action-shell = "echo hi"
            \(key) = \(value)
            """)
        #expect(r.config.bindings.count == 1)
        #expect(r.warnings.map(\.kind) == [.fieldTypeMismatch])
        #expect(r.warnings[0].message.hasPrefix("bindings[0].\(key) (config.toml:4:"))
    }

    /// A valid config that holds every one of these keys has nothing to report.
    @Test func validConfigEmitsNoMismatch() throws {
        let r = try Config.parse(
            """
            [options]
            passthrough-unmatched = true
            exclude-apps = ["com.apple.Safari", "com.apple.Terminal"]
            fn-auto-arrows = false

            [[bindings]]
            name = "a"
            input = "cmd - a"
            action-shell = "echo hi"
            passthrough = true
            input-source = ["com.apple.Terminal"]

            [[bindings]]
            name = "b"
            input = "cmd - b"
            action-shell = "echo bye"
            input-source = "com.apple.Safari"
            """)
        #expect(mismatches(r).isEmpty)
    }

    /// Absent fields (the overwhelmingly common case) never warn.
    @Test func absentFieldsEmitNoMismatch() throws {
        let r = try Config.parse(
            """
            [[bindings]]
            name = "a"
            input = "cmd - a"
            action-keys = "cmd - c"
            """)
        #expect(mismatches(r).isEmpty)
    }
}
