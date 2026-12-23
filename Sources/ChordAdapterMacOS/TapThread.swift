import CoreGraphics
import Foundation

/// The thread whose run loop calls chord's event taps.
///
/// macOS turns a tap off when its callback gives no answer for about a
/// second, and hands the waiting event to the app. With the source on the
/// main run loop, a main thread that was busy (a config load, an AppKit
/// call) typed the user's shortcuts into the app. Nothing but the tap
/// callbacks belongs on this thread, for the same reason.
///
/// A callback that is itself too slow still runs into that limit, which is
/// what keeps chord from holding the keyboard for good: the app gets the
/// key, and the callback turns the tap on again when it is back.
enum TapThread {
    /// `CGEvent.tapCreate` for a head-inserted session tap, or a stand-in
    /// in a test.
    typealias CreateTap =
        @Sendable (
            CGEventMask, CGEventTapCallBack, UnsafeMutableRawPointer
        ) -> CFMachPort?

    static let createSessionTap: CreateTap = { mask, callback, userInfo in
        CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: userInfo)
    }

    /// It lives as long as the process, and sleeps between events.
    nonisolated(unsafe) static let runLoop: CFRunLoop = {
        nonisolated(unsafe) var runLoop: CFRunLoop?
        let started = DispatchSemaphore(value: 0)
        let thread = Thread {
            runLoop = CFRunLoopGetCurrent()
            // A run loop with nothing to wait for returns at once.
            RunLoop.current.add(NSMachPort(), forMode: .common)
            started.signal()
            CFRunLoopRun()
        }
        thread.name = "chord.tap"
        thread.qualityOfService = .userInteractive
        thread.start()
        started.wait()
        return runLoop!
    }()

    /// Run `work` in the next turn of the run loop, never inside a callback.
    static func perform(_ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(runLoop)
    }

    /// Create a tap for `mask` that this thread calls with `owner` as its
    /// user info. The tap keeps `owner` alive until [remove]. Nil without the
    /// Accessibility grant.
    static func add<Owner: AnyObject & Sendable>(
        _ mask: CGEventMask, owner: Owner,
        callback: CGEventTapCallBack, create: CreateTap
    ) -> CFMachPort? {
        let userInfo = Unmanaged.passRetained(owner)
        guard let port = create(mask, callback, userInfo.toOpaque()) else {
            userInfo.release()
            return nil
        }
        CFRunLoopAddSource(
            runLoop, CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        CFRunLoopWakeUp(runLoop)
        return port
    }

    /// Turn the tap off, and give it and `owner` up once no callback runs. A
    /// callback may still start before that.
    static func remove<Owner: AnyObject & Sendable>(_ port: CFMachPort, owner: Owner) {
        CGEvent.tapEnable(tap: port, enable: false)
        nonisolated(unsafe) let port = port
        perform {
            CFMachPortInvalidate(port)
            Unmanaged.passUnretained(owner).release()
        }
    }
}
