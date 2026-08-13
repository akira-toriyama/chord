import Foundation

/// `action-mouse` — the one action that posts a mouse BUTTON.
///
/// Until chord 3.1.0 mouse buttons were input-only citizens: `input =
/// "mouse.side1"` bound one, but no action could emit one. This closes that
/// asymmetry, and it does so as a **press-follow** action rather than a
/// fire-and-forget click: the key-down posts `mouseDown`, the paired key-up
/// posts `mouseUp`, and everything the OS does in between — text selection,
/// window dragging, drag-and-drop — happens because the button really is
/// held for that span. A click-shaped action (down and up in the same
/// instant) would be simpler and could not drag at all, which is most of
/// what a remapped left button is for.
///
/// That makes this the second action with a DURATION, so it inherits
/// drag-scroll's whole discipline: a Controller-owned ledger, a watchdog,
/// and a release on every daemon-state transition. The failure it guards
/// against is worse than drag-scroll's, though — a pinned cursor is
/// recoverable by releasing the trigger, whereas a button the OS believes is
/// still down turns every subsequent pointer movement into a drag. See
/// `Controller+MouseButton.swift` for the five exits.
///
/// Everything here is pure data; the CGEvent post, the modifier-flag read
/// and the click-state bookkeeping all live in the Adapter
/// (`ActionDispatcher.postMouse`).
public struct MouseActionSpec: Hashable, Sendable {
    /// Hard watchdog ceiling, in ms. Matches [DragScrollSpec.defaultMaxMs]
    /// deliberately: both bound the same failure — a release edge that never
    /// arrives (a dropped v-key release report, a dongle unplugged
    /// mid-press) — and a user who has tuned one has the same span in mind
    /// for the other. 30s is well past any deliberate drag while still being
    /// a bound.
    public static let defaultMaxMs = 30_000

    /// Which button to hold down. Named by [MouseButton.name], the same
    /// vocabulary `trigger.name` uses on the wire.
    public var button: MouseButton
    /// Auto-release after this many ms, whatever happens to the release edge.
    public var maxMs: Int

    public init(
        button: MouseButton,
        maxMs: Int = MouseActionSpec.defaultMaxMs
    ) {
        self.button = button
        self.maxMs = maxMs
    }
}

/// One edge of a held button, as the App layer hands it to the Adapter.
///
/// A press and a release are the same operation with one field flipped, and
/// keeping them in one type is what lets the Controller route both through a
/// single seam — the DEBUG sink a test substitutes, so the suite can assert
/// on the arm/disarm ledger without firing real clicks into whatever window
/// happens to be frontmost on the machine running it.
public enum MouseButtonEdge: Hashable, Sendable {
    case down(MouseButton)
    case up(MouseButton)

    public var button: MouseButton {
        switch self {
        case .down(let b), .up(let b): return b
        }
    }

    public var isDown: Bool {
        if case .down = self { return true }
        return false
    }
}
