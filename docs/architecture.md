# Architecture

```
                 ┌────────────────────────────────────────┐
                 │            ChordApp (executable)        │
                 │  @main, CLI parsing, Controller, IPC   │
                 └────────────────┬───────────────────────┘
                                  │ depends on
        ┌─────────────────────────┴────────────────────────┐
        ▼                                                  ▼
┌──────────────────────┐                       ┌──────────────────────┐
│ ChordAdapterMacOS    │                       │  ChordCore           │
│ ─ EventTap           │ ─── implements ──────▶│  ─ EventSource (port)│
│ ─ FrontmostTracker   │                       │  ─ Matcher           │
│ ─ ActionDispatcher   │                       │  ─ Config + TOML     │
│ ─ Permissions  (…)   │                       │  ─ KeyCodes / Models │
│  (AppKit/CG/AX/IOKit)│                       │  (no AppKit / no CG) │
└──────────────────────┘                       └──────────▲───────────┘
                                                          │
                                              implements  │
                                                          │
                                               ┌──────────┴───────────┐
                                               │ ChordAdapterTest      │
                                               │ ─ TestEventSource     │
                                               │ (tests only)          │
                                               └──────────────────────┘
```

The `ChordAdapterMacOS` box lists a representative subset (the
`(…)` after `Permissions`). The full module is nine files:
`EventTap`, `TapThread`, `FrontmostTracker`, `ActionDispatcher`,
`Permissions`, `InputSourceTracker`, `SideMaskTable`, `VKeyHIDSource`
(chord 0.10.0+, the vendor-HID v-key reader), and `MotionTap`
(chord 3.0.0+, the gated relative-pointer-motion tap behind
`action-drag-scroll`).

`MotionSource` is `ChordCore`'s **second port**, alongside
`EventSource` — relative pointer motion only, conformed by
`MacOSMotionSource` in production and `TestMotionSource` in
`ChordAdapterTest`. It stays separate because motion never reaches
the Matcher and carries no consume / pass decision; see
[non-goals.md](non-goals.md) §7.

## Layer rules

`ChordCore` is pure. It imports only `Foundation` and the
swift-toml-edit `Toml` product — no geometry types, no
`CoreGraphics`, no `AppKit`, no `ApplicationServices`, no `IOKit`,
nothing else that would tie its code to macOS at runtime. Its
unit tests are the contract.

`ChordAdapterMacOS` is the **only** module that touches OS-level
event APIs. If you find yourself writing `CGEvent` outside this
module, there's a missing protocol — add it to `ChordCore` and
have the adapter conform.

That OS surface includes `IOKit.hid`: `VKeyHIDSource` (chord 0.10.0+)
reads the canon dongle's vendor-HID reports via `IOHIDManager` — the
v-key selector and, since chord 3.1.0, the split battery level.
`ChordCore` still must not `import IOKit` — the v-key selector crosses
the seam only as an abstract `Trigger.vkey(UInt8)`, the battery level
as two bytes handed to the pure `BatteryThresholdTracker`, so the
layer rule holds.

`ChordAdapterTest` exists so the matcher pipeline can be driven
end-to-end without real hardware. It is a `.target` (not a
`.testTarget`) so non-test code can import it for sandbox /
fixture work, but in practice only `ChordIntegrationTests` does.

`ChordApp` orchestrates: parse argv, load config, build the
`Matcher`, install the EventSource, and wire the consume/dispatch
loop. Anything that requires `@MainActor` (NSApplication,
NSWorkspace observation, IPC observer registration) lives here.

## The consume / pass spine

The whole reason `chord` exists is that it *swallows* a triggering
event and substitutes an action. The spine that delivers that:

1. `MacOSEventSource.start(handler:)` installs the CGEventTap.
2. The tap's C callback fires on the
   [tap thread](#cross-thread-state). It strips our own synthetic
   events (tagged with `syntheticUserData`), converts the `CGEvent` to
   a Core `InputEvent`, and calls the handler **synchronously**.
3. The handler is `Controller.handle`, which reads the latest
   `Matcher` snapshot from a lock-guarded slot, asks it for a
   match, and either returns `.passthrough` (no match) or
   dispatches the binding's action and returns `.consume`.
4. `.consume` becomes `nil` returned from the C callback, which
   tells the OS to drop the event.

The decision is synchronous all the way through. AsyncStream is
deliberately not used: by the time an async consumer pulled an
event off the stream, the OS would have already routed it.

## Re-entrancy

`ActionDispatcher.postKeys` posts synthetic events via
`.cghidEventTap`. Those events come back into our own session
tap. To prevent infinite recursion, the dispatcher tags every
synthetic `CGEvent` with `EventTap.syntheticUserData` (a sentinel
value) in the `.eventSourceUserData` field, and the tap callback
short-circuits any event carrying that tag.

## Cross-thread state

No tap callback may wait for the main thread. macOS turns a tap off when
its callback gives no answer for about a second, and hands the waiting
event to the app, so the user's shortcut would be typed there. Both event
taps therefore run on one thread of their own, the tap thread
(`TapThread`). The same limit gives the keyboard back when a callback
itself is too slow: the app gets the event, and the callback turns its
tap on again when it is done.

`inputLock` lets one thread at a time change what decides about input.
Keys, mouse buttons and the wheel arrive on the tap thread. V-key
reports, reload, pause and quit arrive on the main thread, and the
drag-scroll watchdog on the queue of its timer. Without the lock, a pause
could land while a drag-scroll is being opened, and leave the pointer
captured with no mode that a release would close. The tap callback waits
for this lock, so never hold it across work that can block.

A busy disk can hold a write for seconds, so the two files that change with
the events are written on queues of their own. In `StatusFile`, a line that
still waits gives way to a newer one. `WatchLog` writes every line, in
order. Only `stop()` waits for them, because the process exits next.

`Matcher` snapshots are shared between the main actor (where the
controller publishes a new one after config reload) and the tap
thread (where the callback reads one per event). The slot is a
`nonisolated(unsafe) static var` guarded by a small `NSLock`. The
critical section on either side holds the lock for a single
pointer read/write; do NOT extend it to cover work that could
block.

`FrontmostTracker` is the same shape: NSWorkspace notifications on
main update the slot; the tap thread reads it. App-scoped binding
matches see the bundle id as it was the last time the user
activated an app — drift between event and read is bounded by the
notification latency, which in practice is sub-millisecond. While the
main thread is busy, the slot keeps the app from before.

## What's NOT in scope

- HID-level remapping **of ordinary keys**. Use Karabiner-Elements
  for that; chord taps the CGEvent result. (Exception: chord *reads*
  two self-defined vendor HID reports on canon's usage page `0xFF31` —
  the v-key selector and the split battery level — via `IOHIDManager`;
  a bounded read of one vendor page on one matched device, not general
  HID interception or remapping. See [docs/non-goals.md](non-goals.md)
  §USP / §2.)
- Click-and-drag **gestures** or path-based input. Use
  [wand](https://github.com/akira-toriyama/wand) for that. (Exception:
  `action-drag-scroll` reads relative pointer motion while its trigger
  is held. It is not a gesture — no path, no shape, no history is
  examined; each delta is folded into the next scroll tick and
  discarded. See [docs/non-goals.md](non-goals.md) §7.)
- Window-management primitives. Use [yabai](https://github.com/koekeishiya/yabai),
  [Rectangle](https://rectangleapp.com), or
  [facet](https://github.com/akira-toriyama/facet); chord shells
  out to them.
- A settings GUI. Not now, not later. The TOML file is the
  surface.
