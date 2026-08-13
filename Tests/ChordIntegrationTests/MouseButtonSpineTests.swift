import ChordAdapterTest
import ChordCore
import Foundation
import Testing

@testable import ChordApp

/// The `action-mouse` held button driven through the **real**
/// `Controller.handle()` spine, same seam as `DragScrollSpineTests`.
///
/// Every test here is about the **ledger**, not the click. A mouse button
/// the OS believes is still down turns every later pointer movement into a
/// drag: text selects, icons follow the cursor, a window slides off-screen.
/// That is strictly worse than drag-scroll's pinned cursor, because there is
/// no trigger left to let go of — so the assertions below are overwhelmingly
/// about *release*, and `[.down(.left), .up(.left)]` is the shape of a
/// correctly-closed press.
///
/// Edges go to an injected sink rather than `ActionDispatcher.postMouse`, so
/// the suite never fires a real click into whatever window happens to be
/// frontmost on the machine running it.

/// Stands in for the wall clock so the `max-ms` watchdog — the one exit no
/// sequence of fed events can reach — is drivable. Same shape as
/// `DragScrollSpineTests.ManualScheduler`; duplicated rather than shared
/// because both are file-private test scaffolding, not API.
private final class ManualScheduler: StateScheduler, @unchecked Sendable {
    private final class Token: StateSchedulerToken, @unchecked Sendable {
        let id: Int
        let onCancel: @Sendable (Int) -> Void
        init(id: Int, onCancel: @escaping @Sendable (Int) -> Void) {
            self.id = id
            self.onCancel = onCancel
        }
        func cancel() { onCancel(id) }
    }
    private let lock = NSLock()
    private var nextID = 0
    private var pending: [Int: () -> Void] = [:]
    private(set) var scheduleCount = 0
    private(set) var cancelCount = 0

    func schedule(
        afterMs: Int,
        _ fire: @escaping @Sendable () -> Void
    ) -> StateSchedulerToken {
        lock.lock()
        defer { lock.unlock() }
        let id = nextID
        nextID += 1
        pending[id] = fire
        scheduleCount += 1
        return Token(id: id) { [weak self] tid in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.pending.removeValue(forKey: tid) != nil { self.cancelCount += 1 }
        }
    }

    func fireAll() {
        lock.lock()
        let fires = Array(pending.values)
        pending.removeAll()
        lock.unlock()
        for f in fires { f() }
    }

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }
}

/// Records every button edge the Controller would have posted.
private final class EdgeSink: @unchecked Sendable {
    private let lock = NSLock()
    private var edges: [MouseButtonEdge] = []
    func append(_ e: MouseButtonEdge) {
        lock.lock()
        defer { lock.unlock() }
        edges.append(e)
    }
    var values: [MouseButtonEdge] {
        lock.lock()
        defer { lock.unlock() }
        return edges
    }
}

@Suite(.serialized) @MainActor
final class MouseButtonSpineTests {

    /// Retained for the same reason `ControllerSpineTests` retains: the tap
    /// closure holds the Controller weakly, so a dropped reference silently
    /// turns every `feed()` into `.passthrough`.
    private var live: [Controller] = []

    private func wired(
        _ bindings: [Binding],
        fallbacks: [Binding] = []
    ) throws -> (Controller, TestEventSource, EdgeSink) {
        let src = TestEventSource()
        let ctrl = Controller(source: src, motionSource: TestMotionSource())
        try ctrl.startForTesting(
            matcher: Matcher(bindings: bindings, fallbacks: fallbacks, excludeApps: []))
        live.append(ctrl)
        // AFTER startForTesting — it resets the seams, so a sink installed
        // first would be thrown away.
        let sink = EdgeSink()
        mouseSink = { sink.append($0) }
        return (ctrl, src, sink)
    }

    private func clickBinding(
        _ name: String = "click",
        trigger: Trigger = .key(0x00),
        button: MouseButton = .left,
        maxMs: Int = MouseActionSpec.defaultMaxMs
    ) -> Binding {
        Binding(
            name: name, trigger: trigger, modifiers: [], apps: nil,
            action: .mouse(MouseActionSpec(button: button, maxMs: maxMs)))
    }

    private func down(
        _ t: Trigger, app: String? = nil, repeat isRepeat: Bool = false
    ) -> InputEvent {
        InputEvent(
            trigger: t, modifiers: [], frontmostBundleID: app,
            kind: .down, isRepeat: isRepeat)
    }
    private func up(_ t: Trigger, app: String? = nil) -> InputEvent {
        InputEvent(trigger: t, modifiers: [], frontmostBundleID: app, kind: .up)
    }

    // MARK: - the normal press

    @Test func theDownPressesAndTheReleaseLifts() throws {
        let (ctrl, src, sink) = try wired([clickBinding()])

        #expect(src.feed(down(.key(0x00))) == .consume)
        #expect(sink.values == [.down(.left)])
        #expect(ctrl.mouseHoldStatus().map(\.button) == ["left"])

        #expect(src.feed(up(.key(0x00))) == .consume, "B1 still holds — the up is consumed")
        #expect(sink.values == [.down(.left), .up(.left)])
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }

    /// The whole reason the action has a duration: the press is held open
    /// across everything that happens between the two edges, which is what a
    /// drag needs. Nothing lifts the button early.
    @Test func theButtonStaysDownAcrossUnrelatedEvents() throws {
        let other = Binding(
            name: "other", trigger: .key(0x01), modifiers: [], apps: nil,
            action: .noop)
        let (_, src, sink) = try wired([clickBinding(), other])

        src.feed(down(.key(0x00)))
        src.feed(down(.key(0x01)))
        src.feed(up(.key(0x01)))
        #expect(sink.values == [.down(.left)], "still held")

        src.feed(up(.key(0x00)))
        #expect(sink.values == [.down(.left), .up(.left)])
    }

    /// A real mouse holds several buttons at once, so refusing that would be
    /// a limit chord invented rather than one the hardware imposes.
    @Test func twoButtonsCanBeHeldSimultaneously() throws {
        let (ctrl, src, sink) = try wired([
            clickBinding("l", trigger: .key(0x00), button: .left),
            clickBinding("r", trigger: .key(0x01), button: .right)
        ])

        src.feed(down(.key(0x00)))
        src.feed(down(.key(0x01)))
        #expect(sink.values == [.down(.left), .down(.right)])
        #expect(ctrl.mouseHoldStatus().map(\.button) == ["left", "right"])

        src.feed(up(.key(0x00)))
        #expect(sink.values == [.down(.left), .down(.right), .up(.left)])
        src.feed(up(.key(0x01)))
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }

    /// Two triggers claiming one button is a degenerate config, but the OS
    /// has exactly one state per button — so it goes down once and comes up
    /// when the LAST owner lets go. Anything else posts an unpaired edge.
    @Test func aButtonWithTwoOwnersLiftsOnlyWhenTheLastReleases() throws {
        let (ctrl, src, sink) = try wired([
            clickBinding("a", trigger: .key(0x00), button: .left),
            clickBinding("b", trigger: .key(0x01), button: .left)
        ])

        src.feed(down(.key(0x00)))
        src.feed(down(.key(0x01)))
        #expect(sink.values == [.down(.left)], "pressed once, not twice")

        src.feed(up(.key(0x00)))
        #expect(sink.values == [.down(.left)], "one owner left — still down")
        #expect(ctrl.mouseHoldStatus().map(\.binding) == ["b"])

        src.feed(up(.key(0x01)))
        #expect(sink.values == [.down(.left), .up(.left)])
    }

    /// The ledger is keyed by the EVENT's trigger, not the binding's. A
    /// `[[fallbacks]]` row carries `.anyKey` while the release that has to
    /// lift the button arrives as a concrete `.key(code)`.
    @Test func aWildcardFallbackIsKeyedByTheConcreteRelease() throws {
        let wildcard = Binding(
            name: "any-click", trigger: .anyKey, modifiers: [], apps: nil,
            action: .mouse(MouseActionSpec(button: .left)))
        let (ctrl, src, sink) = try wired([], fallbacks: [wildcard])

        #expect(src.feed(down(.key(0x05))) == .consume)
        #expect(ctrl.mouseHoldStatus().map(\.binding) == ["any-click"])

        #expect(src.feed(up(.key(0x05))) == .consume)
        #expect(sink.values == [.down(.left), .up(.left)])
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }

    // MARK: - the wedge safety nets

    /// macOS re-delivers `keyDown` while a key is held. Re-posting the down
    /// on every typematic tick would read as a double-, then triple-click —
    /// the run counter in `postMouse` would climb for the whole press.
    @Test func autorepeatDoesNotRePressTheButton() throws {
        let (_, src, sink) = try wired([clickBinding()])

        src.feed(down(.key(0x00)))
        src.feed(down(.key(0x00), repeat: true))
        src.feed(down(.key(0x00), repeat: true))
        #expect(sink.values == [.down(.left)], "one press, not one per repeat")

        src.feed(up(.key(0x00)))
        #expect(sink.values == [.down(.left), .up(.left)])
    }

    /// The release lifts the button even when the pending-up entry names a
    /// DIFFERENT binding. Autorepeat re-runs `registerPendingUp` against a
    /// freshly re-evaluated matcher, so any mid-hold change in match state
    /// overwrites the entry — and a release that trusted it would leave the
    /// button down until the watchdog.
    @Test func releaseLiftsWhenAutorepeatRematchedToAnotherBinding() throws {
        var click = clickBinding("click", trigger: .key(0x00))
        click.apps = ["com.apple.Safari"]
        let fallback = Binding(
            name: "fallback", trigger: .anyKey, modifiers: [], apps: nil, action: .noop)
        let (ctrl, src, sink) = try wired([click], fallbacks: [fallback])

        #expect(src.feed(down(.key(0x00), app: "com.apple.Safari")) == .consume)
        #expect(sink.values == [.down(.left)])

        // The frontmost app changes mid-hold, so the next typematic tick
        // matches the fallback and overwrites pendingUps[.key(0x00)].
        #expect(src.feed(down(.key(0x00), app: "com.apple.Finder", repeat: true)) == .consume)
        #expect(sink.values == [.down(.left)], "a repeat elsewhere must not lift it")

        #expect(src.feed(up(.key(0x00), app: "com.apple.Finder")) == .consume)
        #expect(sink.values == [.down(.left), .up(.left)])
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }

    /// The release can arrive with no pending-up behind it — a reload
    /// cleared the table between the down and the up. The button still has
    /// to lift: the ledger is keyed on the trigger, not on the entry.
    @Test func releaseLiftsEvenWithNoPendingUp() throws {
        let (ctrl, src, sink) = try wired([clickBinding()])

        src.feed(down(.key(0x00)))
        // Drop just the pending-up table, leaving the hold open — what a
        // partially-applied reset looks like.
        ctrl.clearPendingUpsForTesting()
        #expect(src.feed(up(.key(0x00))) == .passthrough)
        #expect(sink.values == [.down(.left), .up(.left)], "lifted regardless")
    }

    /// A reload wipes daemon state. The binding that owns the hold may be
    /// gone from the new config, which would leave a button down with
    /// nothing able to lift it — and every click the user tries to fix it
    /// with would be a drag.
    @Test func reloadLiftsAHeldButton() throws {
        let (ctrl, src, sink) = try wired([clickBinding()])

        src.feed(down(.key(0x00)))
        #expect(sink.values == [.down(.left)])

        // startForTesting resets the spine exactly as a reload does. The
        // reset runs before the seams are restored, so the sink still sees
        // the release it caused.
        try ctrl.startForTesting(matcher: Matcher(bindings: [], excludeApps: []))
        #expect(sink.values == [.down(.left), .up(.left)], "reload lifts it")
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }

    /// `daemon --pause` means "chord stops eating input", and a held button
    /// is the loudest form of it. The paused hot path returns before the
    /// matcher, so the release that would normally lift the button never
    /// gets there — pausing has to lift it directly.
    @Test func pauseLiftsAHeldButton() throws {
        let (ctrl, src, sink) = try wired([clickBinding()])

        src.feed(down(.key(0x00)))
        ctrl.setPausedForTesting(true)
        #expect(sink.values == [.down(.left), .up(.left)], "pausing lifts it")
        #expect(ctrl.mouseHoldStatus().isEmpty)
        ctrl.setPausedForTesting(false)
    }

    /// Daemon shutdown.
    @Test func daemonStopLiftsAHeldButton() throws {
        let (ctrl, src, sink) = try wired([clickBinding()])

        src.feed(down(.key(0x00)))
        ctrl.stop()
        #expect(sink.values == [.down(.left), .up(.left)], "lifted once, not twice")
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }

    /// The `max-ms` watchdog. Unlike the other four exits this one cannot be
    /// reached by feeding events — it exists precisely for the case where
    /// the release edge never arrives (an unplugged dongle, a dropped v-key
    /// release report), so it is driven through the injected scheduler.
    @Test func theWatchdogLiftsAButtonWhoseReleaseNeverArrives() throws {
        let clock = ManualScheduler()
        let (ctrl, src, sink) = try wired([clickBinding()])
        mouseScheduler = clock

        src.feed(down(.key(0x00)))
        #expect(clock.scheduleCount == 1, "pressing arms the watchdog")

        clock.fireAll()  // max-ms elapses with no release in sight
        #expect(sink.values == [.down(.left), .up(.left)], "the watchdog lifts it")
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }

    /// A normal release must cancel the watchdog, or a later, unrelated
    /// press would be lifted by the previous one's pending fire.
    @Test func aNormalReleaseCancelsTheWatchdog() throws {
        let clock = ManualScheduler()
        let (_, src, sink) = try wired([clickBinding()])
        mouseScheduler = clock

        src.feed(down(.key(0x00)))
        src.feed(up(.key(0x00)))
        #expect(clock.cancelCount == 1)
        #expect(clock.pendingCount == 0)

        // A second press survives the first one's (already cancelled) deadline.
        src.feed(down(.key(0x00)))
        #expect(sink.values == [.down(.left), .up(.left), .down(.left)])
    }

    /// One trigger, one button. If the binding it matches changes mid-hold
    /// to a different button, the old one is lifted before the new one goes
    /// down — otherwise the trigger owns two buttons and its single release
    /// can only lift one.
    @Test func aTriggerSwitchingButtonsLiftsTheOldOne() throws {
        var safari = clickBinding("safari", trigger: .key(0x00), button: .left)
        safari.apps = ["com.apple.Safari"]
        var finder = clickBinding("finder", trigger: .key(0x00), button: .right)
        finder.apps = ["com.apple.Finder"]
        let (ctrl, src, sink) = try wired([safari, finder])

        src.feed(down(.key(0x00), app: "com.apple.Safari"))
        #expect(sink.values == [.down(.left)])

        src.feed(down(.key(0x00), app: "com.apple.Finder", repeat: true))
        #expect(sink.values == [.down(.left), .up(.left), .down(.right)])
        #expect(ctrl.mouseHoldStatus().map(\.button) == ["right"])

        src.feed(up(.key(0x00), app: "com.apple.Finder"))
        #expect(sink.values == [.down(.left), .up(.left), .down(.right), .up(.right)])
    }

    // MARK: - observability

    /// `chord query --status` has to name a live hold. A button the OS
    /// thinks is down is the failure a user cannot reason about from the
    /// outside — the machine just starts dragging.
    @Test func statusNamesTheButtonAndTheBindingHoldingIt() throws {
        let (ctrl, src, _) = try wired([
            clickBinding("thumb click", trigger: .key(0x00), button: .left)
        ])

        #expect(ctrl.mouseHoldStatus().isEmpty)
        src.feed(down(.key(0x00)))
        let held = ctrl.mouseHoldStatus()
        #expect(held.count == 1)
        #expect(held.first?.button == "left")
        #expect(held.first?.binding == "thumb click")
        src.feed(up(.key(0x00)))
        #expect(ctrl.mouseHoldStatus().isEmpty)
    }
}
