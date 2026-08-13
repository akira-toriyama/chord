import Testing

@testable import ChordCore

/// chord 3.1.0+ `action-mouse`: hold a real mouse button for the length of
/// the trigger's press.
///
/// The parse surface is the whole of this file, because the parse surface is
/// where the feature's one catastrophic failure is prevented. A button the
/// OS believes is held turns every later pointer movement into a drag, and
/// unlike drag-scroll's pinned cursor there is no trigger left to release —
/// so every config shape that could open a hold without an edge to close it
/// has to be refused at load rather than discovered at runtime.
///
/// The runtime ledger (arm / disarm, the five exits) is
/// `MouseButtonSpineTests`.
@Suite struct MouseActionTests {

    // MARK: - parsing (acceptance)

    @Test func aButtonNameParsesToAHeldButton() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "left click"
            input = "f13"
            action-mouse = "left"
            """)
        #expect(res.droppedBindings == 0)
        guard case .mouse(let spec) = res.config.bindings[0].action else {
            Issue.record("expected .mouse")
            return
        }
        #expect(spec.button == .left)
        #expect(spec.maxMs == MouseActionSpec.defaultMaxMs)
    }

    /// Every canonical name the schema advertises has to actually parse —
    /// the enum domain in `config.schema.json` is generated from
    /// `MouseButton.allCases`, so a name the editor offers and the parser
    /// rejects would be a lie told by completion.
    @Test func everyCanonicalButtonNameParses() throws {
        for button in MouseButton.allCases {
            let res = try Config.parse(
                """
                [[bindings]]
                name = "click"
                input = "f13"
                action-mouse = "\(button.name)"
                """)
            #expect(res.droppedBindings == 0, "\(button.name) was dropped")
            guard case .mouse(let spec) = res.config.bindings.first?.action else {
                Issue.record("expected .mouse for \(button.name)")
                continue
            }
            #expect(spec.button == button)
        }
    }

    @Test func maxMsTuningIsRead() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "left click"
            input = "f13"
            action-mouse = "left"
            action-mouse-max-ms = 5000
            """)
        #expect(res.droppedBindings == 0)
        guard case .mouse(let spec) = res.config.bindings[0].action else {
            Issue.record("expected .mouse")
            return
        }
        #expect(spec.maxMs == 5000)
    }

    /// The motivating case: a vendor-HID v-key remapped to the left button.
    /// v-keys carry no modifiers of their own, which is exactly why the
    /// posted click reads the ambient modifier state instead.
    @Test func vkeyTriggerIsAccepted() throws {
        let res = try Config.parse(
            """
            [v-key-aliases]
            TU_LL_F = 0x1D

            [[bindings]]
            name = "v-key left click"
            input = "TU_LL_F"
            action-mouse = "left"
            """)
        #expect(res.droppedBindings == 0)
        #expect(res.config.bindings[0].trigger == .vkey(0x1D))
    }

    /// Mouse-to-mouse is legal (side1 → left, the classic "my thumb button
    /// should click" remap). It is also the shape where our own posted event
    /// would re-enter the tap, so the sentinel short-circuit in
    /// `ActionDispatcher.postMouse` is what keeps it from recursing.
    @Test func aMouseButtonTriggerIsAccepted() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "thumb click"
            input = "mouse.side1"
            action-mouse = "left"
            """)
        #expect(res.droppedBindings == 0)
        #expect(res.config.bindings[0].trigger == .mouseButton(.side1))
    }

    /// Same shape drag-scroll pins: a `[[fallbacks]]` wildcard is the one
    /// legal case where the binding's trigger (`.anyKey`) is not the trigger
    /// the release arrives on, which is why the ledger is keyed by the
    /// EVENT's trigger.
    @Test func wildcardFallbackTriggerIsAccepted() throws {
        let res = try Config.parse(
            """
            [[fallbacks]]
            name = "any-click"
            input = "*"
            action-mouse = "right"
            """)
        #expect(res.droppedBindings == 0)
        #expect(res.config.fallbacks[0].trigger == .anyKey)
        guard case .mouse(let spec) = res.config.fallbacks[0].action else {
            Issue.record("expected .mouse")
            return
        }
        #expect(spec.button == .right)
    }

    // MARK: - parsing (refusals)

    /// The release half is the mode's own edge. An explicit `-on-up`
    /// spelling would be a second owner of it.
    @Test func onUpSpellingIsRejected() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "bad"
            input = "cmd - x"
            action-keys = "cmd - c"
            action-mouse-on-up = "left"
            """)
        #expect(res.config.bindings.isEmpty)
        #expect(
            res.warnings.contains {
                $0.kind == .mouseParseError && $0.message.contains("-on-up")
            })
    }

    @Test func anUnknownButtonNameIsRejected() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "bad"
            input = "f13"
            action-mouse = "primary"
            """)
        #expect(res.config.bindings.isEmpty)
        #expect(
            res.warnings.contains {
                $0.kind == .mouseParseError && $0.message.contains("unknown button")
            })
    }

    /// `input = "mouse.back"` parses, but `back` is an input-grammar
    /// convenience for `side1`, not a second name for the button. A new
    /// surface takes the canonical name only — one name per concept.
    @Test func theInputGrammarAliasesAreNotButtonNames() throws {
        for alias in ["back", "forward"] {
            let res = try Config.parse(
                """
                [[bindings]]
                name = "bad"
                input = "f13"
                action-mouse = "\(alias)"
                """)
            #expect(res.config.bindings.isEmpty, "\(alias) should not be a button name")
            #expect(res.warnings.contains { $0.kind == .mouseParseError })
        }
    }

    @Test func aNonStringValueIsRejected() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "bad"
            input = "f13"
            action-mouse = true
            """)
        #expect(res.config.bindings.isEmpty)
        #expect(
            res.warnings.contains {
                $0.kind == .mouseParseError && $0.message.contains("must be a string")
            })
    }

    /// One press, one owner. The press is a SPAN, so an `-on-up` half counts
    /// as a second owner too — it would fire off the same release edge that
    /// lifts the button.
    @Test func combiningWithAnotherActionIsRejected() throws {
        for sibling in ["action-keys = \"cmd - c\"", "action-shell-on-up = \"true\""] {
            let res = try Config.parse(
                """
                [[bindings]]
                name = "bad"
                input = "f13"
                action-mouse = "left"
                \(sibling)
                """)
            #expect(res.config.bindings.isEmpty, "\(sibling) should clash")
            #expect(
                res.warnings.contains {
                    $0.kind == .mouseParseError
                        && $0.message.contains("mutually exclusive")
                })
        }
    }

    /// `passthrough` relays the original event and registers no pending-up,
    /// so the release that lifts the button would never be captured.
    @Test func passthroughIsRejected() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "bad"
            input = "f13"
            action-mouse = "left"
            passthrough = true
            """)
        #expect(res.config.bindings.isEmpty)
        #expect(
            res.warnings.contains {
                $0.kind == .mouseParseError && $0.message.contains("passthrough")
            })
    }

    /// A trigger with no paired release could only ever be lifted by the
    /// watchdog — `max-ms` of the desktop treating every movement as a drag.
    @Test func aTriggerWithNoPairedReleaseIsRejected() throws {
        for input in ["ctrl - scroll.up", "cmd + opt"] {
            let res = try Config.parse(
                """
                [[bindings]]
                name = "bad"
                input = "\(input)"
                action-mouse = "left"
                """)
            #expect(res.config.bindings.isEmpty, "\(input) should be refused")
            #expect(
                res.warnings.contains {
                    $0.kind == .mouseParseError
                        && $0.message.contains("paired release")
                })
        }
    }

    @Test func orphanMaxMsIsRejected() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "bad"
            input = "f13"
            action-keys = "cmd - c"
            action-mouse-max-ms = 5000
            """)
        #expect(res.config.bindings.isEmpty)
        #expect(
            res.warnings.contains {
                $0.kind == .mouseParseError
                    && $0.message.contains("without action-mouse")
            })
    }

    @Test func aNonPositiveMaxMsIsRejected() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "bad"
            input = "f13"
            action-mouse = "left"
            action-mouse-max-ms = 0
            """)
        #expect(res.config.bindings.isEmpty)
        #expect(
            res.warnings.contains {
                $0.kind == .mouseParseError
                    && $0.message.contains("action-mouse-max-ms")
            })
    }

    /// Regression guard for the generalisation: the orphan check became a
    /// table walk when `action-mouse` joined, and the drag-scroll case it
    /// replaced has to keep firing with its own warning kind.
    @Test func orphanDragScrollTuningStillReportsAsDragScroll() throws {
        let res = try Config.parse(
            """
            [[bindings]]
            name = "bad"
            input = "f13"
            action-keys = "cmd - c"
            action-drag-scroll-speed = 2.0
            """)
        #expect(res.config.bindings.isEmpty)
        #expect(
            res.warnings.contains {
                $0.kind == .dragScrollParseError
                    && $0.message.contains("without action-drag-scroll")
            })
    }

    // MARK: - wire shape

    /// `action.kind = "mouse"` plus the nested `mouse` object. Additive on
    /// v4 — adding a value to the `action.kind` union is forward-compatible,
    /// the same way `drag-scroll` was.
    @Test func theWireActionCarriesTheButtonAndTheWatchdog() throws {
        let binding = try firstBinding(
            """
            [[bindings]]
            name = "left click"
            input = "f13"
            action-mouse = "left"
            action-mouse-max-ms = 4000
            """)
        let action = try #require(binding["action"] as? [String: Any])
        #expect(action["kind"] as? String == "mouse")
        #expect(action["raw"] as? String == "left")
        let mouse = try #require(action["mouse"] as? [String: Any])
        #expect(mouse["button"] as? String == "left")
        #expect(mouse["max_ms"] as? Int == 4000)
    }

    /// One vocabulary for button names: whatever `trigger.name` calls a
    /// button, `action-mouse` spells the same way. Pinned because the two
    /// used to be independent string tables.
    @Test func triggerAndActionNameButtonsIdentically() throws {
        let binding = try firstBinding(
            """
            [[bindings]]
            name = "side to side"
            input = "mouse.side2"
            action-mouse = "side2"
            """)
        let trigger = try #require(binding["trigger"] as? [String: Any])
        let action = try #require(binding["action"] as? [String: Any])
        let mouse = try #require(action["mouse"] as? [String: Any])
        #expect(trigger["name"] as? String == "side2")
        #expect(mouse["button"] as? String == trigger["name"] as? String)
    }

    // MARK: - the name table

    @Test func buttonNamesRoundTrip() {
        for button in MouseButton.allCases {
            #expect(MouseButton(name: button.name) == button)
        }
        #expect(MouseButton(name: "back") == nil)
        #expect(MouseButton(name: "") == nil)
    }
}
