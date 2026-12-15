import Foundation

/// The per-event stream `chord daemon --watch` tails (chord 0.9.0+) —
/// chord's own channel next to the shared process logger ([log]).
///
/// It is not a log level, which is why it is not LogKit: **the file's
/// existence is the subscription signal.** `chord daemon --watch` creates
/// (truncates) `/tmp/chord-watch.log`; the daemon appends one line per event
/// only while the file exists, and `rm /tmp/chord-watch.log` silences it at
/// once. LogKit's logger creates its file and re-creates it after an unlink,
/// which is exactly what this channel must never do. Lines go to this file
/// only — never to stderr, never to `/tmp/chord.log`.
public enum WatchLog {
    public static let path = "/tmp/chord-watch.log"

    private static let lock = NSLock()
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// Appends `[<ISO-8601 timestamp>] <message>` when the file exists; a
    /// cheap no-op (one `stat`, the message never built) when it does not.
    ///
    /// `path` defaults to the canonical [path]; production never passes it.
    /// The seam exists for tests: a unit test points at an isolated temp file
    /// so its assertions don't race other suites that drive the real
    /// Controller (which writes to the default path) under Swift Testing's
    /// parallel-by-default execution.
    public static func append(
        _ message: @autoclosure () -> String,
        to path: String = path
    ) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        let line = "[\(formatter.string(from: Date()))] \(message())\n"
        lock.lock()
        defer { lock.unlock() }
        guard let h = FileHandle(forWritingAtPath: path) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(line.utf8))
    }
}
