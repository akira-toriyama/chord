# CLAUDE.md

Guidance for working in this repository.

## Docs

English-only and code-first — follow the fleet
[doc-consistency policy](https://github.com/akira-toriyama/.github/blob/main/docs/doc-consistency-policy.md)
(no stored translations; truth lives in the code/CLI, docs point to it).

## What this is

`chord` — global keyboard + mouse hotkey daemon for macOS. Built
around one idea: **every binding is a chord of inputs**, where the
"notes" can be modifier keys, ordinary keys (incl. F13–F24), mouse
buttons (incl. side1/side2), or scroll-wheel deltas. Each chord
maps to one of four actions: post replacement keys, run a shell
command, absorb the input, or mutate a named state variable
(v2 — enables Karabiner-style leader-key modes).

Architectural sibling of
[wand](https://github.com/akira-toriyama/wand): Swift 6,
macOS 26+, three-layer hexagonal split. Difference from wand is
the trigger: chord is **discrete events + 1-tier state** — one
key-down / button-down fires immediately, but a binding may
optionally gate on a single named variable and another binding may
have set that variable on an earlier discrete event. wand is
*gesture sequences*. The state surface is intentionally narrow:
flat `[String: Int]` store, single-variable equality predicates,
no nested modes. Anything that needs a real state machine belongs
in wand (or Karabiner-Elements at the HID layer).

Implementation: chord uses **CGEventTap** rather than the older
Carbon `RegisterEventHotKey` API. That's what makes F21–F24 (no
Carbon virtual keycodes exist for those), mouse buttons, and
scroll-wheel events all bindable at the OS level. The cost is a
one-time Accessibility grant (plus a conditional Input Monitoring
grant for the opt-in v-key vendor-HID path — requested only when a
v-key binding is configured; see `VKeyHIDSource` /
`Controller.configDeclaresVKeys`).

## Build / run

```sh
swift build                  # compile (CommandLineTools works)
swift test                   # tests — needs Xcode (Swift Testing); fails on CLT
.build/debug/chord --help    # smoke test
.build/debug/chord config --validate
```

Same test-toolchain constraint as wand / facet — CommandLineTools
alone can't run tests (it ships neither XCTest nor Swift Testing);
full Xcode or CI covers them. `swift build` is the bar locally.

`@main enum ChordApp` lives in
[Sources/ChordApp/Main.swift](Sources/ChordApp/Main.swift) (NOT
top-level code in a `main.swift`) so the test target's
`@testable import` keeps working — it backs CLIDispatchTests' Swift
Testing coverage of the CLI. **Don't reintroduce a `main.swift` file** — same trap as
wand / facet / ws-tabs.

## Source-of-truth references

Two cross-cutting docs to consult before the layer-specific rules below:

- **[docs/glossary.md](docs/glossary.md)** — chord's canonical vocabulary:
  the dictionary that keeps one name per concept (no bare "alias" blurring
  input vs action, no "state-store" / "variables" mix, etc.). Each entry has
  a `Don't call it:` field — the basis for immediate NG words in PR review.
  **A code change that coins or renames a term updates it in the same PR**
  (see the PR template's glossary checkbox).
- **[docs/non-goals.md](docs/non-goals.md)** — the features chord
  **deliberately does not have**, each with its reconsideration trigger.
  Stops the recurring "should chord absorb this?" debate about neighboring
  projects (skhd / skhd.zig / Karabiner / ZMK).

Implementation tasks / roadmap live in the furrow tracker
([`akira-toriyama/projects`](https://github.com/akira-toriyama/projects)) —
the canon → §Roadmap board / task tracker.

## Non-obvious constraints — read before editing

### Layer rules (the spine of the project)

- **3 layers are non-negotiable**: `ChordCore` is pure logic (no
  AppKit / no CGEvent / no AX). `ChordAdapterMacOS` wraps the OS
  (CGEventTap, AX permission prompt, NSWorkspace frontmost
  tracking, CGEvent post) and is the *only* place those types
  appear. `ChordAdapterTest` is the synthetic counterpart for
  end-to-end matcher tests. Crossing layers always means there's a
  missing protocol.
- **`EventSource` is the seam**:
  [Sources/ChordCore/EventSource.swift](Sources/ChordCore/EventSource.swift)
  declares the protocol; the Controller only ever sees
  `EventSource`. Real vs synthetic is picked at app startup.
  Adding a new event-input strategy means a new `EventSource`
  conformer in an Adapter module — never a `#if` in Core.
- **`MotionSource` is the SECOND seam, and stays separate**
  ([Sources/ChordCore/MotionSource.swift](Sources/ChordCore/MotionSource.swift)).
  Relative pointer motion for `action-drag-scroll` only. It is not
  folded into `EventSource` because motion has neither of that
  protocol's properties: it never reaches the Matcher, and while
  armed every event is consumed unconditionally, so a consume/pass
  return value would be meaningless. See the drag-scroll section
  below.
- **EventSource is callback-based, NOT AsyncStream**. CGEventTap's
  callback fires on the tap's run loop and *must* return
  synchronously with the consume / pass decision. AsyncStream is
  the wrong shape for that path — by the time the consumer pulled
  an event, the OS would have already delivered it elsewhere.
  Don't "modernise" this seam.

### The consume / pass spine — DO NOT regress this

Every binding's reason to exist is that it *swallows* the original
event. Everything below depends on this contract:

- The decision is made **inside the tap callback**, synchronously,
  on the tap's run loop thread. The handler closure
  [Controller.handle(_:)](Sources/ChordApp/Controller.swift) is
  called inline from there.
- v2 extended the contract to **paired down/up consume**: when a
  down is swallowed, the corresponding up is too (tracked via the
  Controller's `pendingUps` table). The OS sees neither half.
  Without this pair, the OS would receive a "phantom" key-up for
  a key it never saw go down. See the "Key-up / paired consume"
  section below for the details.
- `ActionDispatcher.postKeys` posts synthetic events via
  `.cghidEventTap`, which means our own tap sees them on the way
  back in. To avoid an infinite loop the dispatcher tags every
  synthetic event with `EventTap.syntheticUserData` in
  `.eventSourceUserData`; the callback short-circuits these before
  they re-enter the matcher.
  ([Sources/ChordAdapterMacOS/EventTap.swift](Sources/ChordAdapterMacOS/EventTap.swift),
  [Sources/ChordAdapterMacOS/ActionDispatcher.swift](Sources/ChordAdapterMacOS/ActionDispatcher.swift))
- **`Matcher` is a value type** in
  [Sources/ChordCore/Matcher.swift](Sources/ChordCore/Matcher.swift).
  Don't bury mutable state in it — the tap-thread handler reads
  `Self.sharedMatcher` (a `nonisolated(unsafe)` slot guarded by
  `matcherLock`) and the main-actor Controller writes via
  `publishMatcher()`. The lock window is tiny on both sides; do
  NOT replace it with a queue or actor — the tap thread cannot
  await.
- **First-match wins**. Bindings are evaluated in `config.toml`
  document order. The matcher is intentionally not "best-match" —
  the user already ordered them.

### `chord config --show` and the chord.bindings.v4 schema

- **JSON output is the contract**, plain-text output is just for
  humans. The schema lives at
  [docs/schema/chord.bindings.v4.json](docs/schema/chord.bindings.v4.json)
  and is the authority — any wire-format change must update both
  [Sources/ChordCore/Schema.swift](Sources/ChordCore/Schema.swift)
  AND the schema file in the same commit, OR the consumer-facing
  contract drifts silently. The superseded v1 / v3 JSON files are
  kept under `docs/schema/` for history; **do not edit them** —
  point new work at v4. (No separate v2 file was ever published —
  the v1→v3 jump happened within the live schema; v4 is current.)
  Three registries have to move together when a
  `ConfigWarning.Kind` is added: the Swift enum, the v4 schema's
  `dropped.kind` enum, and the glossary table —
  `scripts/check-warning-kind-sync.sh` is the pre-build guard and
  `ConfigWarningKindSyncTests` the compiled one.
- **Consumer pinning guidance**: external repos integrating this
  schema should pin to a **tagged URL** (`…/v0.8.0/…`), not
  `…/main/…` — `main` moves under their feet, a tag does not.
  Stronger still: vendor the file into the consumer repo
  (`docs/external/chord.bindings.v4.json`). Mirror this advice in
  the schema's `description` field too (single source of truth
  for future consumers reading the schema cold).
- **Renaming any `ConfigWarning.Kind` raw value or any enum
  value in the schema (trigger.kind, action.kind, dropped.kind,
  side_requirement, modifier_token) is a schema major bump**
  (e.g. v4 → v5). Adding new values to those enums is forward-
  compatible if existing consumers treat unknown values gracefully
  — schema docs say so; honour it. (`action.kind = "drag-scroll"`
  was added this way and stayed on v4.)
- **stdout vs stderr separation is strict**: `config --show --json` puts
  JSON on stdout, every warning / log line on stderr.
  `chord config --show --json | jq …` must never break because chord
  printed a warning to the same stream.
- **`modifier_sides` is per-logical-modifier, not flat**. Reason:
  canon Q1-2 — keeps consumer code clean (checking "ctrl
  is held" is one field lookup, not an OR over `ctrl|lctrl|rctrl`).
  Don't flatten.
- **`apps: null` vs `apps: []` semantics**. `null` = user did not
  write `apps` (matches every app). `["*"]` is folded to `null` by
  the loader. `apps: []` (empty array) falls through to
  `Matcher.appsAllow`, which with no allowlist and no exclusion
  returns `false` — i.e. the binding never fires for any app. This
  is almost certainly a user mistake, not a useful zero-binding
  shape; flag it (TODO: warning kind) rather than treating it as
  configuration.
- **`dropped[]` is populated regardless of `--include-dropped`**;
  the flag only controls text rendering. Machine consumers always
  see drops.
- **`chord daemon --reload --dry-run` is a pure parser + differ** — it
  does NOT post the DNC notification, never touches the daemon's
  state. The diff is computed against the snapshot the running
  daemon writes to `/tmp/chord-loaded.json` on every
  `loadConfig`; if no snapshot exists (daemon never ran on this
  boot), every binding shows as "added" with a `note:` line
  explaining the situation. Bindings are matched by `name`, so
  re-numbering (line shifts from inserts above) never surfaces
  as a change — only semantic field deltas
  (`BindingsSchema.semanticallyEqual` ignores `index` /
  `source_line`).
- **`chord config --validate --json` reuses the same Document** and adds
  an optional `validation` block (`ok` / `strict` /
  `parsed_counts` / `dropped_count` / `warning_count` /
  `undefined_aliases`). `config --show --json` does NOT include this
  block — the field is documented as optional in the schema, so
  both emitters produce valid v4 documents. The `ok` flag already
  accounts for `--strict`, so a consumer just branches on
  `validation.ok` instead of re-computing from counts. Exit code
  matches `validation.ok` (0 vs 1).
- **Stable sort**: JSONEncoder uses `.sortedKeys`, so the output
  diff-friendly. Don't switch to insertion order.

### Aliases (the `[action-aliases]` and `[input-aliases]` tables)

The original v0.5 single `[aliases]` table was split in v0.6 into
**two tables with different semantics**:

- `[action-aliases]` → `@name` references in `action-shell` (was
  the original `[aliases]`)
- `[input-aliases]` → `$name` references in `input = "..."`
  (modifier-set naming, new in v0.6)

`[aliases]` is dead — do not reintroduce it; the v4 schema's
`ConfigWarning.Kind` values carry the new names
(`action-alias-non-string`, `input-alias-non-string`, etc.).
Rules:

- **Flat name → string lookup, per table**. Both accept only
  `string` values; anything else is dropped with a warning
  (`action-alias-non-string` / `input-alias-non-string`).
- **`[action-aliases]` applies to `action-shell` only**.
  `action-keys` is parsed through `InputParser` and treats `@name`
  as an unknown token (drops the binding via the existing
  parse-error path) — canon confirmed `action-keys` reuse is not
  needed.
- **`@name(args)` is supported since chord 0.9.0** — the alias
  body uses `{{1}}` / `{{2}}` placeholders, the call site supplies
  positional args. Malformed calls (missing args, unbalanced
  parens) surface as `action-alias-call-error`. The pre-0.9.0
  "single-token `@name` only" rule still applies when the body
  has no placeholders.
- **`[input-aliases]` rules**: names must NOT shadow built-in
  modifier tokens (`cmd`, `ctrl`, `shift`, `opt`, `fn`, plus
  L/R-prefixed variants) — collision yields
  `input-alias-shadows-modifier`. Bodies must be made of built-in
  tokens only — no nested alias references (= cycle-free by
  construction).
- **Undefined `@name` drops the binding with a warning** in the
  exact format canon asked for:
  ```
  warning: binding 'NAME' (config.toml:LINE) references undefined alias '@xyz'; binding dropped
  ```
  The `(config.toml:LINE)` suffix comes from `Toml.Row.span` — each
  `[[X]]` row `Toml.parse` returns is a `Toml.Row` carrying the
  `SourceSpan` of its header (swift-toml-edit 2.0.0). The line is
  resolved at parse time (`row.span?.line`) and threaded into the
  binding / warning as an explicit value; synthesized desugar rows
  inherit the originating row's line the same way. This replaced the
  old synthetic `__line__` dict key (`TOML.lineKey`), which every
  consumer had to skip and a user key could shadow — a typed `Row`
  field can't collide and rides on value-copy when a row is cloned.
  (#148 / #138-E.)
- The Controller startup / reload log line surfaces alias counts
  and `undefined-aliases=N` alongside the bindings / fallbacks /
  dropped totals — so a single `tail -f /tmp/chord.log` shows the
  full state of the config without re-running `config --validate`.

### Fallbacks (the `[[fallbacks]]` section)

- **Two-stage matching**: `Matcher.find` first walks `[[bindings]]`
  document-order first-match-wins, then on a miss walks
  `[[fallbacks]]` the same way. Stage 2 only fires when stage 1
  produces nothing.
- **`*` wildcard primary key is legal only in `[[fallbacks]]`**.
  The parser (`InputParser.parse(_:allowWildcard:)`) refuses `*`
  in regular `[[bindings]]` rows, so a single binding can never
  accidentally swallow every key. `Config.parse` flips the flag
  per-section.
- **`.anyKey` matches keyboard events only** — mouse and scroll
  events never satisfy a wildcard. Mouse fallbacks were
  considered for v1 and explicitly deferred (canon's
  v1 use case is keyboard-only).
- **Use case**: "play a sound when ULTRA_LL fires on an
  undefined key" — canon's effect-feedback that was
  previously hand-enumerated as 4 modsets × ~30 keys against an
  upstream daemon's hard-error dedup; one `[[fallbacks]]` row
  per modset now suffices.

### State machine (v2 — Karabiner-style leader keys)

- **The store is `ChordCore`'s `VariableStore`**
  ([Sources/ChordCore/VariableStore.swift](Sources/ChordCore/VariableStore.swift)),
  a `final class` wrapping a flat `[String: Entry]` behind its own
  `NSLock` (`@unchecked Sendable`). It is **owned by ChordCore but
  driven by the Controller** — a module-global
  `let variableStore = VariableStore(scheduler: DispatchStateScheduler())`
  in Controller.swift. (Extracted from the Controller's old
  file-private globals so the concurrency-sensitive logic is
  directly unit-testable.) Reads on the tap thread go through
  `variableStore.snapshot() -> StateSnapshot` (a value-typed copy
  of the dict taken under the lock); the Matcher consumes it via
  `Matcher.Event.state`. Writes go through
  `variableStore.set(name:value:holdWhile:timeoutMs:)`,
  `toggle(name:)` (atomic 0↔1 flip in a single lock window), and
  `extendTimer(name:)` (B-α reset-on-use). Every public method takes
  the lock for its whole body; the lock window never wraps a
  callback. **Don't replace it with an actor** — the tap thread
  cannot `await`.
- **Action.setVariable / Action.toggleVariable are intercepted by
  the Controller**, not the ActionDispatcher. State ownership
  belongs to the App layer (it drives the store); the Adapter has
  no legitimate reason to know about the variable store. The
  dispatcher's `case .setVariable` path is a debug-log no-op safety
  net for tests that exercise it directly.
- **An unset variable reads as 0**. `Condition.variable(_, equals: 0)`
  is the idiomatic "mode cleared" check. Writing 0 via
  `variableStore.set(...)` removes the entry — the dict doesn't
  accumulate zeroed keys.
- **`hold-while` is the lifecycle**. A binding's `action-set-var`
  with `hold-while = "cmd + opt"` ties the variable to that
  modifier mask: when the OS-side modifier state no longer
  satisfies the mask (via `Modifiers.isStillHeld(in:)`), the
  Controller forwards the flagsChanged event to
  `variableStore.clearStale(currentMods:)`, which clears the entry.
  Without `hold-while`, the variable persists until an explicit
  `action-set-value = 0` write.
- **`isStillHeld(in:)` is permissive of extras**. Distinct from
  `matches(event:)`: adding shift on top of held cmd+opt must NOT
  clear a `hold-while = "cmd + opt"` variable, because the user
  hasn't done anything to indicate "leave the mode". Strict-side
  bits (`.lcmd`, `.rshift`, …) require the exact side; any-side
  bits (`.cmd`) accept either.
- **Reload wipes everything** — `variableStore.reset()` (the state
  dict and its timers) plus the pending-up table. A reload may have
  dropped the binding that owned a variable, leaving an entry no one
  can clear (silent leak). Same policy as the config loader: reload
  = clean slate.
- **State is intentionally narrow**: single-variable equality
  (`Condition.variable`) OR an AND conjunction of equalities
  (`Condition.conjunction`, built from `when-vars = { a = 1, b = 2 }`,
  chord 0.9.0+) — still **no OR, no NOT, no nested modes**, and no
  state-emitting conditions (a binding can `set-variable` /
  `toggle-variable` OR gate on `when-var` / `when-vars`, but the
  gate predicate cannot itself mutate state). This matches the
  canon migration's actual leader-key use cases and keeps the
  parser surface bounded. Anything richer belongs in wand or in
  Karabiner.
- **`action-toggle-var` (`Action.toggleVariable`)** flips a variable
  between 0 and 1 on each press (any non-zero collapses to 0). Like
  `setVariable` it is intercepted by the Controller, not the
  dispatcher; it goes through `variableStore.toggle(name:)` so the
  read and write stay in one lock window. No hold-while / timeout
  applies — the lifecycle is "until the next toggle".

### Variable lifecycle — `hold-while-timeout` (chord 0.4.0)

- **`hold-while`** ties the variable to a held modifier mask. Only
  useful when the modifiers stay physically held at the OS level
  across keystrokes. Many programmable keyboards (ZMK macros that
  emit atomic strict-side chords; Karabiner complex_modifications)
  drop the modifiers between primary keys — `hold-while` would
  clear the variable before the next primary arrived. Verified by
  observing flagsChanged transitions of 1-2ms duration immediately
  after a `keyDown` on those setups.
- **`hold-while-timeout`** is the inactivity-timer
  lifecycle. `VariableStore` schedules timers through an injected
  `StateScheduler` protocol; the production `DispatchStateScheduler`
  uses a one-shot `DispatchSourceTimer` on a dedicated serial queue
  labelled `"chord.state.timer"` (qos `.userInitiated`). On expiry the
  store's private `timerFired(name:)` takes the lock and removes the
  entry. (This replaced the old `stateTimerQueue` / `sharedTimers` /
  `Controller.timerFired` / `cancelTimerLocked` Controller globals.)
  B-α "reset-on-use": every binding gated on the same variable calls
  `variableStore.extendTimer(name:)` before returning — sustained
  editing sessions don't time out.
- **Mutual exclusion**: a binding writing both `hold-while` and
  `hold-while-timeout` is dropped at parse time. They pick
  different lifecycles for the same variable.
- **Cleanup paths cancel timers**: reload (`VariableStore.reset()`),
  modifier release (`clearStale(currentMods:)`), explicit clear
  (`action-set-value = 0`, i.e. `set(...)` with value 0) all cancel
  the timer (private `cancelTimerLocked`) so a delayed fire doesn't
  mutate stale state.
- **No global default**. Each `action-set-var` binding declares
  its own timeout. Vim's `timeoutlen` global is a known pain
  point — different leaders have different ergonomics
  (window-management snap = fast, editing leader = slow).

### Key-up / paired consume (v2)

- **EventTap.mask now includes `keyUp` and the three `*MouseUp`
  variants** alongside the down events. `flagsChanged` was always
  in the mask; v2 routes it to the state-cleanup path via
  `EventKind.modifiersChanged` rather than dropping it at
  `makeInputEvent`.
- **B1 contract — implicit consume of paired up**: when the
  Controller consumes a down event, it registers the binding in
  the `pendingUps` table keyed by `Trigger` alone. When the up
  arrives, the table entry is taken and consumed (the OS never
  saw the down; sending the up alone would leave it in a
  phantom-key-up state). The binding's `onUpAction` fires at this
  point if present.
- **Keyed by Trigger alone, not (Trigger, Modifiers)**. The user
  may lift modifiers between the down and the up (releases `cmd`
  before releasing `j`); the up event then carries a different
  modifier mask than the down. Matching on trigger alone keeps
  the pair coherent.
- **`onUpAction` is optional**. A binding with only a primary
  action still gets paired-up consume — the up is swallowed even
  without an `action-*-on-up` declaration, again for B1
  coherence.
- **`EventKind.modifiersChanged` never reaches the matcher**.
  The Controller branches on `event.kind` before consulting the
  matcher and routes flagsChanged events directly to
  `variableStore.clearStale(currentMods:)`. The matcher only ever
  sees `.down`. (Up events go through the pending-ups path, never
  the matcher.)

### Drag-scroll (chord 3.0.0+ — the one continuous-pointer feature)

`action-drag-scroll = true` pins the cursor and turns pointer motion
into scrolling for the length of a press. It is the **only action with
a duration**, which is where all its constraints come from.

- **A SECOND CGEventTap, not a wider mask on the first**
  ([Sources/ChordAdapterMacOS/MotionTap.swift](Sources/ChordAdapterMacOS/MotionTap.swift)).
  Motion is high-rate (~96/s measured) and a tap in the mask makes the
  WindowServer round-trip every one of those through chord. So the
  motion tap is (a) **created only when the config declares a
  drag-scroll binding** (`Controller.maybeStartMotionSource`, gating on
  `configDeclaresDragScroll()` — the same shape as
  `maybeStartVKeySource`) and (b) **`tapEnable`d only while the trigger
  is held**. A keyboard-only config pays nothing; a drag-scroll config
  pays nothing between drags. Don't "simplify" this by adding
  `mouseMoved` to `EventTap.mask`.
- **Consuming motion does NOT stop the cursor.** The WindowServer moves
  the pointer from the HID stream, upstream of the session tap. The
  cursor is held still by `CGWarpMouseCursorPosition` back to the
  anchor on every event. Measured: 100 warps with the mouse physically
  still produced **0** tap-visible `mouseMoved`, so the warp cannot
  feed itself and the deltas stay the true hardware deltas.
- **Warp, NOT `CGAssociateMouseAndMouseCursorPosition(false)`.**
  Disassociation is process-external global state — a crash mid-drag
  would leave the user's pointer dead until logout. A crash mid-warp
  just stops warping.
- **The mode is Controller-owned**, like `setVariable` / `toggleVariable`
  and for the same reason: the thing with a lifetime is App-layer
  state, not an OS effect. `ActionDispatcher`'s `.dragScroll` case is a
  logging no-op safety net.
- **Session keyed by the EVENT's trigger, not the binding's** — a
  `[[fallbacks]]` row carries `.anyKey` while its release arrives as a
  concrete `.key(code)`. Same reason `pendingUps` is keyed that way.
- **Every wedge exit matters more than the feature.** A mode that
  outlives its trigger pins the cursor with nothing the user can press.
  Five ways out, and all of them are load-bearing: the paired release;
  the `action-drag-scroll-max-ms` watchdog (default 30s — bounds a
  release edge that never arrives, e.g. an unplugged dongle); reload;
  `daemon --pause`; daemon stop. `handleKeyUp` closes the mode
  **unconditionally, before it even looks at the pending-up table** —
  neither the entry's presence nor its action can be trusted to decide
  it. A reload between the down and the up clears the table, and an
  autorepeat that re-matched to a *different* binding (frontmost app
  changed, gate variable flipped) overwrites the entry; both used to
  leave the cursor pinned until the watchdog. `stopDragScroll` is
  scoped by trigger, so a release owning nothing is a no-op.
  `chord query --status` reports `drag_scroll` so a wedge is
  diagnosable from outside.
- **The mode has ONE writer thread: main.** The tap callback, the
  vkey run-loop source and the `@MainActor` control paths already run
  there, and the watchdog hops to it explicitly (`onMain`). Firing on
  the timer's own queue instead let a disarm land on a *successor*
  session — live in the table, capturing nothing. `dragScrollLock`
  remains, because `dragScrollStatus()` is answered off-main on the
  query socket's queue.
- **A drag-scroll binding whose motion source never installed does
  not consume.** `maybeStartMotionSource` records success/failure
  (`setMotionAvailable`); `startDragScroll` returns `false` when the
  capture is missing and `handle` relays the event. Swallowing a key
  for an action that provably cannot run — while `query --status`
  names a mode owning nothing — is worse than not binding it.
- **Autorepeat must not re-anchor.** `startDragScroll` is idempotent
  per trigger; re-latching the anchor on every typematic tick would
  walk the pin across the screen.
- **Motion short-circuits the matcher, so it also bypasses
  `extendTimer`.** `handleMotion` extends the timer of the variable a
  drag-scroll binding is gated on (throttled to 250 ms), or a long drag
  under a `hold-while-timeout` gate would cut itself off mid-scroll.
- **Sub-pixel residual is carried** across events
  (`DragScrollAccumulator`), which is the only reason
  `action-drag-scroll-speed < 1` works at all. The axis filter
  **discards** the unused axis rather than banking it.
- **Parse-time refusals** (all `drag-scroll-parse-error`): a trigger
  with no paired release (`scroll.*`, modifiers-only), `passthrough`,
  any other `action-*` on the row — **the `-on-up` halves included,
  since the release they fire on is the same edge that closes the
  mode** — the `action-drag-scroll-on-up` spelling, orphan
  `action-drag-scroll-*` tuning. Each one would otherwise be a runtime
  wedge or a silent no-op. The clash sweep is derived from
  `ChordConfigSchema.actionUnionFields() + onUpFields()`, so a newly
  added action key is covered without editing the sweep.
- **`parseDragScrollAction` must stay FIRST in `parseAction`.** It is
  the mutual-exclusion sweep, so it only gets to report a clash by
  running before every branch that can return — the native-action
  desugar (`action-spotlight` / `-screenshot` / `-mission-control`)
  included. Behind that block, `action-drag-scroll` was silently
  discarded and the row loaded as a plain keystroke.
- **Not a gesture, and that boundary is written down**:
  [docs/non-goals.md](docs/non-goals.md) §7. chord may convert a delta
  it is already receiving into one immediate effect; the moment two
  deltas must be compared, it belongs to wand.

### `[battery]` (chord 3.1.0+ — the split battery watch)

One table, no bindings: run `action-shell` once per keyboard half when
the level the Imprint dongle reports first reaches `threshold`. The
user-facing shape is in the README; what follows is what must not
regress.

- **The wire is canon's, not ours.** Report ID `0x21` on usage page
  `0xFF31`, body `{source, level}` (canon `patches/zmk/vkey-report.patch`,
  `zmk_hid_split_battery_report`; measured on the USB line 2026-09-24).
  `source` is the dongle's peripheral slot index — which physical half
  it is must be established on the hardware, which is why chord passes
  it through as `CHORD_BATTERY_SOURCE` and names no side. `level == 0`
  is a disconnected half: ZMK's central pushes it on every peripheral
  disconnect (`split/bluetooth/central.c`), the dongle's own boot
  produces one per half, and it reaches the host as an ordinary report.
- **`VKeyHIDSource` routes by report ID; it decides nothing.** `0x20`
  → the v-key sink, `0x21` → the battery sink, both bytes-only. The sinks
  are (re)set on every `start()` — the Controller calls it on every
  config load — so a `[battery]` table added by a reload after the
  source was installed for v-keys still gets its sink. Every level is
  `log.line`d (not debug-gated): it changes a few times an hour and the
  log is the only place the levels are visible.
- **The decision is `BatteryThresholdTracker` (ChordCore, pure,
  tested).** One announcement per source per discharge: latch on the
  crossing, re-arm only at `threshold + rearmMargin` (5). `0` and
  `> 100` are not readings — they neither announce nor re-arm.
  Carried across config loads (`retuned(to:)`): the file watcher
  reloads on every save, so the latches survive unless the threshold
  moved — an unrelated edit must not re-announce a half that is still
  low.
- **Reports arrive on change only.** A half notifies only when its
  level changes and stops sampling after 30 s idle
  (`CONFIG_ZMK_IDLE_TIMEOUT`), so a crossing surfaces at the next
  change — a keyboard draining unused is silent until it is used.
  Don't add a poll: there is nothing on the host side to poll.
- **The source is armed when the config declares v-keys OR
  `[battery]`** (`maybeStartVKeySource`), so a battery-only config is
  prompted for Input Monitoring exactly like a v-key one.
- **Not gated by `daemon --pause`.** Pause suspends input handling; a
  half running flat is worth hearing about while paused.
- **chord draws nothing** ([docs/non-goals.md](docs/non-goals.md) §6):
  the notification is `action-shell`'s job (`terminal-notifier` in the
  README), fired through `ActionDispatcher.dispatchShell` with
  `CHORD_BATTERY_SOURCE` / `CHORD_BATTERY_PERCENT` laid over the usual
  env. `@name` resolves against `[action-aliases]` with the binding
  resolver — one resolver, one table.
- **Parse is all-or-nothing** (`Config.parseBattery`): `threshold`
  (1–100) and `action-shell` (non-empty) are both required; any defect
  is a `battery-invalid` (or the existing type / alias kinds) and the
  whole table is `nil`; a wrong shape (`[[battery]]`, `battery = 5`)
  is the same kind. Bindings are never affected. `[battery]` is not
  part of the `chord.bindings.v4` document (bindings only), so
  `daemon --reload --dry-run` does not diff it; `config --show` (text)
  prints it. In `dropped[]` only `battery-invalid` carries
  `section = "[battery]"` — the shared kinds raised from the table
  (`unknown-key`, `field-type-mismatch`, `undefined-action-alias`)
  come out as `"[[bindings]]"`, the hand-coded map's pre-existing gap
  that `[options]` shares; the message names the section.

### Configuration

- **`config.toml` at the repo root is the source-of-truth
  template**. Users `curl` it into `~/.config/chord/config.toml`
  (see [README.md](README.md) Configuration section).
  **The app only reads it** — never writes, never auto-generates
  an example, never persists runtime overrides. Same policy as
  wand / facet: the file is the only thing the user has to look
  at to know what chord will do.
- **There is no settings GUI** — by design. Don't propose adding
  NSPanel-based preferences. Every option lives in one TOML file.
- **Per-binding failures are non-fatal**. A binding whose `input`
  fails to parse, or whose `action-*` is malformed, is **dropped
  with a warning** rather than rejecting the whole config. A typo
  can never silence a working binding elsewhere in the file.
  `chord config --validate` is the explicit verification path
  (`--strict` exits 1 if anything dropped).

### TOML parser

- **TOML parsing is delegated to swift-toml-edit's `Toml` module**
  (Sill-1 — the family's one TOML implementation).
  [Sources/ChordCore/TOML.swift](Sources/ChordCore/TOML.swift) is now a
  thin shim: `@_exported import Toml` + `public typealias TOML = Toml`,
  so existing `TOML.parse` / `TOML.Value` references resolve unchanged.
  The former hand-rolled parser (ported from wand's `parseTOMLSubset`)
  was retired when chord moved onto swift-toml-edit (sill 0.11.0 era).
- **Inline tables ARE supported** and chord relies on them:
  `when-vars = { a = 1, b = 2 }` (`[when]` conditions — Config+Condition.swift)
  and `[[remap]] map = { … }` (Config+Remap.swift) both decode
  `Toml.Value.table`. New `.toml` surface is bounded by swift-toml-edit's
  full TOML 1.0 support, not a local parser budget.

### Modifiers (the L/R question)

- **`Modifiers` is a UInt16 OptionSet with two layers**: the
  any-side bits (`.cmd` / `.opt` / `.ctrl` / `.shift` / `.fn`)
  match either physical side; the side-specific bits (`.lcmd` /
  `.rcmd` / `.lopt` / `.ropt` / `.lctrl` / `.rctrl` / `.lshift` /
  `.rshift`) require the explicit side.
- **Events carry ONLY side-specific bits**, never the any-side
  ones — that's the contract `EventTap.readModifiers` upholds by
  reading the device-dependent NX_DEVICE\* bits out of the
  CGEventFlags raw value (`0x00000008` for lcmd, etc., per
  `IOKit/hidsystem/IOLLEvent.h`). When the OS sets only the
  abstract mask (rare; some software keyboards), the adapter
  picks left as the default so any-side bindings still fire
  without spuriously matching strict-left bindings.
- **Matching is predicate-based** (`Modifiers.matches(event:)`),
  NOT `==`. Per category:
  - both `.lX` and `.rX` on the binding → both sides held
  - only `.lX` → L held, R absent
  - only `.rX` → R held, L absent
  - only `.X` (any) → at least one side held
  - neither → both must be absent

  Tests pin the contract in
  [Tests/ChordCoreTests/MatcherTests.swift](Tests/ChordCoreTests/MatcherTests.swift)
  — especially `testUltraLLPattern`, which encodes the ZMK
  ULTRA_LL parity the canon migration is built on.
- **When posting synthetic keys**, the dispatcher sets the
  abstract mask (`.maskCommand` etc.) AND the device-dependent
  bit only when the binding requested a specific side. A plain
  `action-keys = "cmd - c"` posts with the device-dependent bits
  clear so receiving apps see "either-side cmd" — the way the
  user wrote.

### Keycodes (the F13–F24 question)

- F1–F20 use Apple's documented `kVK_F1…kVK_F20` constants.
- F21–F24 have **no** kVK constants — Apple has never assigned
  them. The values in
  [Sources/ChordCore/KeyCodes.swift](Sources/ChordCore/KeyCodes.swift)
  are the unassigned slots that Karabiner-Elements / firmware
  remappers conventionally emit for HID usages 0x70–0x73, which is
  the de-facto convention macOS keyboards use today (ZSA
  Moonlander, custom QMK builds, etc.).
- A keyboard that physically lacks F21–F24 won't reach those
  bindings — that's correct, not a bug. The escape hatch is the
  `keycode-NN` form (raw `CGKeyCode`), so any vendor-specific
  media key still binds.

### Logging

- **The logger is sill's `LogKit`** — chord holds no logger of its
  own. The process-wide `log` (`Log(app: "chord")`) is declared in
  [Sources/ChordCore/Logging.swift](Sources/ChordCore/Logging.swift)
  so the Adapter and App modules reach it without crossing layer
  rules. Two levels: `log.line` (always on) and `log.debug` (only
  while `CHORD_DEBUG` is set — presence is the signal, read once at
  launch; run.sh sets it, a brew / raw launch stays quiet).
- **Both write to `/tmp/chord.log`**; with `CHORD_DEBUG` both also
  mirror to stderr so foreground users see events live. The file is
  held open `O_APPEND`, so the daemon and a CLI client interleave
  whole lines, and an `rm /tmp/chord.log` under a running daemon is
  recreated on the next line. A logging change that every app would
  want goes to sill, not here.
- **Use `log.debug` liberally** in EventTap / dispatch hot paths.
  It costs one bool check when disabled (the message is an
  autoclosure, never built). Skip per-mouseMoved logging — the
  drag-scroll motion tap fires ~96×/s, too often even with the gate.
- **`WatchLog` is chord's own channel, not a log level**
  ([Sources/ChordCore/WatchLog.swift](Sources/ChordCore/WatchLog.swift)):
  the per-event stream `daemon --watch` tails. The file's existence is
  the subscription, so it must never be created by the daemon — which
  is exactly what LogKit's logger does. Don't fold it into `log`.

### Debugging — how Claude Code observes a running daemon

chord is **headless** (`LSUIElement`, no Dock icon, no window).
The agent cannot "look at the screen" to see what it's doing — so
the daemon is built to be debuggable entirely from the terminal.

1. **Run in the foreground with `CHORD_DEBUG=1`** so events stream live:
   `CHORD_DEBUG=1 .build/debug/chord`. This turns `log.debug` on and
   mirrors every log line to stderr in addition to `/tmp/chord.log`.
2. **Tail the log** from a second shell: `tail -f /tmp/chord.log`.
   This is the single source of observability — there is nothing
   else to inspect.
3. **Interpret the trace.** A successful binding logs, in order:
   ```
   event-tap: installed (mask=0x…)
   config startup: N bindings loaded, 0 dropped
   dispatch.keys: "screenshot" → mods=12 code=21
   ```
   The `dispatch.*` line missing means the matcher found nothing
   — re-check the `input` field's modifier mask vs. what the OS
   sees (use `CHORD_DEBUG=1` and trigger the chord).
4. **Check config** with `chord config --validate` (exit 0 + binding
   count, or exit 1 when config.toml does not parse). The
   `chord config --doctor` form additionally reports Accessibility
   status and whether the daemon is currently running.

**AX grant after rebuild:** `swift build` ad-hoc re-signs the
binary, which can drop the Accessibility grant — the symptom is
`event-tap: tapCreate failed` in the log and no bindings fire.
Re-grant in System Settings, or use the persistent cert
(`setup-signing-cert.sh`) so the grant survives. Use
`pgrep -lf chord` to see what's running and `./stop.sh` to clear
stray instances before relaunching.

### `chord daemon --resign` and the brew-sandbox signing trap

- **Homebrew's build sandbox blocks `security` from touching the
  user's login keychain** — confirmed via brew source spelunk
  (`Library/Homebrew/sandbox.rb`) + the v0.3.x install logs (sign-id
  resolved to `-` despite the cert existing in the user's keychain).
  There is **no per-formula sandbox-bypass DSL** (`allow_network_access!`
  is the only escape hatch and it's network-only).
- **Formula installs always ad-hoc-sign.** Don't reintroduce the
  in-formula `setup-signing-cert.sh` invocation pattern — it fell
  back to ad-hoc anyway, just silently and confusingly. The current
  formula intentionally `codesign --force --sign -` and points the
  user at `chord daemon --resign` for the persistent-identity swap.
- **`chord daemon --resign` orchestrates** codesign + service restart in
  one CLI step. Detection order: `/opt/homebrew/Cellar/chord/*/Chord.app`
  → `/Applications/Chord.app` → `~/Applications/Chord.app`. Picks the
  highest-versioned Cellar entry when multiple are present
  (`sorted(by: >)`). Falls back to `launchctl kickstart` if
  `brew services` fails. Re-sign succeeds with exit 0 even if the
  restart step fails — re-signing is the load-bearing action.
- **Cross-app pattern**: wand / facet hit the same brew sandbox
  trap. Apply the same `daemon --resign` shape to those repos when
  ferrying changes.

### Bundle / signing

- **Bundle id is `com.chord.chord`** (set in
  [Info.plist](Info.plist)). TCC keys the Accessibility grant to
  the code-signing identity, so ad-hoc signing loses the grant on
  every rebuild. [setup-signing-cert.sh](setup-signing-cert.sh)
  creates a persistent self-signed cert so the grant survives
  rebuilds; [package.sh](package.sh) assembles `Chord.app` and
  signs it with that identity (`--dev` →
  `Chord-dev.app` / `com.chord.chord.dev` to co-exist with a
  Homebrew install without TCC collision). Same pattern as wand
  / facet.
- **`setup-signing-cert.sh` widens the key's partition list** to
  `apple-tool:,apple:,codesign:`, password asked on the terminal,
  only when the key lacks `apple:`. `security import -A` leaves it
  at `apple-tool:`, which keeps `codesign` out:
  `errSecInternalComponent` over ssh, a SecurityAgent dialog in a
  GUI session, a LaunchAgent's rebuild hanging there. A usable key
  must stay a silent exit 0, because capsule's `verify.sh` runs the
  script on every verify of the chord profile, unattended, output
  in a log, and a failure stops the run; without a terminal a key
  that needs the list is exit 1 with a message. `-l chord-dev`
  matters: without it every signing key in the keychain gets the
  list. A wrong password exits 1 and changes nothing, which is why
  the identity-present path checks too. Read it back with
  `security dump-keychain -a` in a session
  with the keychain unlocked (a locked one shows no `partition_id`
  entry); a keychain from `security create-keychain` shows none
  either, set or not, and takes a wrong password with exit 0, so it
  cannot stand in for the login keychain. Measured 2026-11-07 on
  macOS 26: a Tart VM's login keychain, and that throwaway keychain
  on the host (canon t-35cd).
- **`LSUIElement = true`** — no Dock icon, no menubar item. The
  daemon is intentionally invisible.

### CLI surface

- **Grammar**: `chord <domain> --<verb> [--mod]` (yabai-style
  domain-verb). **`config` domain** (settings; standalone, no daemon) —
  `config --validate` (`--strict` / `--json`) / `config --show`
  (`--json` / `--include-dropped`) / `config --doctor` (`--json`) /
  `config --emit-schema` (config.toml INPUT JSON Schema, Draft-07, for
  editor completion — emitted from the `ChordConfigSchema` descriptor;
  regenerate the committed `config.schema.json` with
  `chord config --emit-schema > config.schema.json`) /
  `config --observe`. **`daemon` domain** (lifecycle; a control verb
  with no daemon running exits `3`) — `daemon --reload` (`--dry-run`) /
  `daemon --quit` / `daemon --pause` / `daemon --resume` /
  `daemon --toggle` / `daemon --show` / `daemon --watch` /
  `daemon --resign`. **`query` domain** (below). Top-level — `chord`
  (runs the daemon) / `[<domain>] --help` (alias `-h`) / `--version`
  (alias `-V`). Verbose logging is env-var-triggered (`CHORD_DEBUG=1`,
  set by run.sh) — not a flag, so a brew / raw launch stays quiet.
- **The grammar is one table: `ChordApp.grammar`**
  ([Sources/ChordApp/Main.swift](Sources/ChordApp/Main.swift)), a sill
  `CLIKit.Grammar`. CLIKit derives everything else from it — how argv
  resolves, which handler runs, `--help` (whole and per domain), every
  usage error (exit 2, one `chord: …` line ending in the help that
  answers it) and the EXIT CODES table. The rules (one verb per domain;
  a modifier only with the verbs that list it, never silently dropped;
  a flag given twice is an error; a flag before any domain names the
  domain that has it; nearest-name hints for a mistyped domain or flag;
  values taken verbatim by arity) are sill's, written once in
  `Sources/CLIKit/CLIKit.swift` and the adoption guide `docs/clikit.md`.
  chord keeps the vocabulary, the summaries, what a value MEANS
  (`--limit` must be a positive integer) and each handler. **To add a
  flag, add it to the grammar** — never an `if argv.contains(...)` in
  `main()`, and never a hand-written help line.
- **Single `exit()` site: `CLIKit.finish`.** Handlers return a
  `CLIKit.Outcome` (`.ok(text)` / `.fail(code, "chord: …")` /
  `.code(n)` when the handler already printed); `main` calls
  `CLIKit.dispatch` and hands the outcome to `CLIKit.finish`.
  `CLIDispatchTests` dispatches argv without exiting. The two `exit()`
  calls inside `runServer` are intentional (daemon startup-fatal paths,
  no caller to test). Do NOT scatter `exit()` across handlers.
- **Exit codes** — the family floor plus one code of chord's own:
  `0` success · `1` the command failed (config.toml invalid or
  unreadable, `--validate --strict` tripped, a `--doctor` verdict
  failed, `--observe` / `--watch` / `--resign` could not run, the
  running daemon did not answer a `query`) · `2` usage error · `3` no
  daemon running. `2` and `3` mean only that —
  never reuse them for an app failure (help prints the floor's wording
  for them).
- **`daemon --pause` / `daemon --resume`** flip a single `pausedFlag` guarded by
  `pauseLock`, read from the tap callback's hot path before the
  matcher snapshot is even consulted. `daemon --pause` returns
  `.passthrough` for every event without touching the matcher, so
  the daemon stays AX-granted and the keystroke cost is one bool
  check + one mutex acquire. Intended for screencasts / games /
  Zoom screen-sharing where chord shouldn't be eating input.
- **`daemon --toggle`** is sugar: reads the running daemon's status
  file, looks for "paused", posts the opposite command and prints the
  state it asked for (`chord: paused` / `chord: resumed`). Implemented
  entirely on the client side — no new IPC channel. The status file is
  updated by the server on every transition, so a fast
  `chord daemon --toggle` ↔ `chord daemon --toggle` loop stays
  consistent.
- **`config --validate` is lenient by default; `--strict` is for CI**.
  Without `--strict`, drops are non-fatal (a typo in one binding
  doesn't fail the pipeline). With `--strict`, any warning or
  drop exits `1`; a config.toml that cannot be read or parsed exits `1`
  either way. The summary line always prints
  `parsed: N bindings, M fallbacks; dropped: K, warnings: W` — for awk /
  grep; `--json` is the machine form.
- **`config --doctor`** is sill CLIKit's `DoctorReport` (the family's
  one layout and `--json` shape): `✓` / `✗` verdicts for Accessibility
  and Bindings (config.toml loads, nothing dropped), `·` facts for
  Input Monitoring, the config file and the daemon. Exit 1 only when a
  verdict fails — Input Monitoring is needed only by v-keys /
  `[battery]`, a missing config is a valid empty daemon, and doctor runs
  where no daemon is expected. The daemon line is sill DaemonKit's
  `doctorCheck()`: liveness is the lock (below), not the status file
  (which outlives the daemon) and not the query socket; a lock file that
  cannot be read fails the report.
- **Liveness is a lock, not a guess** (sill `DaemonKit`, sill
  `docs/daemon-link.md`). `runServer` claims `/tmp/chord.lock` (`flock`,
  held until the process ends, however it ends) before anything else; a
  second daemon is refused with exit 1 and the holder's pid. Every client
  verb that needs the daemon asks the lock first (`requireRunning`): no
  holder is exit 3 with the family's message, whatever the status file or
  the query socket say. The claim lives in `runServer`, never in
  `Controller.start()`: test suites start Controllers in-process, and a
  claim there would make the CLI tests see a daemon.
- **The control verbs (`daemon --reload` / `--quit` / `--pause` /
  `--resume` / `--toggle`) talk to the running daemon over Distributed
  Notification Center** through `ChordApp.link` (sill DaemonKit, see
  [Sources/ChordApp/Control.swift](Sources/ChordApp/Control.swift)): the
  notification name is `com.chord.app.control` (frozen) and the object is
  a `ControlCommand` — the verb's stem (`reload`). Same wire as perch /
  wand / facet. Don't invent a different IPC **for control** (the
  write-only verbs). A post is fire-and-forget: success is exit 0 with no
  output, and nothing waits for the daemon to act. They exit `3` if no
  daemon is running. chord 4.x posted the command as the notification
  name (`chord.reload`) and took the status file's mtime as the ack;
  chord 5.0.0 dropped both, so a 4.x daemon does not hear a 5.x CLI.
- **`daemon --show` is one-way the other direction**: DNC can't reply,
  so the daemon rewrites a small status file
  (`/tmp/chord.status`) on start / reload / each fired binding,
  and `daemon --show` just reads it — only while a daemon holds the
  lock, because the file outlives the daemon (no daemon is exit 3). The
  file is enough **for that one scalar status line** — don't reach for
  request/response just to read pause state.
- **`chord query --…` is the read-only request/response channel** — the
  deliberate exception to "don't invent an IPC", for structured runtime
  state the scalar status file can't carry: live state-var values (keyed
  by name), loaded-binding counts, the recent-fires history. It's an
  AF_UNIX socket (`/tmp/chord-query.sock`,
  [QuerySchema](Sources/ChordCore/QuerySchema.swift), wire version
  `chord.query.v1`); the daemon listens on a serial queue
  ([QueryServer.swift](Sources/ChordApp/QueryServer.swift)) and replies
  with one JSON document, never touching the tap hot path. A `query`
  verb asks the lock first (no daemon is exit 3); a running daemon that
  does not answer on the socket is exit 1. The three IPC
  shapes are split by direction + payload and must stay that way:
  **control** (reload / quit / pause) is write-only DNC; the **one scalar
  status line** is the status file; **structured reads** are the query
  socket. Don't collapse them, and don't add a fourth.
- **Config auto-reload**: sill's `FileWatcher` (the `FileWatch`
  product) on [ChordConfig.path](Sources/ChordCore/Models.swift),
  owned by the Controller (`installConfigWatcher`). It follows the
  path, not the inode: an in-place write, an atomic save, a delete and
  a re-create each end in one `controller.reload()` once the burst
  has been quiet for 150 ms (trailing only — a leading edge would read
  an in-place save half-written). A missing config, or a missing
  `~/.config/chord/`, is waited for without creating anything. Its
  state transitions go to `/tmp/chord.log` as `config-watch: …`. It is
  armed before the startup load so a save between the two is not lost.
  `daemon --reload` is the manual trigger for the same path.

## Conventions

- **Commit messages**: gitmoji-driven — `<:gitmoji:>[(<scope>)][!] <subject>`,
  where the leading `:code:` IS the type (the Conventional `<type>` word is
  retired; legacy `<type>(scope):` tokens are accepted and ignored by the lint,
  so old history still passes). `glyph rules` is the machine source of truth.
  Install the local hook once per clone: `glyph hook install`.
- **README is English-only** ([README.md](README.md)), per the fleet
  [doc-consistency-policy](https://github.com/akira-toriyama/.github/blob/main/docs/doc-consistency-policy.md).
  Update it when user-visible behavior changes.
- After source edits, **`swift build` must pass** before finishing
  a turn.
- **Don't push without explicit OK**. Quality-first phased
  workflow inherited from facet / wand. Commit locally freely;
  pushing / merging waits for the maintainer's go.

### config.toml grammar additions

When a feature PR adds a new section / field to `config.toml`:

- **Breaking changes are OK**. The config grammar is part of the
  versioned `chord.bindings.v*` schema; major bumps are how we
  reshape it. Don't paper over a bad shape with a deprecation
  alias just to avoid the bump — if the new shape is right, ship
  it and bump the schema. (Existing rename history: v0.5 single
  `[aliases]` → v0.6 split `[action-aliases]` / `[input-aliases]`.)
- **Style preference (want / better — not must)**: prefer the
  **self-contained section** shape over **hoisted-shared field**
  shape. Hoisting only one or two fields above N entries is
  usually not worth the syntactic divergence; if every entry can
  carry the shared field with no real cost, that's the cleaner
  shape:

  ```toml
  # preferred (self-contained)
  [[bindings]]
  input = "rctrl + ralt + rshift - c"
  apps = ["com.google.Chrome"]
  action-keys = "ctrl + shift - tab"

  [[bindings]]
  input = "rctrl + ralt + rshift - c"
  apps = ["com.microsoft.VSCode"]
  action-keys = "cmd + shift - ["
  ```

  ```toml
  # disliked (hoisted shared `input`)
  [[bindings]]
  input = "rctrl + ralt + rshift - c"

    [[bindings.per-app]]
    bundle-id = "com.google.Chrome"
    action-keys = "ctrl + shift - tab"

    [[bindings.per-app]]
    bundle-id = "com.microsoft.VSCode"
    action-keys = "cmd + shift - ["
  ```

- **Hoisted-shared shape is OK when it earns its keep**. Examples
  where the disliked shape is currently kept because the
  bookkeeping payoff is large:
  - `[[remap]] modifiers = "..."; map = { … }` collapses N
    bindings (potentially 10+) into one row — significant.
  - `[[sequence]] prefix = "..."; timeout-ms = N; [[sequence.bindings]] …`
    desugars to 1 prefix + N children of state-var binding
    machinery; writing it long-hand is 3× the lines.
  - `[[bindings.per-app]]` is the marginal one — saves only one
    `input` line per binding. Issue #64 tracks the
    deprecation-vs-keep call; new feature PRs should not extend
    the per-app shape without revisiting that issue first.
    **A per-app entry that declares any `action-*` REPLACES the base
    row's action** (down half and on-up half independently) rather
    than layering key-by-key. Merging made an override of a different
    action *kind* unexpressible — the synth row carried both, and
    `action-drag-scroll`'s one-press-one-owner sweep dropped it while
    blaming a key from the base row — and it silently double-fired a
    base `action-shell` under an entry's `action-keys`.

- **Don't invent a third style**. The two existing shapes
  (self-contained `[[bindings]]` and the three hoisting sugars
  above) are the surface today. Adding e.g. a top-level
  `default-modifiers = "ctrl"` that every section inherits would
  be a new third style; prefer adding a new sugar that follows
  one of the existing shapes.

### CLI option additions

Mirror of the `config.toml` policy above — **same two rules**
applied to flags added to `chord <domain> --<verb> --…`:

- **Breaking changes are OK**. The CLI surface is part of the
  user contract but not the schema-versioned wire contract;
  renames are visible in `--help`, and the README CLI table /
  glossary §7 are kept in sync. Don't add a long-term alias
  (`--old-name` → `--new-name`) just to avoid the rename if the
  new spelling is right. Existing precedent: PR #63 removed
  `chord daemon --quit --json`'s silent-accept-then-drop behaviour
  outright rather than warning-then-removing across two releases.
- **Style preference (want / better — not must)**: each
  verb's modifiers should be **self-contained**. A modifier
  flag belongs to one verb and is listed by it in the grammar
  (`ChordApp.grammar`,
  [Sources/ChordApp/Main.swift](Sources/ChordApp/Main.swift)).
  Avoid:
  - **A global modifier-flag pool** (the pre-#63 design where
    `--strict` / `--json` / `--dry-run` lived in a single
    silently-accepted set, regardless of verb). That's the
    CLI analogue of `config.toml`'s "hoisted shared field" shape —
    same drawbacks: a flag's applicability is invisible at the
    call site.
  - **Aliases that mean different things to different
    verbs**. If `--filter` means "regex" to `config --show` and
    "glob" to `config --validate`, that's the CLI version of inventing
    a third style.
- **Shared spelling is OK when N verbs genuinely share the
  semantic**. `--json` legitimately means "machine-readable
  document" across `config --validate` / `config --show` (and
  `config --doctor`); listing it on each verb in the grammar is the
  documented form of the shared semantic, not boilerplate to flatten.
- **Don't invent a third style**. Today the only shapes are:
  - `chord <DOMAIN> --VERB` (the bare verb that selects the action)
  - `chord <DOMAIN> --VERB --MODIFIER` (a modifier the verb lists in
    the grammar)
  - `chord <DOMAIN> --VERB --MODIFIER VALUE` (space-separated value,
    declared as the modifier's CLIKit arity, `.takes("N")` — first used
    by `query --recent-fires --limit N`. The value is consumed verbatim,
    so a `-`-leading arg is a value, not a flag — the D0 hazard. Every
    other modifier is a bare boolean).

  Adding e.g. `chord <DOMAIN> --MODIFIER=value` (`=`-attached value),
  short-flag-clustering (`-sj` for `-s -j`), or positional
  arguments would be a new style. Discuss before introducing one.

## References

External material that informed chord's API / architecture
decisions. Subsections ordered **broad → narrow / language-neutral
→ language-specific**, matching facet's
*external-reference-selection* convention. Each entry carries
`(reviewed YYYY-MM-DD)` so the freshness lifecycle is visible at a
glance; re-check on any 6+ month gap, refresh the date on
re-confirmation.

### Architecture

- See [facet's CLAUDE.md → References → Architecture](https://github.com/akira-toriyama/facet/blob/main/CLAUDE.md)
  *(reviewed 2026-05-24)* — same hexagonal / Clean Architecture /
  DDD literature applies here. Don't re-list it.
- See [wand's CLAUDE.md → References → Architecture](https://github.com/akira-toriyama/wand/blob/main/CLAUDE.md)
  *(reviewed 2026-05-24)* — chord borrows wand's 3-layer
  Core/AdapterMacOS/AdapterTest split verbatim. The deltas are
  documented here, not there.

### macOS / Apple

- [Quartz Event Services (CGEventTap)](https://developer.apple.com/documentation/coregraphics/quartz_event_services)
  *(reviewed 2026-05-24)* — the API every binding flows through.
  `.cgSessionEventTap` location + `.defaultTap` option +
  `eventMask` of `keyDown | keyUp | flagsChanged | leftMouseDown |
  leftMouseUp | rightMouseDown | rightMouseUp | otherMouseDown |
  otherMouseUp | scrollWheel` (the up variants back the v2 paired
  down/up consume). Reach here when changing the mask, the tap
  location, or the user-data sentinel scheme.
- [Carbon Events.h — Virtual Keycodes](https://developer.apple.com/documentation/coreservices/carbon_core/1564550-virtual_keycodes)
  *(reviewed 2026-05-24)* — the authoritative source for
  `kVK_F1…kVK_F20`. Apple does NOT define `kVK_F21…kVK_F24`; chord
  uses the conventional Karabiner-emitted slots for those (see
  [KeyCodes.swift](Sources/ChordCore/KeyCodes.swift)). Don't
  "correct" those numbers without testing on a keyboard that
  actually sends F21–F24.
- [HID Usage Tables 1.4 — Keyboard page](https://usb.org/sites/default/files/hut1_4.pdf)
  *(reviewed 2026-05-24)* — the upstream definition of HID usages
  0x70–0x73 (F21–F24). What firmware-level remappers (QMK / VIA /
  Karabiner) send when emitting these keys; chord's keycode
  mapping is the macOS-side translation.
- [Hardened Runtime / Code Signing](https://developer.apple.com/documentation/security/hardened_runtime)
  *(reviewed 2026-05-24)* — same TCC-Accessibility grant concern
  wand / facet documents. Self-signed persistent identity keeps
  the grant stable across rebuilds.
- [AXIsProcessTrustedWithOptions](https://developer.apple.com/documentation/applicationservices/1459186-axisprocesstrustedwithoptions)
  *(reviewed 2026-05-24)* — the permission check + prompt
  Permissions.swift wraps. `kAXTrustedCheckOptionPrompt` is
  exposed as a Swift `var` (so Swift 6 strict concurrency rejects
  capturing it); chord uses the literal `"AXTrustedCheckOptionPrompt"`
  string — same workaround facet uses.
- [Distributed Notification Center](https://developer.apple.com/documentation/foundation/distributednotificationcenter)
  *(reviewed 2026-05-24)* — the IPC chord uses for **control**
  (`daemon --reload` / `daemon --quit`), through sill DaemonKit's
  `post` / `observe`. Fire-and-forget; the status file at
  `/tmp/chord.status` is the scalar reverse channel. Same pattern as
  facet / wand; don't invent a separate request/response IPC **for
  control**. Read-only structured state is the documented exception —
  the `chord query` AF_UNIX socket
  ([QuerySchema](Sources/ChordCore/QuerySchema.swift), `chord.query.v1`);
  see the §IPC notes above for the three-shapes split.

### Prior art

- [Hammerspoon](https://www.hammerspoon.org/)
  *(reviewed 2026-05-24)* — the Lua-scripted CGEventTap workhorse
  on macOS. chord's `.cghidEventTap` post + sentinel-tagging via
  `.eventSourceUserData` mirrors `hs.eventtap` (the
  prior-art-with-real-mileage on the synthetic-event re-entrancy
  problem). Reach here when a hot-path event ordering question
  comes up that the Apple docs don't answer.
- [Karabiner-Elements](https://karabiner-elements.pqrs.org/)
  *(reviewed 2026-05-24)* — the de-facto HID remapper on macOS.
  chord's F21–F24 keycode numbers are the slots Karabiner emits
  for HID usages 0x70–0x73; the `hyper` modifier sugar is named
  after Karabiner's popular `Hyper` rule. Don't ship general
  HID-level *remapping* of ordinary keys inside chord — that's
  Karabiner's job. (The v-key path is a deliberately narrow
  exception: it *reads* one self-defined vendor report — usage page
  0xFF31 — from the canon dongle via IOHIDManager and never
  intercepts or remaps normal keyboard HID. See docs/non-goals.md
  §USP / §2.)

### Formats / conventions

- [TOML 1.0.0 spec](https://toml.io/en/v1.0.0)
  *(reviewed 2026-05-24)* — the grammar chord's config implements.
  TOML parsing is delegated to swift-toml-edit's `Toml` module
  (full TOML 1.0); `Sources/ChordCore/TOML.swift` is a thin shim.
  Inline tables ARE supported and chord relies on them (`when-vars
  = { a = 1, b = 2 }`, `[[remap]] map = { … }`). The former
  hand-rolled subset parser is retired; new `.toml` surface is
  bounded by swift-toml-edit's support, not a local parser budget.
- [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/)
  *(reviewed 2026-07-20)* — **retired ancestor**, kept for
  provenance only. Its `<type>(<scope>)<!>: <subject>` grammar is
  no longer what we write: the leading `:code:` is the type now
  (see Conventions). glyph's lint accepts a legacy
  `<type>(scope):` token and ignores it, so old history keeps
  passing — that is tolerance for the past, not a second legal
  form.
- [Gitmoji](https://gitmoji.dev/)
  *(reviewed 2026-07-20)* — the vocabulary the leading `:code:`
  is drawn from. Which code means what, and which bump it
  carries, is `glyph rules` (`--md` for the table) — the machine
  source of truth. Don't re-list it here and don't map codes back
  to the retired `feat` / `fix` words. The prose rules are the
  account-wide
  [CONTRIBUTING.md](https://github.com/akira-toriyama/.github/blob/main/CONTRIBUTING.md);
  CI enforces them via `commit-lint.yml`.

### CLI design

- [Command Line Interface Guidelines (clig.dev)](https://clig.dev/)
  *(reviewed 2026-05-24)* — modern restatement of the Unix
  philosophy plus current conventions. chord's exit-code split
  (0 / 1 / 2 / 3), stderr-on-failure / stdout-on-data, and the
  "unknown flag is loud, never silent fallback" stance trace
  directly here.
- [POSIX Utility Conventions](https://pubs.opengroup.org/onlinepubs/9699919799/basedefs/V1_chap12.html)
  *(reviewed 2026-05-24)* — source-of-truth specification for
  `--long-option=VALUE` syntax and the exit-status semantics chord
  inherits.

### GitHub

- [GitHub Docs](https://docs.github.com)
  *(reviewed 2026-05-24)* — primary reference for the bits this
  repo actually touches: `gh` CLI, Actions workflow syntax,
  release drafts, branch protection, fine-grained PAT scoping (the
  recurring foot-gun behind the retired `HOMEBREW_TAP_TOKEN`, since
  replaced by the `HOMEBREW_TAP_DEPLOY_KEY` deploy key).

### Development environment (Claude Code)

- [Claude Code docs (ja)](https://code.claude.com/docs/ja/overview)
  *(reviewed 2026-05-24)* — entry point for the agent / toolchain
  chord is being built with. Sub-pages of immediate interest:
  `/docs/ja/memory` (CLAUDE.md + auto-memory semantics, governs
  how rules in this file are loaded),
  `/docs/ja/skills` (custom skills like `grill-me`, installed
  under `~/.claude/skills/`),
  `/docs/ja/settings` (per-project / per-user `settings.json`),
  `/docs/ja/hooks` (workflow automation triggers — distinct from the
  local-git `commit-msg` hook that `glyph hook install` writes).

### Packaging / Release

- [Homebrew](https://brew.sh/ja/)
  *(reviewed 2026-05-24)* — chord's intended distribution channel
  once a stable release lands. The pattern mirrors wand / facet:
  `brew install akira-toriyama/tap/chord`, with
  `.github/workflows/update-tap.yml` automating the formula bump
  on every published release.

## Shared libraries (atelier)

chord rides the swift app family's shared libraries (plan:
[atelier](https://github.com/akira-toriyama/atelier)). A responsibility a
shared lib owns is **extended on the library side, never reimplemented** (the
north star: never again say "imitate facet's theme"). The exact module →
target wiring: [Package.swift](Package.swift) is the truth.

- **[sill](https://github.com/akira-toriyama/sill)** — shared theming / CLI
  foundation; design →
  [`docs/DESIGN.md`](https://github.com/akira-toriyama/sill/blob/main/docs/DESIGN.md).
  chord is headless, so it consumes no theming — only pure atoms:
  `CLIKit` (the CLI grammar), `ConfigSchema` (the descriptor types + the
  Draft-07 lowering behind `config --emit-schema`), `LogKit` (the process
  logger), `FileWatch` (the config auto-reload watcher) and `DaemonKit`
  (the daemon's link to its CLI: the lock, the control post, the status
  file). Those five products are what [Package.swift](Package.swift)
  declares, and the only
  sill modules any `import` in `Sources/` names — which is why sill's
  theming majors cross for free here.
- **[swift-toml-edit](https://github.com/akira-toriyama/swift-toml-edit)** —
  the family's only TOML implementation (the `Toml` module, a Swift
  toml_edit). chord uses it to parse config.toml.

**Not self-contained — explore a sill PR for shared candidates**: before
implementing something app-side, ask "would this end up redundant across 2+
apps?" — if so, consider a PR to sill (no over-sharing either; zero-debt ≠
share everything).

## Multi-session work policy

Task management and cross-session operation (the progress canon = the task
body alone, never leave the unfinished implicit, how to suspend) — the canon
is [projects/CLAUDE.md](https://github.com/akira-toriyama/projects/blob/main/CLAUDE.md);
not duplicated here. Breaking-change / quality-first handling also follows
the existing policies: breaking changes → §config.toml grammar additions and
§CLI option additions ("Breaking changes are OK"); quality-first →
§Conventions ("Quality-first phased workflow", "Don't push without
explicit OK").

## Roadmap board / task tracker

chord's tasks live on the furrow board in the private repo
[`akira-toriyama/projects`](https://github.com/akira-toriyama/projects);
the operating rules are its
[CLAUDE.md](https://github.com/akira-toriyama/projects/blob/main/CLAUDE.md).
