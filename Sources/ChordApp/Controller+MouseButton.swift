import ChordAdapterMacOS
import ChordCore
import Foundation

// Controller+MouseButton.swift — the `action-mouse` held button.
//
// The second action with a DURATION, and the sibling of
// Controller+DragScroll.swift in every structural respect: the span is
// App-layer state, so the Controller owns it; the Adapter only knows how to
// post an edge.
//
// Where it differs is the blast radius of a leak. A drag-scroll that outlives
// its trigger pins the cursor — bad, but the user still has every button. A
// mouse button that outlives its trigger leaves the OS believing a button is
// physically held, so every subsequent pointer movement is a drag: text
// selects, icons follow the cursor, a window drags off-screen. That is why
// the exits below are the load-bearing part of this file, not the press.

/// One held button and who is holding it.
struct MouseHoldSession {
    let button: MouseButton
    let bindingName: String
    /// Watchdog handle, cancelled when the hold ends normally.
    var watchdog: StateSchedulerToken?
}

/// Trigger → the button it is holding. Keyed by TRIGGER, not by button,
/// because that is the key the release arrives under — the same reason
/// `pendingUps` and the drag-scroll session are keyed that way (a
/// `[[fallbacks]]` row carries `.anyKey` while its release is a concrete
/// `.key(code)`, and the modifier mask may have changed in between).
///
/// A dictionary rather than drag-scroll's single slot because a real mouse
/// holds several buttons at once, and refusing that would make
/// `mouse.side1` → left plus `mouse.side2` → right mutually exclusive for no
/// reason the hardware imposes.
///
/// Same `nonisolated(unsafe)` + NSLock idiom as `sharedMatcher` /
/// `pendingUps`: every WRITE happens on the main run loop (the tap callback,
/// the vkey run-loop source, the `@MainActor` control paths, and the watchdog
/// by an explicit hop), and the lock is what makes the off-main READ safe —
/// `mouseHoldStatus()` is answered on the query socket's serial queue.
nonisolated(unsafe) private var mouseHolds: [Trigger: MouseHoldSession] = [:]
private let mouseHoldLock = NSLock()

#if DEBUG
    /// Watchdog scheduler. Shares `DispatchStateScheduler` with the variable
    /// store's B-α timers and the drag-scroll watchdog. Swappable under DEBUG
    /// because the watchdog is the one exit no sequence of fed events can
    /// reach; a test needs to stand in for the wall clock.
    nonisolated(unsafe) var mouseScheduler: any StateScheduler =
        DispatchStateScheduler()
    /// Where a button edge goes. Indirected under DEBUG only so the suite can
    /// assert on the arm/disarm ledger without posting real clicks into
    /// whatever window happens to be frontmost on the machine running it —
    /// a real `leftMouseDown` from a test would land somewhere.
    nonisolated(unsafe) var mouseSink: @Sendable (MouseButtonEdge) -> Void = {
        ActionDispatcher.postMouse($0)
    }
#else
    private let mouseScheduler: any StateScheduler = DispatchStateScheduler()
    private let mouseSink: @Sendable (MouseButtonEdge) -> Void = {
        ActionDispatcher.postMouse($0)
    }
#endif

extension Controller {
    /// Press the button. Called from the tap callback, inline in the consume
    /// decision for the binding's key-down.
    ///
    /// `trigger` is the EVENT's trigger, not the binding's — see the note on
    /// [mouseHolds].
    ///
    /// Idempotent per trigger: macOS autorepeat re-delivers `keyDown` while
    /// the key is held, and re-posting `mouseDown` on every typematic tick
    /// would read as a double-, then triple-, then quadruple-click.
    ///
    /// A button already held by a DIFFERENT trigger is not pressed twice —
    /// the OS has one state per button, and a second down with no up between
    /// them is not something hardware can produce. The new trigger joins as a
    /// co-owner instead, and the button releases when the last owner lets go.
    nonisolated func startMouseHold(
        spec: MouseActionSpec, binding: Binding, trigger: Trigger
    ) {
        mouseHoldLock.lock()
        if let live = mouseHolds[trigger], live.button == spec.button {
            mouseHoldLock.unlock()
            return  // autorepeat / duplicate down — the button is already down
        }
        // Same trigger, different button: the binding it matched changed
        // under it (frontmost app, gate variable). Release the old one first
        // so the trigger never owns two.
        let superseded = mouseHolds[trigger]
        if superseded != nil { mouseHolds[trigger] = nil }
        let alreadyHeld = mouseHolds.values.contains { $0.button == spec.button }
        let supersededNeedsUp =
            superseded.map { old in
                !mouseHolds.values.contains { $0.button == old.button }
            } ?? false
        mouseHolds[trigger] = MouseHoldSession(
            button: spec.button, bindingName: binding.name, watchdog: nil)
        mouseHoldLock.unlock()

        if let superseded {
            superseded.watchdog?.cancel()
            if supersededNeedsUp { mouseSink(.up(superseded.button)) }
            Log.line(
                "mouse: '\(superseded.bindingName)' (\(superseded.button.name)) "
                    + "superseded by '\(binding.name)'")
        }

        // Bound the worst failure mode. If the release edge never arrives — a
        // dropped v-key release report, a dongle unplugged mid-drag — the
        // button would otherwise stay down for the rest of the daemon's life,
        // turning every pointer movement into a drag. The watchdog turns
        // "forever" into `max-ms`.
        let weakSelf = WeakWrap(self)
        let token = mouseScheduler.schedule(afterMs: spec.maxMs) {
            // Hop to main so the ledger has exactly ONE writer thread —
            // the same reason `startDragScroll`'s watchdog does. Firing on
            // the timer's own queue instead would let a release land on a
            // SUCCESSOR hold, taking down a button the user is still holding.
            onMain {
                weakSelf.value?.stopMouseHold(
                    trigger: trigger,
                    reason: "watchdog (\(spec.maxMs)ms)")
            }
        }
        mouseHoldLock.lock()
        if var live = mouseHolds[trigger], live.button == spec.button,
            live.watchdog == nil
        {
            live.watchdog = token
            mouseHolds[trigger] = live
            mouseHoldLock.unlock()
        } else {
            // The hold ended (or was superseded) while we were scheduling.
            mouseHoldLock.unlock()
            token.cancel()
        }

        if alreadyHeld {
            Log.line(
                "mouse: '\(binding.name)' joins \(spec.button.name) "
                    + "(already held by another trigger)")
        } else {
            mouseSink(.down(spec.button))
            Log.line(
                "mouse: down \(spec.button.name) via '\(binding.name)' "
                    + "(max=\(spec.maxMs)ms)")
        }
    }

    /// Release. `trigger` scopes it to one owner: a watchdog for a hold that
    /// already ended (and whose trigger opened a new one) must not tear down
    /// its successor. Pass `nil` to release everything — reload / pause /
    /// shutdown.
    ///
    /// The button only goes up when the LAST owner lets go, so a degenerate
    /// config where two triggers claim one button still cannot post an
    /// unpaired up.
    nonisolated func stopMouseHold(trigger: Trigger?, reason: String) {
        mouseHoldLock.lock()
        let ending: [(Trigger, MouseHoldSession)]
        if let trigger {
            guard let live = mouseHolds[trigger] else {
                mouseHoldLock.unlock()
                return
            }
            ending = [(trigger, live)]
            mouseHolds[trigger] = nil
        } else {
            ending = mouseHolds.map { ($0.key, $0.value) }
            mouseHolds.removeAll()
        }
        // Which buttons no longer have ANY owner left — those are the ones
        // that actually go up.
        let remaining = Set(mouseHolds.values.map(\.button))
        let release = ending.map(\.1).filter { !remaining.contains($0.button) }
        mouseHoldLock.unlock()

        for session in ending.map(\.1) { session.watchdog?.cancel() }
        // Deduplicate: two owners of one button ending in the same sweep
        // (a reload) must still produce exactly one up.
        var posted = Set<MouseButton>()
        for session in release where posted.insert(session.button).inserted {
            mouseSink(.up(session.button))
            Log.line(
                "mouse: up \(session.button.name) via "
                    + "'\(session.bindingName)' (\(reason))")
        }
    }

    /// Which buttons are held right now, and by which binding. Read by
    /// `chord query --status`: a button the OS thinks is down is the failure
    /// a user cannot reason about from the outside, so it has to be
    /// answerable without a debugger.
    nonisolated func mouseHoldStatus() -> [QuerySchema.MouseHold] {
        mouseHoldLock.lock()
        defer { mouseHoldLock.unlock() }
        return
            mouseHolds
            .values
            .map { QuerySchema.MouseHold(button: $0.button.name, binding: $0.bindingName) }
            .sorted { ($0.button, $0.binding) < ($1.button, $1.binding) }
    }
}

#if DEBUG
    extension Controller {
        /// Restore both DEBUG seams to their production behaviour, and drop
        /// any ledger a previous test left behind. Called by
        /// `startForTesting` alongside the other module-global resets — the
        /// ledger is module-global, so without this a test that never
        /// released would leak a held button into the next one.
        static func resetMouseSeamsForTesting() {
            mouseScheduler = DispatchStateScheduler()
            mouseSink = { ActionDispatcher.postMouse($0) }
            mouseHoldLock.lock()
            mouseHolds.removeAll()
            mouseHoldLock.unlock()
        }
    }
#endif
