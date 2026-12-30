import Foundation
import Toml

/// Structured representation of a single config-parse warning.
///
/// Before PR2 every warning was a `String` flowing through
/// `ParseResult.warnings`. That worked for the human-facing
/// `config --validate` output but offered nothing to machine consumers
/// (the chord.bindings.v* JSON schemas, canon's
/// `gen-chord-doc.py` / CI). `ConfigWarning` is the promoted form:
///
/// * `kind` — a stable enum slug downstream code can branch on
///   (`undefined-alias`, `unknown-input-token`, …) without having
///   to grep the message string. The raw values are part of the
///   schema's wire contract; renaming requires a schema major bump
///   (e.g. `chord.bindings.v4` → `v5`). Adding new values is
///   forward-compatible if consumers branch defensively.
/// * `message` — the human-readable line; `description` returns it
///   verbatim so existing callers (`print("warning: \(w)")`)
///   keep working byte-for-byte.
/// * `source` — the 1-based line (+ column, in Unicode scalars) of the
///   construct the warning is about, when known. Since t-0030 this is
///   FIELD-precise: resolved from `Toml.parseWithSpans`' entry index
///   (a malformed value points at the value, an unknown key at the
///   key), falling back to the row's `[[header]]` span when the field
///   has no source bytes (synthesized desugar rows). `[options]` and
///   alias-table entries are located the same way — the old "plain
///   tables carry no line" nil is gone.
/// * `bindingName` — the row's `name` (or the synthetic `binding-N`
///   fallback) when the warning is attributable to a single binding.
public struct ConfigWarning: Sendable, Hashable, CustomStringConvertible {

    /// Stable identifiers exposed in the JSON schema. Renaming any
    /// value is a breaking change for consumers — bump the schema
    /// major (`chord.bindings.v4` → `v5`) instead.
    public enum Kind: String, Sendable, Codable, CaseIterable {
        case configNotFound = "config-not-found"
        case missingInput = "missing-input"
        case missingAction = "missing-action"
        case unknownInputToken = "unknown-input-token"
        case actionKeysParseError = "action-keys-parse-error"
        /// `action-keys-delay-ms` is present but not a positive integer
        /// (inter-key delay for a multi-key `action-keys` array).
        case actionKeysDelayParseError = "action-keys-delay-parse-error"
        /// `action-drag-scroll` is malformed: not `true`, spelled with the
        /// `-on-up` suffix, combined with another `action-*`, given an
        /// out-of-domain `-speed` / `-axis` / `-invert` / `-max-ms`, or
        /// one of those tuning keys appears with no `action-drag-scroll`
        /// to tune.
        case dragScrollParseError = "drag-scroll-parse-error"
        /// `[action-aliases]` entry whose value isn't a string.
        /// (was `aliasNonString` / `alias-non-string` before the split)
        case actionAliasNonString = "action-alias-non-string"
        /// A binding's `action-shell` contains an `@name` reference
        /// whose `name` is not in `[action-aliases]`.
        /// (was `undefinedAlias` / `undefined-alias` before the split)
        case undefinedActionAlias = "undefined-action-alias"
        /// `[input-aliases]` entry whose value isn't a string.
        case inputAliasNonString = "input-alias-non-string"
        /// `[input-aliases]` name collides with a built-in modifier
        /// token (cmd/ctrl/shift/…). The alias is rejected to keep
        /// `parse("cmd - a")` deterministic.
        case inputAliasShadowsModifier = "input-alias-shadows-modifier"
        /// `[input-aliases]` value fails to parse as a modifier list.
        /// Nested alias references (an alias body referring to another
        /// alias name) trigger this — bodies must be made of built-in
        /// modifier tokens only.
        case inputAliasInvalidBody = "input-alias-invalid-body"
        /// A binding's `input = "..."` contains a `$name` reference
        /// whose `name` is not in `[input-aliases]`. Parallel to
        /// `undefinedAlias` for shell-action `@name` references.
        case undefinedInputAlias = "undefined-input-alias"
        /// `[v-key-aliases]` entry is malformed: value not an integer,
        /// id out of 1–255, name shadows a real key / modifier / the
        /// `v-key` wildcard, or a duplicate name. The entry is ignored.
        case vkeyAliasInvalid = "v-key-alias-invalid"
        /// chord 3.1.0+: the `[battery]` table cannot run — `threshold`
        /// missing or outside 1–100, `action-shell` missing or empty. There
        /// is no partial battery watch, so the whole table is disabled. A
        /// wrong TOML type on either key reports as `field-type-mismatch`
        /// and an unresolvable `@name` as `undefined-action-alias` /
        /// `action-alias-call-error`, each disabling it the same way.
        case batteryInvalid = "battery-invalid"
        /// v2: `when-var` / `when-var-value` malformed or orphan.
        case conditionParseError = "condition-parse-error"
        /// v2: `hold-while = "…"` fails to parse as a modifier mask.
        case holdWhileParseError = "hold-while-parse-error"
        /// v2: `action-set-var` / `action-set-value` malformed.
        case actionSetParseError = "action-set-parse-error"
        /// v0.7.0: `[[sequence]]` row malformed (missing prefix /
        /// timeout-ms / bindings, duplicate sequence name, prefix
        /// without modifier, etc.) or a regular `[[bindings]]` row
        /// collides with a sequence prefix.
        case sequenceParseError = "sequence-parse-error"
        /// v0.8.0: `[[remap]]` row malformed (missing modifiers / map,
        /// modifiers without any modifier token, non-string map value,
        /// etc.).
        case remapParseError = "remap-parse-error"
        /// v0.8.0: `[[bindings.per-app]]` sub-row malformed (missing
        /// bundle-id, empty per-app array, `apps` and `per-app`
        /// simultaneously set).
        case perAppParseError = "per-app-parse-error"
        /// A row's `apps` is a list that names no app: `[]`, or one with no
        /// string in it. The row is dropped. To match every app, `apps` is
        /// left out.
        case emptyApps = "empty-apps"
        /// The same for a row's `input-source`.
        case emptyInputSource = "empty-input-source"
        /// v0.9.0: `@name(args)` call-site error — alias body has
        /// `{{N}}` placeholder but the call doesn't supply enough
        /// args, or the parenthesised arg list is malformed.
        case actionAliasCallError = "action-alias-call-error"
        /// `[options]` contains a key the parser doesn't recognise
        /// (most often a typo: `passthroughUnmatched` instead of
        /// `passthrough-unmatched`). The unknown key is silently
        /// ignored at runtime, so without this warning a typo would
        /// look like "the option doesn't work". --strict turns it
        /// into a hard exit 1.
        case unknownOptionKey = "unknown-option-key"
        /// A key or a table that config.toml does not have: a typo
        /// (`actoin-shell`, `[[bindigs]]`), with everything under a
        /// misspelled header lost with it. Known is what
        /// `ChordConfigSchema` declares, which is also what
        /// `--emit-schema` prints.
        case unknownKey = "unknown-key"
        /// Two or more user-named `[[bindings]]` rows share the same
        /// `name`. Both still load (chord doesn't enforce unique
        /// names) but `config --show --json` consumers and the `daemon
        /// --reload --dry-run` name-keyed diff can't tell them apart. Synth
        /// `binding-N` names (from rows without a user-supplied
        /// `name`) are exempt.
        case duplicateBindingName = "duplicate-binding-name"
        /// A key that is there with a value of another TOML type (e.g.
        /// `passthrough = "true"`, or `when-var = 3`). The value is not
        /// used, so without the warning it looks exactly like "the option
        /// had no effect". In a list, each such element is reported. For
        /// `apps` and `input-source` the row is dropped, because without
        /// the key it would fire everywhere.
        case fieldTypeMismatch = "field-type-mismatch"
        /// Reserved for future surface-area expansion (e.g.
        /// `[include]` cycles). Kept as a catch-all so a downstream
        /// consumer's match-exhaustion never breaks.
        case other = "other"
    }

    public let kind: Kind
    public let message: String
    public let source: Toml.SourceSpan?
    public let bindingName: String?

    /// Line-only view of `source` — the v3 wire field
    /// (`source_line`) and text renderers read this.
    public var sourceLine: Int? { source?.line }

    public init(
        kind: Kind, message: String,
        source: Toml.SourceSpan? = nil,
        bindingName: String? = nil
    ) {
        self.kind = kind
        self.message = message
        self.source = source
        self.bindingName = bindingName
    }

    public var description: String { message }
}
