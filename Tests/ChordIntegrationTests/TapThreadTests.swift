import ChordCore
import CoreGraphics
import Foundation
import Synchronization
import Testing

@testable import ChordAdapterMacOS

/// Stands in for the window server's end of a tap: a Mach port that gives the
/// tap's callback one event per [send], on whichever run loop the source of
/// the port was added to. No tap is installed, and no event is posted.
///
/// The port has no info in its context, or `CGEvent.tapEnable` would read that
/// as its own and crash. It leaves a port without one alone.
private final class FakeTap: @unchecked Sendable {
    private static let all = Mutex<[mach_port_t: FakeTap]>([:])

    private let lock = NSLock()
    private var port: CFMachPort?
    private var callback: CGEventTapCallBack?
    private var userInfo: UnsafeMutableRawPointer?
    private var next: (event: CGEvent, answer: (Bool) -> Void)?

    var create: TapThread.CreateTap {
        { [self] _, callback, userInfo in
            let port = CFMachPortCreate(
                nil,
                { port, _, _, _ in
                    let tap = FakeTap.all.withLock { $0[CFMachPortGetPort(port)] }
                    tap?.deliver()
                }, nil, nil)
            FakeTap.all.withLock { $0[CFMachPortGetPort(port)] = self }
            lock.lock()
            self.port = port
            self.callback = callback
            self.userInfo = userInfo
            lock.unlock()
            return port
        }
    }

    private func deliver() {
        lock.lock()
        let callback = self.callback!
        let userInfo = self.userInfo
        let next = self.next!
        lock.unlock()
        let proxy = OpaquePointer(bitPattern: 1)!
        next.answer(callback(proxy, next.event.type, next.event, userInfo) != nil)
    }

    /// Whether the event reaches the app. Blocks the calling thread until the
    /// callback has answered; nil when it does not within 10 s.
    func send(_ event: CGEvent) -> Bool? {
        nonisolated(unsafe) var reachesApp: Bool?
        let answered = DispatchSemaphore(value: 0)
        let answer = { (passed: Bool) in
            reachesApp = passed
            answered.signal()
        }
        lock.lock()
        next = (event, answer)
        lock.unlock()
        var message = mach_msg_header_t()
        message.msgh_bits = UInt32(MACH_MSG_TYPE_MAKE_SEND)
        message.msgh_size = UInt32(MemoryLayout<mach_msg_header_t>.size)
        message.msgh_remote_port = CFMachPortGetPort(port)
        guard mach_msg(&message, MACH_SEND_MSG, message.msgh_size, 0, 0, 0, 0) == KERN_SUCCESS,
            answered.wait(timeout: .now() + 10) == .success
        else { return nil }
        return reachesApp
    }
}

/// The two taps against a main thread that is busy: each test blocks it until
/// the callback has answered.
@MainActor
struct TapThreadTests {

    private func key(_ code: CGKeyCode, up: Bool = false) throws -> CGEvent {
        try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: !up))
    }

    /// Returns once the tap thread has finished what it was given before.
    private func settle() {
        let done = DispatchSemaphore(value: 0)
        TapThread.perform { done.signal() }
        done.wait()
    }

    @Test func aKeyIsAnsweredWhileTheMainThreadIsBlocked() throws {
        let tap = FakeTap()
        let source = MacOSEventSource(createTap: tap.create)
        nonisolated(unsafe) var seen: [EventKind] = []
        try source.start { event in
            guard event.trigger == .key(38) else { return .passthrough }
            seen.append(event.kind)
            return .consume
        }
        defer { source.stop() }

        #expect(tap.send(try key(38)) == false)
        #expect(tap.send(try key(38, up: true)) == false)
        #expect(tap.send(try key(40)) == true)
        #expect(seen == [.down, .up])
    }

    /// A callback can still start after `stop` has returned, and nobody else
    /// may own the source by then.
    @Test func aStoppedSourceLivesUntilItsTapIsGone() throws {
        let resume = DispatchSemaphore(value: 0)
        TapThread.perform { resume.wait() }
        weak var weakSource: MacOSEventSource?
        do {
            let source = MacOSEventSource(createTap: FakeTap().create)
            weakSource = source
            try source.start { _ in .passthrough }
            source.stop()
        }
        #expect(weakSource != nil)
        resume.signal()
        settle()
        #expect(weakSource == nil)
    }

    @Test func thePointerStaysPinnedWhileTheMainThreadIsBlocked() throws {
        let tap = FakeTap()
        nonisolated(unsafe) var warps = 0
        nonisolated(unsafe) var deltas: [MotionDelta] = []
        let source = MacOSMotionSource(createTap: tap.create) { _ in warps += 1 }
        try source.start { deltas.append($0) }
        defer { source.stop() }
        let move = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: .zero, mouseButton: .left))
        move.setIntegerValueField(.mouseEventDeltaX, value: 3)
        move.setIntegerValueField(.mouseEventDeltaY, value: -2)

        #expect(tap.send(move) == true)
        source.setCapturing(true)
        #expect(tap.send(move) == false)
        source.setCapturing(false)
        #expect(tap.send(move) == true)
        #expect(warps == 1)
        #expect(deltas == [MotionDelta(dx: 3, dy: -2)])
    }
}
