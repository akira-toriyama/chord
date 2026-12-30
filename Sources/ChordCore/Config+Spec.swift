// Config+Spec.swift — the declaration of config.toml: every table and key the file
// may hold, once. sill's ConfigSchema decodes the plain keys from it, reports what is
// wrong with a file, and emits `config.schema.json` for the editor.
//
// It stops where a grammar begins. A trigger, an action, a condition or an expansion
// ([[sequence]], [[remap]], per-app) is read by the parser of that name, out of the
// same tree. Here such a key is `schemaOnly`: known, typed, documented, never decoded.
//
// This is the INPUT. The parse-OUTPUT wire format is docs/schema/chord.bindings.v4.json.

import ConfigSchema
import Foundation
import Toml

/// The tables sill decodes. The rows stay in the tree.
struct ConfigRoot {
    var options = ChordConfig.Options()
    var actionAliases: [String: String] = [:]
    /// By lowercased name, the way a trigger looks one up.
    var inputAliases: [String: InputAlias] = [:]
    /// By lowercased name.
    var vkeyAliases: [String: UInt8] = [:]
    var battery = BatteryKeys()

    struct InputAlias {
        /// As the file spells it.
        var name = ""
        let body: String
        let modifiers: Modifiers
    }

    /// Both or neither: they are required, and sill decodes no table that lacks one.
    struct BatteryKeys {
        var threshold: Int?
        /// Before `@name` is resolved.
        var actionShell: String?
    }
}

/// The keys of a row that need no grammar.
struct RowKeys {
    var apps: [String]?
    var inputSource: [String] = []
    /// Nil when the row has no `repeat`, and when it has one chord does not know.
    var repeatStrategy: RepeatStrategy?
    var passthrough = false
    /// sill declares an open table only beside a property to fill. chord reads these
    /// two from the tree, because one bad entry in them costs the row.
    var whenVars: [String: Int] = [:]
    var map: [String: String] = [:]
}

public enum ChordConfigSchema {
    typealias Field = ConfigSchema.Field<RowKeys>
    typealias Table = ConfigSchema.Table<RowKeys>
    typealias Section = ConfigSchema.Section<RowKeys>

    static func file(_ path: String) -> ConfigFile<ConfigRoot> {
        ConfigFile(path, seed: ConfigRoot(), spec: spec)
    }

    public static var jsonSchema: String { spec.jsonSchema() }

    /// Write `config.schema.json` beside the user's config, for the `#:schema` line
    /// of the template. Answers whether it had to.
    public static func install() throws -> Bool { try file(ChordConfig.path).installSchema() }

    static var spec: ConfigSchema.Spec<ConfigRoot> {
        ConfigSchema.Spec(
            title: "chord config.toml",
            comment:
                "chord config.toml INPUT schema (editor completion). "
                + "Regenerate: `chord config --emit-schema > config.schema.json`. "
                + "NOT chord.bindings.v4.json (the parse-OUTPUT wire format).",
            sections: [
                options, actionAliases, inputAliases, vkeyAliases, battery,
                .rows("bindings", doc: "The primary key→action bindings.", row: binding),
                .rows("fallbacks", doc: "Lower-priority catch-all bindings.", row: fallback),
                .rows("sequence", doc: "Leader-key sequences.", row: sequence),
                .rows("remap", doc: "Bulk key remaps.", row: remap)
            ])
    }

    // MARK: - Tables

    private static var options: ConfigSchema.Section<ConfigRoot> {
        .init(
            "options", doc: "Global options. All keys optional.",
            fields: [
                .bool(
                    "passthrough-unmatched", \.options.passthroughUnmatched, default: true,
                    doc: "Let unmatched events reach the OS (default true)."),
                .strings(
                    "exclude-apps", \.options.excludeApps, default: [],
                    doc: "Bundle-id globs where chord stays fully passive."),
                .bool(
                    "fn-auto-arrows", \.options.fnAutoArrows, default: true,
                    doc: "Map fn+hjkl etc. to arrows automatically (default true).")
            ])
    }

    private static var actionAliases: ConfigSchema.Section<ConfigRoot> {
        .map(
            "action-aliases", \.actionAliases, doc: "name → shell command. Open vocabulary.",
            entry: .string(
                "<name>", \.self, doc: "Shell command body. Reference via @name in action-shell."))
    }

    private static var inputAliases: ConfigSchema.Section<ConfigRoot> {
        .map(
            "input-aliases", \.inputAliases,
            doc: "name → modifier-set string. Names must not shadow built-in modifier tokens.",
            entry: .string(
                "<name>", \.self,
                doc: "Modifier-set string, e.g. 'cmd + opt'. Reference via $name in input.",
                parse: { body in
                    guard let modifiers = try? InputParser.parseModifiersOnly(body),
                        modifiers.rawValue != 0
                    else { return nil }
                    return ConfigRoot.InputAlias(body: body, modifiers: modifiers)
                }
            ).hint { body in
                do {
                    _ = try InputParser.parseModifiersOnly(body)
                    return "it needs at least one modifier"
                } catch { return "\(error)" }
            }
        ) { (alias: ConfigRoot.InputAlias, entry) in
            let key = entry.name.lowercased()
            guard !InputParser.reservedModifierTokens.contains(key) else {
                entry.report("the name is a built-in modifier, so the alias is not used")
                return nil
            }
            return (
                key,
                ConfigRoot.InputAlias(
                    name: entry.name, body: alias.body, modifiers: alias.modifiers)
            )
        }
    }

    private static var vkeyAliases: ConfigSchema.Section<ConfigRoot> {
        .map(
            "v-key-aliases", \.vkeyAliases,
            doc:
                "name → vendor-HID v-key id. Reference via a bare `input = \"<name>\"` (no $ sigil — a complete trigger like `f13`). Names must not shadow built-in keys / modifiers.",
            entry: .int(
                "<name>", \.self, within: 1...255,
                doc: "Vendor-HID v-key id 1–255 (the value `&vkey <id>` sends).")
        ) { (id: UInt8, entry) in
            let key = entry.name.lowercased()
            guard !InputParser.vkeyWildcardNames.contains(key),
                !InputParser.reservedModifierTokens.contains(key),
                KeyCodes.code(forName: key) == nil
            else {
                entry.report(
                    "the name is a built-in key, a modifier or the v-key wildcard, "
                        + "so the alias is not used")
                return nil
            }
            return (key, id)
        }
    }

    private static var battery: ConfigSchema.Section<ConfigRoot> {
        .init(
            "battery",
            doc:
                "Split-keyboard battery watch over the Imprint dongle's vendor-HID battery report. Needs the Input Monitoring grant like v-keys. A level of 0 is a disconnected half, never a reading.",
            fields: [
                .int(
                    "threshold", \.battery.threshold, within: 1...100,
                    doc:
                        "Percent (1–100). action-shell runs once per keyboard half when its reported level first drops to this or below; it re-arms once the level climbs back to threshold + 5."
                ).required(),
                .string(
                    "action-shell", \.battery.actionShell,
                    doc:
                        "Shell command (/bin/zsh -l -c) run with CHORD_BATTERY_SOURCE (the dongle's peripheral slot index) and CHORD_BATTERY_PERCENT in its environment. @name references an [action-aliases] entry."
                ).required()
            ])
    }

    // MARK: - Rows

    /// `[[bindings]]` — no wildcard, `per-app` allowed. What its apps each bring of
    /// their own, the row itself may lack: the input, the action, or the variable that
    /// its `when-var-value` is for. The parsers judge each app's row once it is whole.
    private static var binding: Table {
        Table(
            doc: "A key/chord → action binding.",
            rules: [
                .anyOfRequired(["input", "per-app"]), .anyOfRequired(actionKeys + ["per-app"]),
                .forbidsTogether(["apps", "per-app"])
            ] + actionRules,
            initKeys: ["input", "action-keys"], constraints: constraints,
            fields: [
                name,
                .schemaOnly(
                    "input",
                    doc:
                        "Trigger: `[MODIFIERS -] KEY`. Supports $input-aliases, side-aware L/R, scroll.up/down. e.g. `cmd + opt - f13`, `ctrl - scroll.up`, `$ULTRA - c`."
                )
            ] + actionFields + scopeFields,
            sections: [whenVars, .rows("per-app", row: perApp)])
    }

    /// `[[bindings.per-app]]` — `bundle-id`, and whatever it overrides of the row
    /// above. So an action is optional, and a `when-var-value` alone is the value of
    /// the gate above.
    private static var perApp: Table {
        Table(
            doc: "Per-app override layered onto the parent binding.", rules: actionRules,
            fields: [
                .schemaOnly(
                    "bundle-id", doc: "App this override applies to (bundle id)."
                ).required(),
                .schemaOnly("input", doc: "Optional per-app input override.")
            ] + actionFields + scopeFields.filter { $0.key != "apps" },
            sections: [whenVars])
    }

    /// The keys of a per-app entry that replace those of the row above it.
    static var perAppOverrides: [String] {
        let refused = Set(refusedOnUpFields.map(\.key))
        return ["input", "when-vars"]
            + (actionFields + scopeFields).map(\.key).filter {
                $0 != "apps" && !refused.contains($0)
            }
    }

    /// `[[fallbacks]]` — the wildcard `*` allowed, `inputs` for several triggers.
    private static var fallback: Table {
        Table(
            doc: "A lower-priority binding tried only when no [[bindings]] row matched.",
            rules: [.oneOfRequired(["input", "inputs"]), .anyOfRequired(actionKeys)]
                + actionRules + [gateRule],
            constraints: constraints,
            fields: [
                name,
                .schemaOnly(
                    "input",
                    doc:
                        "Trigger; the wildcard `*` is allowed here (catch-all). Mutually exclusive with inputs. e.g. `*`, `cmd - a`."
                ),
                .schemaOnly(
                    "inputs", .stringArray(item: nil),
                    doc: "Multiple triggers sharing one action. Mutually exclusive with input.")
            ] + actionFields + scopeFields,
            sections: [whenVars])
    }

    private static var sequence: Table {
        Table(
            doc:
                "Leader-key sequence: arm a prefix, then its child bindings fire within the timeout.",
            initKeys: ["prefix", "timeout-ms"],
            fields: [
                .schemaOnly("name", doc: "Sequence name; must not be a reserved `_seq_*` name."),
                .schemaOnly(
                    "prefix", doc: "Leader trigger (≥1 modifier). e.g. `cmd - g`."
                ).required(),
                .schemaOnly(
                    "timeout-ms", .scalar(.integer), above: 0,
                    doc: "How long the prefix stays armed (ms, >0)."
                ).required(),
                .rejected("sequence", "a sequence inside a sequence is not supported")
            ],
            sections: [.rows("bindings", required: true, nonEmpty: true, row: sequenceBinding)])
    }

    private static var sequenceBinding: Table {
        Table(
            doc: "A binding active only after its sequence prefix is armed.",
            rules: [.anyOfRequired(actionKeys)] + actionRules + [gateRule],
            constraints: constraints,
            fields: [
                name, .schemaOnly("input", doc: "Child trigger fired after the prefix.").required()
            ] + actionFields + scopeFields,
            sections: [whenVars])
    }

    private static var remap: Table {
        Table(
            doc: "Bulk key→key remap expanded into one binding per map entry.",
            fields: [
                .schemaOnly("name", doc: "Remap group name."),
                .schemaOnly(
                    "modifiers",
                    doc: "Modifier mask applied to every map entry (≥1 modifier). e.g. `cmd + opt`."
                ).required(),
                .strings("apps", \.apps, doc: "Bundle-id globs this remap applies to.")
            ],
            sections: [
                .map(
                    "map", \.map, required: true, nonEmpty: true,
                    doc:
                        "source-key → action-keys string. Non-empty. e.g. `{ h = \"left\", l = \"right\" }`.",
                    entry: .string("<key>", \.self))
            ])
    }

    // MARK: - What the rows share

    private static var name: Field {
        .schemaOnly("name", doc: "Display name; defaults to `binding-N`.")
    }

    /// The keys that name an action. `Config.parseAction` reads them.
    static let actionKeys = primaryActionFields.map(\.key)
    static let dragScrollTuningKeys = dragScrollTuningFields.map(\.key)
    /// The refused ones included.
    static let onUpKeys = onUpFields.map(\.key)

    private static var actionFields: [Field] {
        primaryActionFields + dragScrollTuningFields + onUpFields + gateFields + lifecycleFields
            + [
                .schemaOnly(
                    "action-keys-delay-ms", .scalar(.integer), above: 0,
                    doc:
                        "Inter-key delay (ms, >0) between keystrokes of a multi-key action-keys array. No effect on a single keystroke. e.g. `20` for fast apps that drop zero-interval synthetic keys."
                )
            ]
    }

    private static var primaryActionFields: [Field] {
        [
            .schemaOnly(
                "action-shell",
                doc:
                    "Shell command (run via /bin/zsh -l -c). Supports @alias / @alias(a,b) refs from [action-aliases]. e.g. `open -a Safari`, `@focus_next`."
            ),
            .schemaOnly(
                "action-keys", .stringOrStringArray,
                doc:
                    "Keystroke(s) to synthesise. A single string, or an array whose first element is primary and the rest fire in order. e.g. `\"cmd - c\"`, or `[\"cmd - a\", \"cmd - c\"]`."
            ),
            .schemaOnly(
                "action-noop", .constTrue,
                doc: "Consume the event and do nothing (block a key). Only `true` is meaningful."),
            .schemaOnly(
                "action-set-var",
                doc:
                    "Set a state variable (used by when-var gates). Must not be a reserved `_seq_*` name."
            ),
            .schemaOnly(
                "action-set-value", .scalar(.integer), default: .int(1),
                doc: "Value for action-set-var (0 clears). Requires action-set-var."),
            .schemaOnly("action-toggle-var", doc: "Flip a state variable between 0 and 1."),
            .schemaOnly(
                "action-hold-var",
                doc: "Set the variable to 1 on key-down and back to 0 on key-up (momentary layer)."),
            .schemaOnly(
                "action-mission-control", domain: ["show-all-windows", "show-app-windows"],
                enumDocs: [
                    "Show every open window (Mission Control).",
                    "Show all windows of the frontmost app (App Exposé)."
                ], doc: "macOS Mission Control action."),
            .schemaOnly(
                "action-screenshot", domain: ["selection", "screen"],
                enumDocs: ["Capture a selected region (⌘⇧4).", "Capture the whole screen (⌘⇧3)."],
                doc: "macOS screenshot action."),
            .schemaOnly(
                "action-spotlight", .constTrue,
                doc: "Open Spotlight (cmd-space default). Only `true` is meaningful."),
            .schemaOnly(
                "action-drag-scroll", .constTrue,
                doc:
                    "While the trigger is held, pin the cursor and turn pointer motion into scrolling. Only `true` is meaningful; the mode ends on the paired release."
            )
        ]
    }

    private static var dragScrollTuningFields: [Field] {
        [
            .schemaOnly(
                "action-drag-scroll-speed", .scalar(.number), above: 0,
                default: .number(DragScrollSpec.defaultSpeed),
                doc:
                    "Scroll pixels per pointer pixel (>0). Below 1 the sub-pixel remainder is carried, so slow drags still scroll."
            ),
            .schemaOnly(
                "action-drag-scroll-axis", domain: DragScrollAxis.allCases.map(\.rawValue),
                enumDocs: [
                    "Both axes (default).",
                    "Vertical only — horizontal motion is discarded.",
                    "Horizontal only — vertical motion is discarded."
                ], default: .string(DragScrollAxis.both.rawValue),
                doc: "Which pointer axes are converted to scrolling."),
            .schemaOnly(
                "action-drag-scroll-invert", .scalar(.boolean), default: .bool(false),
                doc:
                    "Flip the mapping. Default (false) posts a scroll whose sign matches the pointer delta; true negates both axes."
            ),
            .schemaOnly(
                "action-drag-scroll-max-ms", .scalar(.integer), above: 0,
                default: .int(DragScrollSpec.defaultMaxMs),
                doc:
                    "Watchdog ceiling (ms, >0): stop the mode after this long no matter what, so a lost release edge cannot pin the cursor indefinitely."
            )
        ]
    }

    private static var onUpFields: [Field] {
        [
            .schemaOnly("action-shell-on-up", doc: "Shell command to run on key-up."),
            .schemaOnly("action-keys-on-up", doc: "Keystroke on key-up (string only — no array)."),
            .schemaOnly("action-noop-on-up", .constTrue, doc: "Consume the key-up. Only `true`."),
            .schemaOnly("action-set-var-on-up", doc: "Set a state variable on key-up."),
            .schemaOnly(
                "action-set-value-on-up", .scalar(.integer), default: .int(1),
                doc: "Value for action-set-var-on-up.")
        ] + refusedOnUpFields
    }

    private static var refusedOnUpFields: [Field] {
        [
            .rejected("action-toggle-var-on-up", "action-toggle-var has no on-up half"),
            .rejected("action-hold-var-on-up", "action-hold-var already owns the on-up half"),
            .rejected(
                "action-drag-scroll-on-up", "action-drag-scroll already ends on the paired release")
        ]
    }

    private static var gateFields: [Field] {
        [
            .schemaOnly(
                "when-var", doc: "Only fire when this state variable equals when-var-value."),
            .schemaOnly(
                "when-var-value", .scalar(.integer), default: .int(1),
                doc: "Expected value for when-var.")
        ]
    }

    private static var whenVars: Section {
        .map(
            "when-vars", \.whenVars, nonEmpty: true,
            doc:
                "AND gate: fire only when every `name = value` here matches. Non-empty; all integers. Mutually exclusive with when-var.",
            entry: .int("<name>", \.self))
    }

    private static var lifecycleFields: [Field] {
        [
            .schemaOnly(
                "hold-while",
                doc:
                    "Keep the set variable at 1 while these modifiers are held (≥1 modifier). Mutually exclusive with hold-while-timeout. e.g. `cmd + opt`."
            ),
            .schemaOnly(
                "hold-while-timeout", .scalar(.integer), above: 0,
                doc: "Clear the set variable after this many ms of inactivity (>0).")
        ]
    }

    /// `Config.makeBinding` decodes these. `enumDocs` follows `RepeatStrategy.allCases`.
    static var scopeFields: [Field] {
        [
            .strings(
                "apps", \.apps,
                doc:
                    "Bundle-id globs this binding applies to (`*` `?`); a `!` prefix excludes. Mutually exclusive with per-app. e.g. `[\"com.apple.Safari\"]`, or `[\"!com.apple.Terminal\"]` to exclude."
            ),
            .stringOrStrings(
                "input-source", \.inputSource, doc: "Restrict to keyboard input-source id(s)."),
            .bool(
                "passthrough", \.passthrough, default: false,
                doc: "Let the original event reach the OS after firing."),
            .enumeration(
                "repeat", \.repeatStrategy,
                enumDocs: [
                    "Fire the action on every repeat tick (default).",
                    "Fire once on key-down, swallow repeats (still consumed).",
                    "Fire once on key-down, let repeats reach the OS (niche)."
                ], doc: "How key-repeat (typematic auto-repeat) is handled.")
        ]
    }

    private static var actionRules: [ConfigSchema.CrossFieldRule] {
        [
            .dependency(key: "action-set-value", needs: "action-set-var"),
            .dependency(key: "action-set-value-on-up", needs: "action-set-var-on-up")
        ] + dragScrollTuningKeys.map { .dependency(key: $0, needs: "action-drag-scroll") } + [
            .forbidsTogether(["hold-while", "hold-while-timeout"]),
            .forbidsTogether(["when-var", "when-vars"]),
            .forbidsTogether(["action-set-var", "action-toggle-var", "action-hold-var"])
        ]
    }

    private static let gateRule = ConfigSchema.CrossFieldRule.dependency(
        key: "when-var-value", needs: "when-var")

    // MARK: - Rules in words

    /// A rule the parsers enforce and a JSON Schema cannot, for the reader of the
    /// schema. `kinds` is what breaking it is reported as; ConfigConstraintCoverageTests
    /// asks that every such kind is here or is listed there as left out on purpose.
    public struct RuntimeConstraint: Sendable, Equatable {
        public let kinds: [ConfigWarning.Kind]
        public let text: String
        public init(_ kinds: [ConfigWarning.Kind], _ text: String) {
            self.kinds = kinds
            self.text = text
        }
    }

    private static var constraints: [String] { runtimeConstraints.map(\.text) }

    public static let runtimeConstraints: [RuntimeConstraint] = [
        RuntimeConstraint(
            [.undefinedActionAlias],
            "`@name` in action-shell must be defined in [action-aliases]; an undefined reference drops the binding."
        ),
        RuntimeConstraint(
            [.undefinedInputAlias],
            "`$name` in input must be defined in [input-aliases]; an undefined reference drops the binding."
        ),
        RuntimeConstraint(
            [.vkeyAliasInvalid],
            "A bare v-key input must be defined in [v-key-aliases] (id 1–255) and must not shadow a built-in key or modifier."
        ),
        RuntimeConstraint(
            [.inputAliasShadowsModifier],
            "[input-aliases] names must not shadow built-in modifier tokens (cmd / ctrl / shift / opt / fn and L/R variants)."
        ),
        RuntimeConstraint(
            [.emptyApps, .emptyInputSource],
            "`apps` must name at least one app, and `input-source` at least one input source; `[]` drops the binding. Leave the key out to set no limit."
        ),
        RuntimeConstraint(
            [.duplicateBindingName],
            "Each user-set `name` must be unique across [[bindings]] (auto `binding-N` names are exempt)."
        ),
        RuntimeConstraint(
            [.actionSetParseError],
            "`action-set-var` must not use a reserved `_seq_*` name (those are reserved for [[sequence]] state)."
        ),
        RuntimeConstraint(
            [.dragScrollParseError],
            "`action-drag-scroll` owns the whole down/up span: it must be the row's only action-*, must not be combined with passthrough, and needs a trigger that HAS a paired release (not scroll.*, not a bare modifier chord)."
        ),
        RuntimeConstraint(
            [.sequenceParseError],
            "A [[bindings]] trigger must not collide with a [[sequence]] prefix; a sequence `name` must not be `_seq_*`."
        )
    ]
}

private extension ConfigSchema.Field {
    /// A whole number that is refused outside `range`. sill's `.int(min:max:)` takes
    /// the nearest bound instead, and here that is another key or another alarm.
    static func int<V: FixedWidthInteger>(
        _ key: String, _ path: WritableKeyPath<Root, V?>, within range: ClosedRange<Int>,
        doc: String
    ) -> Self {
        .init(
            key: key, kind: .scalar(.integer),
            apply: { root, value in
                guard let number = value.asInt, range.contains(number) else { return false }
                root[keyPath: path] = V(number)
                return true
            }, min: Double(range.lowerBound), max: Double(range.upperBound), doc: doc)
    }
}
