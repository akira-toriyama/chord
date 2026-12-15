import ChordCore
import DaemonKit
import Foundation

// IPC between the chord daemon and its own CLI. Three shapes, split by
// direction and payload (chord's CLAUDE.md §CLI surface):
//
//   • CONTROL (`daemon --reload` / `--quit` / `--pause` / `--resume` /
//     `--toggle`) is write-only, over the link below: a client verb checks
//     that a daemon holds `/tmp/chord.lock`, then posts one command; the
//     daemon's `Controller.installControlIPC` reacts on the main actor.
//   • The ONE SCALAR STATUS LINE is the status file the daemon rewrites on
//     start / reload / pause / each dispatch (`Control.writeStatus`), read
//     by `daemon --show` and `daemon --toggle` while a daemon runs.
//   • STRUCTURED READS (`chord query --…`) are the AF_UNIX
//     request/response socket at [QuerySchema.socketPath] (`Control.query`).

extension ChordApp {
    /// The daemon's link to its own CLI (sill DaemonKit, sill
    /// docs/daemon-link.md): liveness by the lock the daemon holds, the
    /// DistributedNotificationCenter name commands travel on, and the
    /// status file. The DNC name and the status path are FROZEN (the lock
    /// path is DaemonKit's default, `/tmp/chord.lock`).
    static let link = DaemonLink(app: "chord", controlName: "com.chord.app.control")
}

/// The commands a client posts to the running daemon, and the vocabulary
/// the daemon's control observer switches over — one list, so a command the
/// daemon does not handle cannot compile. Each is the verb's stem
/// (`daemon --reload` posts `reload`); `rawValue` is the wire string and is
/// FROZEN from chord 5.0.0 on. chord 4.x and earlier posted the command as
/// the notification NAME (`chord.reload`, with `com.chord.app.control` as
/// the object), so a 4.x daemon and a 5.x CLI do not reach each other —
/// restart the daemon after upgrading.
enum ControlCommand: String, CaseIterable, Sendable {
    case reload, quit, pause, resume

    /// The `daemon` verb that posts this command.
    var verb: String { "--\(rawValue)" }
}

public enum Control {

    /// Rewrite the daemon's status file with one line:
    /// `<ISO-8601 time>\t<status>`. `daemon --toggle` reads "paused" from
    /// it, so a paused daemon's status starts with `paused `. Called from the
    /// tap thread too (each fired binding); the write is atomic.
    public static func writeStatus(_ status: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date()))\t\(status)\n"
        do {
            try ChordApp.link.writeStatus(line)
        } catch {
            log.line("status: cannot write \(ChordApp.link.statusPath) — \(error)")
        }
    }

    /// Read-only query to the running daemon over the AF_UNIX
    /// request/response socket ([QuerySchema.socketPath]). Sends one
    /// request line, reads the JSON reply to EOF, returns it verbatim
    /// (the daemon owns the wire format). Returns nil when nothing answers:
    /// a missing socket file, a refused connect (a stale socket after a
    /// crash), or no reply within `timeout` — a short socket timeout caps
    /// a wedged daemon, so a query never blocks forever. Whether a daemon
    /// runs at all is the link's answer, asked first (`requireRunning`).
    public static func query(
        _ request: QuerySchema.Request,
        timeout: TimeInterval = 2.0
    ) -> String? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        guard let (addr, len) = makeUnixSocketAddr(path: QuerySchema.socketPath)
        else { return nil }  // fd closed by the `defer` above
        let connected = withUnsafePointer(to: addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) }
        }
        guard connected == 0 else { return nil }  // ENOENT / ECONNREFUSED → no answer

        var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
        setsockopt(
            fd, SOL_SOCKET, SO_RCVTIMEO, &tv,
            socklen_t(MemoryLayout<timeval>.size))
        setsockopt(
            fd, SOL_SOCKET, SO_SNDTIMEO, &tv,
            socklen_t(MemoryLayout<timeval>.size))
        var noSig: Int32 = 1
        setsockopt(
            fd, SOL_SOCKET, SO_NOSIGPIPE, &noSig,
            socklen_t(MemoryLayout<Int32>.size))

        // Send the request line.
        let reqBytes = Array(request.line.utf8)
        reqBytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var off = 0
            while off < reqBytes.count {
                let n = write(fd, base + off, reqBytes.count - off)
                if n > 0 { off += n; continue }
                if n < 0 && errno == EINTR { continue }  // interrupted — retry
                break  // timeout / peer gone
            }
        }

        // Read the reply to EOF.
        var out = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = chunk.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n > 0 { out.append(contentsOf: chunk[0..<n]); continue }
            if n < 0 && errno == EINTR { continue }  // interrupted — retry
            break  // EOF / timeout / error
        }
        guard !out.isEmpty else { return nil }
        return String(decoding: out, as: UTF8.self)
    }
}
