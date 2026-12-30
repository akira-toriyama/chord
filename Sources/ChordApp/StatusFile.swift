import ChordCore
import DaemonKit
import Foundation
import Synchronization

/// The daemon's end of `/tmp/chord.status`, the one line that `daemon --show`
/// and `daemon --toggle` read.
///
/// The tap callback calls [write] for each fired binding, and must not wait
/// for the disk. While the disk of a VM was busy, one write took 6.6 s, and
/// more than half of the keys of a binding were typed into the app
/// (macOS 27.3, 2026-12-30). So a queue of its own does the writing.
public final class StatusFile: Sendable {
    private let queue = DispatchQueue(label: "chord.status", qos: .userInitiated)
    /// The line that the queue has not started to write yet.
    private let due = Mutex<String?>(nil)
    private let replace: @Sendable (String) throws -> Void

    public convenience init() {
        self.init { try ChordApp.link.writeStatus($0) }
    }

    /// `replace` puts a line in the place of the file's text. Tests pass their
    /// own, so that they leave the file of a running daemon alone.
    init(replace: @escaping @Sendable (String) throws -> Void) {
        self.replace = replace
    }

    /// Soon make `<ISO-8601 time>\t<status>` the file's line. The last call
    /// wins: a line that still waits gives way to a newer one, and never
    /// lands after it. `daemon --toggle` reads "paused" from the file, so a
    /// paused daemon's status starts with `paused `.
    public func write(_ status: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date()))\t\(status)\n"
        due.withLock { $0 = line }
        queue.async { [self] in
            guard let line = due.withLock({ $0.take() }) else { return }
            do {
                try replace(line)
            } catch {
                log.line("status: cannot write \(ChordApp.link.statusPath) — \(error)")
            }
        }
    }

    /// Wait until the last line is in the file. For a process that is about
    /// to exit, never for the tap callback.
    public func flush() { queue.sync {} }
}
