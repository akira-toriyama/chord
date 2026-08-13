import Foundation

/// The domain model. Pure value types, intentionally free of any
/// AppKit / CoreGraphics / IOKit dependency — Core stays portable
/// and unit-testable.

public struct Modifiers: OptionSet, Hashable, Sendable, Codable {
    public let rawValue: UInt16
    public init(rawValue: UInt16) { self.rawValue = rawValue }

    // "Any side" modifiers — match either the left or right physical
    // key. Used by the legacy `cmd` / `opt` / `ctrl` / `shift` tokens
    // and by every event when the binding does not care about the
    // side (the common case).
    public static let cmd = Modifiers(rawValue: 1 << 0)
    public static let opt = Modifiers(rawValue: 1 << 1)
    public static let ctrl = Modifiers(rawValue: 1 << 2)
    public static let shift = Modifiers(rawValue: 1 << 3)
    public static let fn = Modifiers(rawValue: 1 << 4)

    // Side-specific modifiers. Required to express ZMK-style
    // `ULTRA_LL = rctrl + ralt + rshift` patterns, where the
    // strict-right semantics carry the design intent. A binding
    // that sets, say, `.rctrl` matches when the right Control key
    // is held AND the left one is NOT. A binding that sets both
    // `.lctrl` and `.rctrl` matches when both are held.
    public static let lcmd = Modifiers(rawValue: 1 << 5)
    public static let rcmd = Modifiers(rawValue: 1 << 6)
    public static let lopt = Modifiers(rawValue: 1 << 7)
    public static let ropt = Modifiers(rawValue: 1 << 8)
    public static let lctrl = Modifiers(rawValue: 1 << 9)
    public static let rctrl = Modifiers(rawValue: 1 << 10)
    public static let lshift = Modifiers(rawValue: 1 << 11)
    public static let rshift = Modifiers(rawValue: 1 << 12)

    /// `hyper` is the colloquial name for cmd+ctrl+opt+shift — the
    /// "no-one ever uses this combination" modifier popularised by
    /// Karabiner-Elements. Treated as a sugar over the four
    /// any-side flags when parsing config, never as a separate bit.
    public static let hyper: Modifiers = [.cmd, .opt, .ctrl, .shift]

    /// The four logical modifier categories, each as its
    /// `(any, left, right)` bit triple, in canonical order
    /// `[cmd, opt, ctrl, shift]`. Single source for [matches],
    /// [isStillHeld], and `Schema.modifierSides` so the per-category
    /// side logic can never drift between them. (`fn` is symmetric —
    /// no L/R split — and is handled separately by each caller.)
    public static let sideCategories: [(any: Modifiers, left: Modifiers, right: Modifiers)] = [
        (.cmd, .lcmd, .rcmd),
        (.opt, .lopt, .ropt),
        (.ctrl, .lctrl, .rctrl),
        (.shift, .lshift, .rshift)
    ]

    /// Does this BINDING constraint accept the given EVENT modifier
    /// set? `event` carries only side-specific bits (lcmd / rcmd /
    /// etc.) plus `fn` — those are what the tap actually observes.
    ///
    /// Per-category logic:
    ///   • Both `.lX` and `.rX` set on the binding  → both sides
    ///     must be held on the event.
    ///   • Only `.lX` set                          → left held,
    ///                                                right absent.
    ///   • Only `.rX` set                          → right held,
    ///                                                left absent.
    ///   • Only `.X` (any-side) set                → at least one
    ///                                                side held.
    ///   • Neither set                             → both sides
    ///                                                must be absent.
    ///
    /// `fn` is symmetric (no L/R variants) and matches strictly,
    /// *unless* the caller passes `ignoreFn: true` — the matcher
    /// uses that override for arrow / nav keys (macOS always tags
    /// them with `fn`, so a strict comparison would force every
    /// arrow binding to spell out `+ fn`).
    public func matches(event: Modifiers, ignoreFn: Bool = false) -> Bool {
        let categoriesOK = Modifiers.sideCategories.allSatisfy {
            matchCategory(any: $0.any, l: $0.left, r: $0.right, event: event)
        }
        if ignoreFn { return categoriesOK }
        return categoriesOK && self.contains(.fn) == event.contains(.fn)
    }

    /// Subset check tailored for v2 `hold-while` lifecycle: does the
    /// current OS-side mask `current` still satisfy every modifier
    /// requirement in `self`? Unlike [matches], this is permissive
    /// of extra modifiers — adding shift on top of a held cmd+opt
    /// must NOT clear a `hold-while = "cmd + opt"` variable.
    public func isStillHeld(in current: Modifiers) -> Bool {
        for cat in Modifiers.sideCategories {
            let needAny = self.contains(cat.any)
            let needL = self.contains(cat.left)
            let needR = self.contains(cat.right)
            let hasL = current.contains(cat.left)
            let hasR = current.contains(cat.right)
            if needL && !hasL { return false }
            if needR && !hasR { return false }
            // any-side ("cmd") requirement satisfied when either
            // side is held — releasing one side keeps it alive.
            if needAny && !needL && !needR && !hasL && !hasR {
                return false
            }
        }
        if self.contains(.fn) && !current.contains(.fn) { return false }
        return true
    }

    private func matchCategory(
        any: Modifiers, l: Modifiers, r: Modifiers,
        event: Modifiers
    ) -> Bool {
        let eL = event.contains(l)
        let eR = event.contains(r)
        let bAny = self.contains(any)
        let bL = self.contains(l)
        let bR = self.contains(r)
        if bL && bR { return eL && eR }
        if bL { return eL && !eR }
        if bR { return eR && !eL }
        if bAny { return eL || eR }
        return !eL && !eR
    }
}

/// What started the chord. Either a physical key (identified by its
/// CGKeyCode-equivalent UInt16) or a mouse input (button or scroll
/// direction). String names parse to / from this in
/// [InputParser](InputParser.swift).
///
/// `.anyKey` is the wildcard trigger used by `[[fallbacks]]` rows:
/// it matches every keyboard keyDown event whose modifier mask
/// satisfies the binding constraint. By contract, the parser only
/// produces `.anyKey` when called from the fallback-parsing path —
/// using `*` inside a regular `[[bindings]]` row is rejected, so
/// `[[bindings]]` can never accidentally swallow every key.
public enum Trigger: Hashable, Sendable {
    case key(UInt16)
    case mouseButton(MouseButton)
    case scroll(ScrollDirection)
    case anyKey
    /// chord 0.9.0+: fires when the OS-side modifier mask **enters**
    /// the binding's required mask (transition `prev !satisfied →
    /// current satisfied`). Optional `onUpAction` fires on the
    /// reverse transition (`current → !satisfied`). Used to attach
    /// effects to bare modifier chords (e.g. "play a tone when
    /// ULTRA_LL is pressed").
    case modifiersOnly
    /// Vendor-defined HID "original key" (vkey). The keyboard firmware
    /// (canon `&vkey <id>`) sends a 1-byte selector over a vendor HID
    /// report; chord reads it via [VKeyHIDSource] and matches it here.
    /// A binding selects one via `input = "<alias>"` where the alias
    /// resolves through `[v-key-aliases]` to this id. vkeys carry no OS
    /// modifiers, so a vkey binding's `modifiers` is always empty — but
    /// `apps` / `when-var` / `onUp` all work exactly like any binding
    /// (vkey events flow through the normal Matcher + down/up path).
    case vkey(UInt8)
    /// Wildcard counterpart to [anyKey] for the vendor-HID path: matches
    /// any `.vkey` event not already handled. `[[fallbacks]]` only
    /// (parser produces it solely from the fallback path), via the
    /// reserved `input = "v-key"` literal — the single-sound "undefined
    /// vkey" feedback bucket.
    case anyVKey
}

public enum MouseButton: Int, Hashable, Sendable, Codable, CaseIterable {
    case left = 0
    case right = 1
    case middle = 2
    case side1 = 3  // commonly the "back" button
    case side2 = 4  // commonly the "forward" button
    case other5 = 5
    case other6 = 6
    case other7 = 7

    /// The button's one name — the spelling `action-mouse` accepts, the
    /// `trigger.name` the wire schema emits, and the `--watch` log's word.
    ///
    /// `input = "mouse.back"` / `"mouse.forward"` still parse (they predate
    /// this and stay), but they are `input`-grammar conveniences, not second
    /// names for the button: `mouse.back` resolves to `side1` and every
    /// surface downstream says `side1`. `action-mouse` therefore takes the
    /// canonical name only — a new surface has no legacy to carry.
    public var name: String {
        switch self {
        case .left: return "left"
        case .right: return "right"
        case .middle: return "middle"
        case .side1: return "side1"
        case .side2: return "side2"
        case .other5: return "other5"
        case .other6: return "other6"
        case .other7: return "other7"
        }
    }

    /// Inverse of [name]. `nil` for anything outside the canonical set —
    /// including the `back` / `forward` input-grammar spellings.
    public init?(name: String) {
        guard let match = MouseButton.allCases.first(where: { $0.name == name })
        else { return nil }
        self = match
    }
}

public enum ScrollDirection: String, Hashable, Sendable, Codable {
    case up, down, left, right
}

/// chord 0.9.0+: how a binding reacts to macOS autorepeat events
/// while the trigger key is held down. The OS sends an unbounded
/// stream of `keyDown` events with the autorepeat flag set; without
/// this strategy a long press on a `action-shell` binding would
/// invoke the shell over and over.
public enum RepeatStrategy: String, CaseIterable, Hashable, Sendable, Codable {
    /// Fire the action on every repeat. Default for backward
    /// compatibility (pre-0.9.0 chord had no concept of repeats).
    case fireEach = "fire-each"
    /// Fire on the first key-down only, swallow repeats (still
    /// consumed — the OS never sees them). Use for shell actions
    /// that shouldn't run on every typematic tick.
    case ignore
    /// Fire on the first key-down only, let repeats reach the OS.
    /// Niche — the OS never saw the original down, so apps may
    /// receive `keyDown` without a paired up. Use carefully.
    case passthrough
}

/// What chord does when a binding matches.
public enum Action: Hashable, Sendable {
    /// Post a synthetic key event. `keys` is the key + modifiers to
    /// emit; the original event is swallowed so the user does not
    /// see both.
    case keys(Modifiers, UInt16)
    /// Run a shell command. The command inherits chord's env plus a
    /// few `CHORD_*` variables describing the triggering event.
    case shell(String)
    /// Absorb the input and do nothing. Useful for disabling a key
    /// inside a specific app.
    case noop
    /// Mutate the controller's state store. Subsequent events whose
    /// binding carries a [Condition.variable] predicate consult that
    /// store to decide whether to fire. A `value` of `0` is the
    /// cleared sentinel — `Condition.variable(name, equals: 0)`
    /// effectively asks "variable is unset". The binding still
    /// consumes the event (Karabiner-style leader keys swallow their
    /// trigger so the OS never sees the j of cmd+opt+j).
    case setVariable(name: String, value: Int)
    /// chord 0.9.0+: flip a variable between 0 and 1 on each press.
    /// Sourced from `action-toggle-var = "name"`. Implementation:
    /// Controller reads the current value at key-down and writes
    /// `1 - current` (any non-zero becomes 0). Hold-while /
    /// hold-while-timeout do not apply (the lifecycle is "until next
    /// toggle"). Single, value-less variant — `action-set-value` is
    /// rejected for this action.
    case toggleVariable(name: String)
    /// chord 3.0.0+: while the trigger is held, pin the cursor and turn
    /// pointer motion into scroll events. The only action with a
    /// *duration* — it opens a mode on key-down and closes it on the
    /// paired key-up. Intercepted by the Controller (which owns the
    /// [MotionSource]) rather than handed to the dispatcher, for the same
    /// reason the state-mutating actions above are: the thing being
    /// mutated is App-layer state, not an OS effect.
    case dragScroll(DragScrollSpec)
    /// chord 3.1.0+: post a real mouse button, following the trigger's
    /// press — down opens it, the paired up closes it. The SECOND action
    /// with a duration, and it exists as one for the reason drag-scroll's
    /// does not apply to a click: a button that only ever went down-and-up
    /// instantly could not drag, and drag-and-drop is the majority of what
    /// a remapped left button is for. Intercepted by the Controller (which
    /// owns the held-button ledger) rather than handed to the dispatcher,
    /// same as [dragScroll] and the state-mutating cases above.
    case mouse(MouseActionSpec)

    /// Stable wire/log discriminator for this action — the single
    /// source for the `action.kind` string emitted by the schema
    /// ([Schema.wireAction]) and the `--watch` log
    /// ([Controller.describeAction]). Adding an `Action` case is a
    /// compile error here until its string is assigned.
    public var kindString: String {
        switch self {
        case .keys: return "keys"
        case .shell: return "shell"
        case .noop: return "noop"
        case .setVariable: return "set-variable"
        case .toggleVariable: return "toggle-variable"
        case .dragScroll: return "drag-scroll"
        case .mouse: return "mouse"
        }
    }
}

/// Predicate gate evaluated against the controller's state snapshot.
///
/// Grammar:
///   * `.variable(name, equals:)` — single-variable equality (v2)
///   * `.conjunction([Condition])` — AND of N conditions (chord 0.9.0+).
///     Used by the `when-vars = { a = 1, b = 2 }` inline-table form.
///
/// OR / NOT are deliberately out of scope — they tip the predicate
/// language toward a real expression grammar, which the canon
/// migration's use cases do not need. Add cases (not enum values)
/// as the surface grows; renaming a case is a v3 schema bump.
public enum Condition: Hashable, Sendable {
    case variable(name: String, equals: Int)
    indirect case conjunction([Condition])
}

/// One binding: trigger + modifiers + optional app scope → action.
///
/// Carries `inputRaw` / `actionRaw` / `aliasName` / `sourceSpan`
/// metadata alongside the runtime fields. The matcher ignores
/// them; the `chord config --show --json` serialiser
/// ([Schema.swift](Schema.swift)) needs them to round-trip a config
/// faithfully (preserve user-typed strings, attribute warnings to
/// source lines, surface alias usage).
public struct Binding: Hashable, Sendable {
    public var name: String
    public var trigger: Trigger
    public var modifiers: Modifiers
    /// Bundle-id glob patterns. `nil` = match everywhere.
    /// `["*"]` is treated identically to `nil`.
    /// Exclusion via `!com.example`; any exclusion wins.
    public var apps: [String]?
    /// chord 0.9.0+: input-source-id glob patterns
    /// (e.g. `"com.apple.keylayout.US"`, `"com.apple.inputmethod.Kotoeri.*"`).
    /// `nil` = no filter. Same `!`-prefix exclusion semantics as `apps`.
    /// The Controller resolves the current source via Carbon TIS and
    /// the Matcher applies the glob check during `find(_:)`.
    public var inputSource: [String]?
    public var action: Action

    /// Additional actions that fire on the same key-down, in order,
    /// right after `action`. Karabiner's `to`-array shape: a single
    /// chord can run a shell command AND post keys on one press.
    /// chord's bounded form of that is the `action-shell` +
    /// `action-keys` pair on one binding — the shell becomes `action`
    /// (it runs first) and the keys land here. Empty for the common
    /// single-action binding. `setVariable` / `noop` never combine, so
    /// every element is `.shell` or `.keys`.
    public var extraDownActions: [Action]

    /// Optional state-gate. When non-nil, the matcher consults the
    /// controller's variable snapshot and skips this binding when
    /// the predicate is false. `nil` = the binding fires whenever
    /// trigger + modifiers + apps match (pre-v2 behavior).
    public var condition: Condition?

    /// Optional second action that fires on the matching key's
    /// release. The primary `action` fires on key-down as usual;
    /// `onUpAction` fires on the paired key-up. The OS never sees
    /// the original down or up (both consumed) — same contract as
    /// any other consumed binding, extended to the up half.
    /// Meaningful only for `Trigger.key(_)` / `Trigger.mouseButton(_)`
    /// triggers; ignored for scroll.
    public var onUpAction: Action?

    /// Modifier mask tying a variable's lifecycle to a held mod set.
    /// When all modifiers in this mask have left the OS-side flag
    /// state, the controller clears every variable this binding set.
    /// `nil` = no auto-clear via modifier release. Mutually exclusive
    /// with [holdWhileTimeoutMs] — the parser drops the binding when
    /// both are set. Only meaningful when `action`
    /// is `.setVariable`.
    public var holdWhile: Modifiers?

    /// Inactivity timeout (milliseconds) tying a variable's lifecycle
    /// to "no relevant input within N ms". The timer is scheduled
    /// when `Action.setVariable` fires and reset every time a binding
    /// gated on the same variable fires (B-α "reset-on-use" semantics,
    /// matches Vim's `timeoutlen`). On timer expiry the controller
    /// clears the entry. `nil` = no timeout. Mutually exclusive with
    /// [holdWhile].
    ///
    /// Designed for keyboards whose firmware emits modifier chords
    /// atomically (ZMK macros, Karabiner complex_modifications):
    /// the modifier flag drops between primary keys so `holdWhile`
    /// would clear the variable before the next primary arrived.
    /// Timeout-based lifetime sidesteps that constraint entirely.
    public var holdWhileTimeoutMs: Int?

    /// chord 0.9.0+: when true, the binding fires its primary action
    /// (currently only `action-shell` allowed) AND lets the original
    /// event flow through to the OS. Replaces the v0.4.0 workaround of
    /// posting `action-keys` with the same input as a re-send.
    /// pendingUps registration is also skipped (no paired down/up to
    /// reconcile — the OS sees both halves natively).
    public var passthrough: Bool
    /// chord 0.9.0+: per-binding strategy for typematic autorepeat
    /// events on the trigger key. Default `.fireEach` keeps the
    /// pre-0.9.0 behaviour (every repeat invokes the action).
    public var repeatStrategy: RepeatStrategy

    /// Inter-key delay (milliseconds) inserted BETWEEN consecutive
    /// keystrokes of a multi-key `action-keys` array (primary +
    /// [extraDownActions]). `nil` = post back-to-back (the default).
    /// Meaningful only when there are ≥2 keys to post; a single
    /// keystroke has no inter-key gap, so the delay is a no-op there.
    /// The paced posting runs off the tap thread (see
    /// `ActionDispatcher.postKeysSequence`) so the inter-key sleeps
    /// never block input. ZMK `&macro` `wait-ms` analogue — for fast
    /// apps (terminals / editors / games) that drop zero-interval
    /// synthetic keys.
    public var actionKeysDelayMs: Int?

    // — metadata (read by Schema.swift, not by Matcher) —

    /// Original `input = "..."` string as the user wrote it. Kept
    /// verbatim so the JSON form can expose `input.raw` for human
    /// display and so `config --show` text output mirrors the file.
    public var inputRaw: String
    /// Original `action-shell = "..."` / `action-keys = "..."`
    /// string. `nil` for `action-noop`.
    public var actionRaw: String?
    /// When the user wrote `action-shell = "@name"`, this is `name`
    /// (without the `@`) and `action` holds the resolved body. `nil`
    /// when no alias was used.
    public var aliasName: String?
    /// 1-based line + column of the row's `[[bindings]]` /
    /// `[[fallbacks]]` header in the source config, when the TOML
    /// parser tracked it. `nil` if unavailable. (Per-FIELD locations
    /// exist only transiently, on the warnings.)
    public var sourceSpan: TOML.SourceSpan?

    /// Line-only view of `sourceSpan` — the v3 wire field
    /// (`source_line`) and text renderers read this.
    public var sourceLine: Int? { sourceSpan?.line }

    public init(
        name: String, trigger: Trigger, modifiers: Modifiers,
        apps: [String]?, action: Action,
        extraDownActions: [Action] = [],
        condition: Condition? = nil,
        onUpAction: Action? = nil,
        holdWhile: Modifiers? = nil,
        holdWhileTimeoutMs: Int? = nil,
        passthrough: Bool = false,
        repeatStrategy: RepeatStrategy = .fireEach,
        actionKeysDelayMs: Int? = nil,
        inputSource: [String]? = nil,
        inputRaw: String = "",
        actionRaw: String? = nil,
        aliasName: String? = nil,
        sourceSpan: TOML.SourceSpan? = nil
    ) {
        self.name = name
        self.trigger = trigger
        self.modifiers = modifiers
        self.apps = apps
        self.action = action
        self.extraDownActions = extraDownActions
        self.condition = condition
        self.onUpAction = onUpAction
        self.holdWhile = holdWhile
        self.holdWhileTimeoutMs = holdWhileTimeoutMs
        self.passthrough = passthrough
        self.repeatStrategy = repeatStrategy
        self.actionKeysDelayMs = actionKeysDelayMs
        self.inputSource = inputSource
        self.inputRaw = inputRaw
        self.actionRaw = actionRaw
        self.aliasName = aliasName
        self.sourceSpan = sourceSpan
    }
}

/// Snapshot of the controller's variable store, passed by value into
/// the matcher. Read on the tap thread without locks (the snapshot is
/// copied in; no contention). The map's identity (which keys exist)
/// equals the union of every variable ever assigned a non-zero value
/// since startup or the last `daemon --reload`; an unset key reads as 0.
public struct StateSnapshot: Hashable, Sendable {
    public let variables: [String: Int]
    public init(variables: [String: Int] = [:]) {
        self.variables = variables
    }
    /// Equality semantics: unset variable == 0. Lets a binding write
    /// `Condition.variable("wm", equals: 0)` to mean "wm is cleared".
    public func value(_ name: String) -> Int { variables[name] ?? 0 }
}

/// Whole-program configuration. The TOML file lands here.
public struct ChordConfig: Sendable {
    public struct Options: Sendable {
        public var passthroughUnmatched: Bool
        public var excludeApps: [String]
        /// When true (default), the strict `fn` comparison is skipped
        /// for arrow / nav keys (left / right / up / down / home /
        /// end / page_up / page_down / forward_delete). macOS always
        /// sets `NSEventModifierFlagFunction` on those events, so
        /// without this relaxation users would have to spell out
        /// `ctrl + fn - right` for every arrow binding.
        public var fnAutoArrows: Bool

        public init(
            passthroughUnmatched: Bool = true,
            excludeApps: [String] = [],
            fnAutoArrows: Bool = true
        ) {
            self.passthroughUnmatched = passthroughUnmatched
            self.excludeApps = excludeApps
            self.fnAutoArrows = fnAutoArrows
        }
    }

    public var options: Options
    public var bindings: [Binding]
    /// Document-ordered fallbacks evaluated AFTER every `[[bindings]]`
    /// row misses. Same shape as a binding, but the trigger may be
    /// `.anyKey` (the `*` wildcard). Intended for "play a sound
    /// when ULTRA_LL fires on an undefined key"-style feedback.
    public var fallbacks: [Binding]
    /// Named shell-command snippets. A binding whose `action-shell`
    /// is `@name` resolves to the body string here. Bodies are
    /// non-recursive (an alias body may not reference another alias).
    /// Argument passing IS supported since chord 0.9.0: `@name(arg1,
    /// "arg 2")` substitutes positional args into the body's `{{1}}`
    /// / `{{2}}` … placeholders (see Config+Alias.swift); a body with
    /// no placeholders keeps the pre-0.9.0 single-token `@name` form.
    public var actionAliases: [String: String]
    /// Named modifier-set aliases for `input = "…"` matching.
    /// Each entry is `name -> "mod1 + mod2 + …"`. A binding whose
    /// input contains an unknown token gets a second chance against
    /// this map; if found, the body is parsed as a modifier list and
    /// merged. Bare reference (no `@` prefix). Alias names must not
    /// collide with built-in modifier tokens (cmd/ctrl/shift/…) —
    /// such collisions are rejected at load with a warning.
    ///
    /// Use case: ZMK-style logical chord names like
    /// `ULTRA_LL = "rctrl + ralt + rshift"` keep `input` lines
    /// readable + searchable while the literal modifier composition
    /// stays a single source of truth.
    public var inputAliases: [String: String]

    public init(
        options: Options = .init(),
        bindings: [Binding] = [],
        fallbacks: [Binding] = [],
        actionAliases: [String: String] = [:],
        inputAliases: [String: String] = [:]
    ) {
        self.options = options
        self.bindings = bindings
        self.fallbacks = fallbacks
        self.actionAliases = actionAliases
        self.inputAliases = inputAliases
    }

    /// Conventional config path: `$XDG_CONFIG_HOME/chord/config.toml`
    /// or `~/.config/chord/config.toml`.
    public static var path: String {
        let env = ProcessInfo.processInfo.environment
        let base =
            env["XDG_CONFIG_HOME"]
            ?? (NSHomeDirectory() + "/.config")
        return base + "/chord/config.toml"
    }
}
