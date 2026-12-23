import AppKit
import ChordCore
import CoreGraphics
import Foundation

/// CGEventTap-backed event source. Sole place in the codebase that
/// touches `CGEventTap*` / `CGEvent` / `CFMachPort` APIs.
///
/// Critical contract: the tap callback runs on the [TapThread], never
/// on the main thread, and *must* return synchronously with consume /
/// pass. The `EventSource.start(handler:)` closure is called inline from
/// that callback, so it must not wait for the main thread.
///
/// Re-entrancy: `ActionDispatcher.postKeys` posts synthetic events
/// via `.cghidEventTap`, which means our own tap sees them. To
/// avoid an infinite loop we tag every synthetic event with
/// [syntheticUserData] in its `.eventSourceUserData` field and
/// short-circuit on the way back in.
public final class MacOSEventSource: EventSource, @unchecked Sendable {
    /// One bit chord owns in `kCGEventSourceUserData` — set on
    /// every synthetic event the dispatcher posts, checked on the
    /// way back into the tap.
    public static let syntheticUserData: Int64 = 0x43_48_4F_52_44_00  // 'CHORD\0'

    /// Guards the two fields below: `start` / `stop` write them on the main
    /// thread, the callback reads them on the [TapThread].
    private let lock = NSLock()
    private var tap: CFMachPort?
    private var handler: (@Sendable (InputEvent) -> EventOutcome)?

    private let createTap: TapThread.CreateTap

    public convenience init() { self.init(createTap: TapThread.createSessionTap) }

    init(createTap: @escaping TapThread.CreateTap) { self.createTap = createTap }

    @MainActor
    public func start(
        handler: @escaping @Sendable (InputEvent) -> EventOutcome
    ) throws {
        if lock.withLock({ tap != nil }) {
            log.line("event-tap: already installed")
            return
        }
        lock.withLock { self.handler = handler }

        // Built piecewise — a single 10-OR expression hits the Swift
        // type-checker's complexity budget on this stdlib.
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .leftMouseUp,
            .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp,
            .scrollWheel
        ]
        var mask: CGEventMask = 0
        for t in types { mask |= CGEventMask(1) << CGEventMask(t.rawValue) }

        guard
            let port = TapThread.add(
                mask, owner: self, callback: MacOSEventSource.tapCallback, create: createTap)
        else {
            log.line("event-tap: tapCreate failed — Accessibility not granted?")
            throw EventTapError.tapCreateFailed
        }
        CGEvent.tapEnable(tap: port, enable: true)
        lock.withLock { tap = port }
        log.line("event-tap: installed (mask=0x\(String(mask, radix: 16)))")
    }

    /// An event that is in the callback right now still gets its answer;
    /// every later one passes.
    @MainActor
    public func stop() {
        let port = lock.withLock {
            defer {
                tap = nil
                handler = nil
            }
            return tap
        }
        if let port { TapThread.remove(port, owner: self) }
        log.line("event-tap: stopped")
    }

    private static let tapCallback: CGEventTapCallBack = {
        proxy, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let me = Unmanaged<MacOSEventSource>
            .fromOpaque(refcon).takeUnretainedValue()

        // Re-enable our tap if the system disabled it (most often
        // because the callback overran the watchdog deadline).
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = me.lock.withLock({ me.tap }) {
                CGEvent.tapEnable(tap: port, enable: true)
                log.line("event-tap: re-enabled after \(type.rawValue)")
            }
            return Unmanaged.passUnretained(event)
        }

        // Skip events we posted ourselves.
        if event.getIntegerValueField(.eventSourceUserData)
            == MacOSEventSource.syntheticUserData
        {
            return Unmanaged.passUnretained(event)
        }

        guard let handler = me.lock.withLock({ me.handler }),
            let input = me.makeInputEvent(from: event, type: type)
        else {
            return Unmanaged.passUnretained(event)
        }

        switch handler(input) {
        case .passthrough:
            return Unmanaged.passUnretained(event)
        case .consume:
            return nil
        }
    }

    private func makeInputEvent(
        from event: CGEvent, type: CGEventType
    ) -> InputEvent? {
        let mods = readModifiers(event.flags)
        let frontmost = FrontmostTracker.shared.bundleID
        let inputSourceID = InputSourceTracker.shared.id

        switch type {
        case .keyDown:
            let raw = event.getIntegerValueField(.keyboardEventKeycode)
            // macOS sends `keyDown` events with the autorepeat flag set
            // for typematic repeats while a key is held. Surface that
            // here so the Controller can apply per-binding RepeatStrategy.
            let isRepeat =
                event.getIntegerValueField(
                    .keyboardEventAutorepeat) != 0
            // Strip the modifier bits from the modifiers we expose
            // to bindings — the raw flag mask includes the
            // numeric-keypad / device-dependent bits we don't
            // bind on. (Already handled by readModifiers.)
            return InputEvent(
                trigger: .key(UInt16(truncatingIfNeeded: raw)),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .down,
                isRepeat: isRepeat,
                inputSourceID: inputSourceID
            )

        case .keyUp:
            let raw = event.getIntegerValueField(.keyboardEventKeycode)
            return InputEvent(
                trigger: .key(UInt16(truncatingIfNeeded: raw)),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .up,
                inputSourceID: inputSourceID
            )

        case .flagsChanged:
            // Pure modifier transitions never match a binding's
            // trigger — but v2's hold-while machinery needs to see
            // them to clear bound variables when their modifier mask
            // is released. Routed via `.modifiersChanged` so the
            // Controller can branch before consulting the matcher.
            return InputEvent(
                trigger: .key(0),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .modifiersChanged,
                inputSourceID: inputSourceID
            )

        case .leftMouseDown:
            return InputEvent(
                trigger: .mouseButton(.left),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .down,
                inputSourceID: inputSourceID)
        case .leftMouseUp:
            return InputEvent(
                trigger: .mouseButton(.left),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .up,
                inputSourceID: inputSourceID)
        case .rightMouseDown:
            return InputEvent(
                trigger: .mouseButton(.right),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .down,
                inputSourceID: inputSourceID)
        case .rightMouseUp:
            return InputEvent(
                trigger: .mouseButton(.right),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .up,
                inputSourceID: inputSourceID)
        case .otherMouseDown:
            let n = event.getIntegerValueField(.mouseEventButtonNumber)
            let btn = MouseButton(rawValue: Int(n)) ?? .middle
            return InputEvent(
                trigger: .mouseButton(btn),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .down,
                inputSourceID: inputSourceID)
        case .otherMouseUp:
            let n = event.getIntegerValueField(.mouseEventButtonNumber)
            let btn = MouseButton(rawValue: Int(n)) ?? .middle
            return InputEvent(
                trigger: .mouseButton(btn),
                modifiers: mods,
                frontmostBundleID: frontmost,
                kind: .up,
                inputSourceID: inputSourceID)

        case .scrollWheel:
            // Wheel deltas: positive Y = up, positive X = right
            // (CoreGraphics convention; same as the trackpad).
            let dy = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let dx = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
            let dir: ScrollDirection
            if abs(dy) >= abs(dx) {
                if dy == 0 { return nil }
                dir = dy > 0 ? .up : .down
            } else {
                if dx == 0 { return nil }
                dir = dx > 0 ? .right : .left
            }
            return InputEvent(
                trigger: .scroll(dir),
                modifiers: mods,
                frontmostBundleID: frontmost,
                inputSourceID: inputSourceID)

        default:
            return nil
        }
    }

    private func readModifiers(_ flags: CGEventFlags) -> Modifiers {
        // Emit ONLY side-specific bits (plus `fn`) — the matcher
        // contract is that events carry concrete L/R info and the
        // binding's any-side bits are matched predicate-style. The
        // bit↔mask pairs live in [SideMaskTable] so adding a new
        // modifier only touches that file.
        let raw = flags.rawValue
        var m: Modifiers = []
        for (bit, mask) in SideMaskTable.entries where raw & mask != 0 {
            m.insert(bit)
        }

        // Fallback: a hardware path that sets only the abstract
        // mask (rare — some software keyboards). Default to the
        // left bit so the binding's any-side match still works
        // without spuriously matching `lcmd` strict-left bindings.
        for cat in SideMaskTable.categories
        where flags.contains(cat.mask)
            && !m.contains(cat.left) && !m.contains(cat.right)
        {
            m.insert(cat.left)
        }

        if flags.contains(.maskSecondaryFn) { m.insert(.fn) }
        return m
    }
}

public enum EventTapError: Error, CustomStringConvertible {
    case tapCreateFailed
    public var description: String {
        "CGEventTap creation failed — grant chord Accessibility access and retry"
    }
}

/// Public re-export so adapter code outside this file (the
/// dispatcher) can refer to the sentinel without knowing the type.
public enum EventTap {
    public static let syntheticUserData = MacOSEventSource.syntheticUserData
}
