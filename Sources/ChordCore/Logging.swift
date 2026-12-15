import LogKit

/// The process-wide logger: `/tmp/chord.log`, switched by `CHORD_DEBUG`
/// (sill LogKit's family shape — presence is the signal, there is no
/// `--debug` flag). `log.line` always reaches the file; `log.debug` only
/// while the switch is on, and with it on both levels mirror to stderr so a
/// foreground run streams live while a brew / launchd run stays quiet.
///
/// A global `let`, not an injected value, because every layer logs (the
/// tap thread included — `Log` is lock-guarded and `Sendable`) and a daemon
/// has exactly one process to log for. It lives in ChordCore so the Adapter
/// and App modules reach it without crossing the layer rules.
///
/// chord's one extension, the per-event `daemon --watch` stream, is not a
/// log level and does not go through here: see [WatchLog].
public let log = Log(app: "chord")
