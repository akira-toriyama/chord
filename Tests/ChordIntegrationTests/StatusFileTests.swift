import ChordAdapterTest
import ChordCore
import Dispatch
import Synchronization
import Testing

@testable import ChordApp

/// Stands in for the disk: it keeps the statuses it was given, and holds each
/// write until [release].
private final class SlowDisk: Sendable {
    private let written = Mutex<[String]>([])
    private let started = DispatchSemaphore(value: 0)
    private let free = DispatchSemaphore(value: 0)

    /// The status of each line written so far, without its time.
    var statuses: [String] { written.withLock { $0 } }

    func file() -> StatusFile {
        StatusFile { [self] line in
            started.signal()
            // The limit ends a test in which the writer waits for its own test.
            _ = free.wait(timeout: .now() + 5)
            let status = line.split(separator: "\t").last.map { String($0.dropLast()) }
            written.withLock { $0.append(status ?? line) }
        }
    }

    func waitForAWrite() -> Bool { started.wait(timeout: .now() + 5) == .success }
    func release(_ writes: Int = 1) { for _ in 0..<writes { free.signal() } }
}

@Suite(.serialized) @MainActor
struct StatusFileTests {

    private func wired(_ disk: SlowDisk, _ bindings: [Binding]) throws -> (
        Controller, TestEventSource
    ) {
        let source = TestEventSource()
        let controller = Controller(source: source, statusFile: disk.file())
        try controller.startForTesting(matcher: Matcher(bindings: bindings, excludeApps: []))
        return (controller, source)
    }

    private func key(_ code: UInt16) -> InputEvent {
        InputEvent(trigger: .key(code), modifiers: [], frontmostBundleID: nil, kind: .down)
    }

    @Test func aFiredBindingIsAnsweredWhileTheDiskIsBusy() throws {
        let disk = SlowDisk()
        let (controller, source) = try wired(
            disk,
            [Binding(name: "a", trigger: .key(0), modifiers: [], apps: nil, action: .noop)])

        #expect(source.feed(key(0)) == .consume)
        #expect(disk.waitForAWrite())
        #expect(source.feed(key(0)) == .consume)
        #expect(disk.statuses == [], "both keys were answered before a write ended")

        disk.release(3)
        withExtendedLifetime(controller) {}
    }

    /// `daemon --toggle` reads "paused" from the file, so a binding that fired
    /// before the pause must not land after it.
    @Test func theLastLineWins() {
        let disk = SlowDisk()
        let file = disk.file()
        file.write("fired a")
        #expect(disk.waitForAWrite())
        file.write("fired b")
        file.write("paused bindings=1")
        disk.release(3)
        file.flush()
        #expect(disk.statuses == ["fired a", "paused bindings=1"])
    }

    /// The process exits right after `stop`.
    @Test func stopReturnsOnceItsLineIsWritten() throws {
        let disk = SlowDisk()
        let (controller, _) = try wired(disk, [])
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { disk.release() }
        controller.stop()
        #expect(disk.statuses == ["stopped"])
    }
}
