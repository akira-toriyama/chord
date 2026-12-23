import AppKit
import ChordCore
import CoreGraphics
import Foundation

/// CGEventTap-backed [MotionSource] — relative pointer motion for
/// `action-drag-scroll`, plus the cursor pin that makes the mode a
/// scroll rather than a drag.
///
/// **Why a second tap.** Motion is high-rate (~96 events/s on this
/// hardware) and a tap in the mask means the WindowServer round-trips
/// every one of them through chord before delivering it. The main tap's
/// mask therefore stays keyboard + discrete-mouse, and this one is
/// * created only when the config declares an `action-drag-scroll`
///   binding (`Controller.maybeStartMotionSource`), and
/// * `tapEnable`d only for the span the trigger is actually held.
/// A config without drag-scroll never creates it; a config with one
/// pays nothing between drags. Same least-privilege shape as the
/// conditional [VKeyHIDSource] install.
///
/// **The pin.** Consuming motion events does NOT stop the cursor — the
/// WindowServer moves the pointer from the HID stream, upstream of the
/// session tap. The cursor is held still by warping it back to the
/// anchor on every event. `CGWarpMouseCursorPosition` generates no
/// tap-visible event of its own (measured: 100 warps with the mouse
/// physically still produced 0 `mouseMoved`), so warping cannot feed
/// itself, and the deltas we read stay the true hardware deltas.
///
/// Warping, rather than `CGAssociateMouseAndMouseCursorPosition(false)`,
/// is deliberate: disassociation is process-external global state, so a
/// crash mid-drag would leave the user's pointer dead until logout. A
/// crash mid-warp just stops warping.
///
/// Threading: identical to [MacOSEventSource] — `start` / `stop` are
/// `@MainActor`, and the callback runs on the [TapThread]. The key-down that
/// opens the mode is answered there while the main thread is busy, so the pin
/// has to hold there too. `setCapturing` acts at once on whichever thread
/// calls it.
public final class MacOSMotionSource: MotionSource, @unchecked Sendable {
    /// Guards the four fields below.
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var handler: (@Sendable (MotionDelta) -> Void)?

    /// Where the cursor is pinned for the current drag. Written on arm,
    /// read on every motion event.
    private var anchor: CGPoint?
    /// Whether delivery is armed. Distinguishes "we disabled the tap" from
    /// "the system disabled the tap", so the watchdog re-enable in the
    /// callback doesn't resurrect a mode we deliberately ended.
    private var capturing = false

    private let createTap: TapThread.CreateTap
    private let warp: @Sendable (CGPoint) -> Void

    public convenience init() {
        self.init(createTap: TapThread.createSessionTap) { CGWarpMouseCursorPosition($0) }
    }

    init(createTap: @escaping TapThread.CreateTap, warp: @escaping @Sendable (CGPoint) -> Void) {
        self.createTap = createTap
        self.warp = warp
    }

    @MainActor
    public func start(
        handler: @escaping @Sendable (MotionDelta) -> Void
    ) throws {
        if lock.withLock({ tap != nil }) {
            log.line("motion-tap: already installed")
            return
        }
        lock.withLock { self.handler = handler }

        // `mouseMoved` covers the no-button case. The `*Dragged` variants
        // are what the OS sends instead once a mouse button is down —
        // which is the normal state when the drag-scroll trigger IS a
        // mouse button (`input = "side1"`).
        let types: [CGEventType] = [
            .mouseMoved,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged
        ]
        var mask: CGEventMask = 0
        for t in types { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }

        guard
            let port = TapThread.add(
                mask, owner: self, callback: MacOSMotionSource.tapCallback, create: createTap)
        else {
            log.line("motion-tap: tapCreate failed — Accessibility not granted?")
            throw EventTapError.tapCreateFailed
        }
        // Installed DISARMED: nothing is delivered until a drag-scroll
        // binding fires. This is the whole point of the separate tap.
        CGEvent.tapEnable(tap: port, enable: false)
        lock.withLock { tap = port }
        log.line("motion-tap: installed, disarmed (mask=0x\(String(mask, radix: 16)))")
    }

    @MainActor
    public func stop() {
        setCapturing(false)
        let port = lock.withLock {
            defer {
                tap = nil
                handler = nil
            }
            return tap
        }
        if let port { TapThread.remove(port, owner: self) }
        log.line("motion-tap: stopped")
    }

    /// The tap is switched inside the lock, so that of two threads the last
    /// to change `capturing` is also the last to switch it.
    public nonisolated func setCapturing(_ on: Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let port = tap, capturing != on else { return }
        capturing = on
        if on {
            // Latch where the cursor is now; every motion event warps back
            // here until the mode ends.
            anchor = CGEvent(source: nil)?.location
            CGEvent.tapEnable(tap: port, enable: true)
            log.debug("motion-tap: armed (anchor=\(anchor.map(String.init(describing:)) ?? "?"))")
        } else {
            CGEvent.tapEnable(tap: port, enable: false)
            anchor = nil
            // Debug, like its `armed` counterpart: the user-visible event
            // is the Controller's `drag-scroll: stop` line one layer up,
            // and this fires on every drag.
            log.debug("motion-tap: disarmed")
        }
    }

    private static let tapCallback: CGEventTapCallBack = {
        _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let me = Unmanaged<MacOSMotionSource>
            .fromOpaque(refcon).takeUnretainedValue()

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Only resurrect a tap the system disabled under us. Our own
            // `tapEnable(false)` can surface here too, and re-enabling
            // that would restart a mode the user just ended.
            me.lock.withLock {
                guard me.capturing, let port = me.tap else { return }
                CGEvent.tapEnable(tap: port, enable: true)
                log.line("motion-tap: re-enabled after \(type.rawValue)")
            }
            return Unmanaged.passUnretained(event)
        }

        // Armed ⇒ the pointer belongs to chord for this span: pin it, read
        // the delta, and swallow the event so nothing downstream sees a
        // pointer that (visually) never moved.
        let (handler, anchor) = me.lock.withLock {
            me.capturing ? (me.handler, me.anchor) : (nil, nil)
        }
        guard let handler else { return Unmanaged.passUnretained(event) }
        if let anchor { me.warp(anchor) }
        let dx = event.getIntegerValueField(.mouseEventDeltaX)
        let dy = event.getIntegerValueField(.mouseEventDeltaY)
        // No per-event log.debug here on purpose: this fires ~96×/s while
        // armed, which is the one place the gated-logging cost is real.
        handler(MotionDelta(dx: Double(dx), dy: Double(dy)))
        return nil
    }
}
