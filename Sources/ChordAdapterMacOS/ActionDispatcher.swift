import AppKit
import ChordCore
import CoreGraphics
import Foundation

/// Executes a matched binding's action. Synthetic key posts are
/// tagged with [EventTap.syntheticUserData] so the tap callback can
/// short-circuit them before they hit the matcher again.
public enum ActionDispatcher {
    /// Run a binding's action. Called synchronously from inside the
    /// tap callback (still fast: shell exec is `Task.detached`'d).
    public static func dispatch(_ binding: Binding) {
        dispatch(action: binding.action, name: binding.name)
    }

    /// Run a bare [Action] under a display `name`. The shared executor the
    /// `Binding` overload above funnels through; also usable directly by
    /// callers that hold an `Action` without a `Binding` to wrap.
    public static func dispatch(action: Action, name: String) {
        switch action {
        case .noop:
            Log.debug("dispatch.noop: \(name)")
        case .keys(let mods, let code):
            Log.debug("dispatch.keys: \(name) → " + "mods=\(mods.rawValue) code=\(code)")
            postKeys(modifiers: mods, code: code)
        case .shell(let cmd):
            Log.debug("dispatch.shell: \(name) → \(cmd)")
            Task.detached(priority: .userInitiated) {
                ActionDispatcher.runShell(cmd, name: name)
            }
        case .setVariable(let varName, let value):
            // The actual state mutation lives on the Controller side;
            // the dispatcher is the wrong place to own variable state
            // (this module knows about CGEvent / shell, not Core's
            // model). The Controller intercepts setVariable before
            // calling dispatch, so reaching here is a no-op safety
            // net for tests that exercise the dispatcher directly.
            Log.debug("dispatch.setVariable: \(name) → \(varName)=\(value)")
        case .toggleVariable(let varName):
            // Same safety net as setVariable — Controller owns the
            // store and intercepts toggleVariable before dispatch.
            Log.debug("dispatch.toggleVariable: \(name) → \(varName)")
        case .dragScroll:
            // Same safety net again — the Controller owns the MotionSource
            // and intercepts dragScroll before dispatch. A mode with a
            // lifetime has no meaning as a fire-and-forget dispatch.
            Log.debug("dispatch.dragScroll: \(name) (no-op — Controller owns the mode)")
        case .mouse:
            // And again: the Controller owns the held-button ledger, so it
            // intercepts `.mouse` before dispatch. Firing a press here would
            // be a press nothing is tracking — i.e. a button with no release.
            Log.debug("dispatch.mouse: \(name) (no-op — Controller owns the button)")
        }
    }

    // MARK: - Mouse buttons (`action-mouse`)

    /// Post one edge of a held mouse button at the current cursor position.
    ///
    /// Three things this does that a bare `CGEvent(mouseEventSource:…)` would
    /// not, each of which is the difference between "a click happened" and "a
    /// click behaved like a click":
    ///
    /// * **Ambient modifier flags.** An app reads `NSEvent.modifierFlags` off
    ///   the event, so a posted click with empty flags is never a shift-click
    ///   however hard the user is holding shift. A physical button carries
    ///   whatever is held at the instant it fires, so this reads the live
    ///   session flag state and does the same. It matters most for the case
    ///   that motivated the feature: a v-key trigger carries no modifiers of
    ///   its own, so ambient is the *only* way shift-click / cmd-click can be
    ///   expressed at all.
    /// * **Click state.** macOS decides "double click" from
    ///   `kCGMouseEventClickState` on the event, not from the app counting.
    ///   Two independent single-click posts are two single clicks — Finder
    ///   would never open a folder. [clickState] tracks the run.
    /// * **Button number.** `CGMouseButton` only spells left / right /
    ///   center, so buttons 3–7 are posted as `otherMouse*` with the number
    ///   written into the field directly.
    ///
    /// Tagged with the same sentinel as [postKeys] so our own tap
    /// short-circuits it instead of re-matching a `mouse.*` binding — without
    /// which an `action-mouse = "side1"` bound to `mouse.side1` would recurse.
    public static func postMouse(_ edge: MouseButtonEdge) {
        let button = edge.button
        let position = CGEvent(source: nil)?.location ?? .zero
        let type = mouseEventType(button, down: edge.isDown)
        guard
            let event = CGEvent(
                mouseEventSource: source,
                mouseType: type,
                mouseCursorPosition: position,
                mouseButton: cgMouseButton(button))
        else {
            Log.line("dispatch.mouse: could not create \(type.rawValue) event")
            return
        }
        // Buttons past center are all `otherMouse*`; the number is what
        // distinguishes them, and CGMouseButton cannot spell it.
        event.setIntegerValueField(
            .mouseEventButtonNumber, value: Int64(button.rawValue))
        event.flags = CGEventSource.flagsState(.combinedSessionState)
        // Same count on the up as on the down — NSEvent.clickCount is read
        // off both halves, and a mismatched pair reads as a torn click.
        event.setIntegerValueField(
            .mouseEventClickState, value: Int64(clickState(for: edge, at: position)))
        event.setIntegerValueField(
            .eventSourceUserData,
            value: EventTap.syntheticUserData)
        event.post(tap: .cghidEventTap)
        Log.debug(
            "dispatch.mouse: \(button.name) \(edge.isDown ? "down" : "up") "
                + "at (\(Int(position.x)),\(Int(position.y)))")
    }

    private static func mouseEventType(
        _ b: MouseButton, down: Bool
    ) -> CGEventType {
        switch b {
        case .left: return down ? .leftMouseDown : .leftMouseUp
        case .right: return down ? .rightMouseDown : .rightMouseUp
        case .middle, .side1, .side2, .other5, .other6, .other7:
            return down ? .otherMouseDown : .otherMouseUp
        }
    }

    private static func cgMouseButton(_ b: MouseButton) -> CGMouseButton {
        switch b {
        case .left: return .left
        case .right: return .right
        // `.center` is a placeholder for every higher button — the real
        // identity is the `mouseEventButtonNumber` field set by the caller.
        case .middle, .side1, .side2, .other5, .other6, .other7: return .center
        }
    }

    /// The most recent down per button, for the double/triple-click run.
    /// Touched only from the tap thread and the watchdog's main-thread hop,
    /// but both of those are "some thread" as far as the compiler is
    /// concerned, hence the lock. The window is a dictionary read + write.
    nonisolated(unsafe) private static var lastClick: [MouseButton: (at: Date, point: CGPoint, count: Int)] = [:]
    private static let lastClickLock = NSLock()

    /// How far the cursor may move between two downs and still count as a
    /// repeat click. macOS's own threshold is not queryable; 4pt is the
    /// conventional slop and is well inside the distance a hand shakes.
    private static let clickSlop: CGFloat = 4

    /// The `kCGMouseEventClickState` this edge carries. A down within the
    /// user's double-click interval AND within [clickSlop] of the previous
    /// one continues the run; anything else starts a new one at 1. An up
    /// reports whatever its down did, so the pair agrees.
    private static func clickState(
        for edge: MouseButtonEdge, at point: CGPoint
    ) -> Int {
        lastClickLock.lock()
        defer { lastClickLock.unlock() }
        let button = edge.button
        guard edge.isDown else {
            return lastClick[button]?.count ?? 1
        }
        let now = Date()
        var count = 1
        if let prev = lastClick[button],
            now.timeIntervalSince(prev.at) <= doubleClickInterval,
            abs(point.x - prev.point.x) <= clickSlop,
            abs(point.y - prev.point.y) <= clickSlop
        {
            count = prev.count + 1
        }
        lastClick[button] = (at: now, point: point, count: count)
        return count
    }

    /// The user's double-click speed, read once. Read lazily rather than at
    /// type-init so a daemon started before the login session is fully up
    /// still gets the real value; a change in System Settings mid-session is
    /// not picked up, which is the same staleness every other cached
    /// preference in the daemon has.
    private static let doubleClickInterval: TimeInterval = {
        let stored = UserDefaults.standard.double(
            forKey: "com.apple.mouse.doubleClickThreshold")
        // 0 = the key was never written (a machine that has never changed
        // the setting), which is not a valid interval — fall back to the
        // macOS default rather than making every click a fresh run.
        return stored > 0 ? stored : 0.5
    }()

    /// Post one synthetic scroll event for a drag-scroll tick. Pixel units
    /// (not wheel clicks) so the scrolling tracks the pointer smoothly.
    /// Tagged with the same sentinel as [postKeys] so our own tap
    /// short-circuits it instead of re-matching a `scroll.*` binding.
    public static func postScroll(_ tick: ScrollTick) {
        guard
            let event = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: tick.vertical,
                wheel2: tick.horizontal,
                wheel3: 0)
        else { return }
        event.setIntegerValueField(
            .eventSourceUserData,
            value: EventTap.syntheticUserData)
        event.post(tap: .cghidEventTap)
    }

    nonisolated(unsafe) private static let source =
        CGEventSource(stateID: .hidSystemState)

    /// Serial queue for PACED multi-key posting (`action-keys-delay-ms`).
    /// The inter-key `Thread.sleep`s run here, NEVER on the tap thread —
    /// the consume decision has already returned synchronously by the
    /// time this is enqueued. Serial so two delayed macros fired in quick
    /// succession don't interleave their keystrokes. Same dedicated-queue
    /// idiom as `chord.state.timer` / `chord.query`.
    nonisolated(unsafe) private static let macroQueue =
        DispatchQueue(label: "chord.dispatch.macro", qos: .userInitiated)

    /// Post a sequence of keystrokes with `delayMs` between each, off the
    /// tap thread. Used when a multi-key `action-keys` array carries
    /// `action-keys-delay-ms`. Each keystroke goes through [postKeys]
    /// (so the synthetic-event sentinel + flag handling are identical to
    /// the back-to-back path); the only addition is the pacing sleep.
    public static func postKeysSequence(
        _ keys: [(Modifiers, UInt16)], delayMs: Int, name: String
    ) {
        let interval = Double(delayMs) / 1000.0
        macroQueue.async {
            Log.debug("dispatch.keys-seq: \(name) → \(keys.count) keys, " + "delay=\(delayMs)ms")
            for (i, key) in keys.enumerated() {
                if i > 0 { Thread.sleep(forTimeInterval: interval) }
                postKeys(modifiers: key.0, code: key.1)
            }
        }
    }

    static func postKeys(modifiers: Modifiers, code: UInt16) {
        let src = source
        let flags = cgFlags(from: modifiers)

        // Posting modifier flag-changes first lets apps see the
        // combined state (cmd+shift+4 needs cmd AND shift held
        // when the 4 lands). Apple's docs recommend "set flags on
        // the keyDown event" — that works for cmd+key but not for
        // cmd+shift+key, so we explicitly raise flag-changes too.
        if let down = CGEvent(
            keyboardEventSource: src,
            virtualKey: code, keyDown: true)
        {
            down.flags = flags
            down.setIntegerValueField(
                .eventSourceUserData,
                value: EventTap.syntheticUserData)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(
            keyboardEventSource: src,
            virtualKey: code, keyDown: false)
        {
            up.flags = flags
            up.setIntegerValueField(
                .eventSourceUserData,
                value: EventTap.syntheticUserData)
            up.post(tap: .cghidEventTap)
        }
    }

    private static func cgFlags(from m: Modifiers) -> CGEventFlags {
        var raw: UInt64 = 0
        // The abstract masks every app's NSEvent surface reads.
        // Set when EITHER the any-side bit OR one of the side-
        // specific bits is requested.
        for cat in SideMaskTable.categories
        where m.contains(cat.any)
            || m.contains(cat.left)
            || m.contains(cat.right)
        {
            raw |= cat.mask.rawValue
        }
        // Device-dependent bits — only set when the binding
        // explicitly asked for a specific side. A plain
        // `action-keys = "cmd - c"` leaves these clear so the
        // receiving app sees "either side cmd" the way the user
        // wrote. The bit↔mask table is shared with
        // EventTap.readModifiers via [SideMaskTable].
        for (bit, mask) in SideMaskTable.entries where m.contains(bit) {
            raw |= mask
        }
        if m.contains(.fn) { raw |= CGEventFlags.maskSecondaryFn.rawValue }
        return CGEventFlags(rawValue: raw)
    }

    static func runShell(_ command: String, name: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
        proc.arguments = ["-l", "-c", command]
        // Login shell so PATH is the user's interactive PATH
        // (Homebrew, asdf, mise etc. — same fix focusfx documents).
        var env = ProcessInfo.processInfo.environment
        env["CHORD_BINDING_NAME"] = name
        if let id = FrontmostTracker.shared.bundleID {
            env["CHORD_FRONTMOST_BUNDLE_ID"] = id
        }
        proc.environment = env
        do {
            try proc.run()
        } catch {
            Log.line("dispatch.shell error: \(error) — \(command)")
        }
    }
}
