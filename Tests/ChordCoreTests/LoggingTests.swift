import Testing
@testable import ChordCore

/// The process logger is sill LogKit's family default for chord: the file
/// and the switch every chord doc, script and bug template names.
@Suite struct LoggingTests {
    @Test func processLoggerWritesTheChordLog() {
        #expect(log.path == "/tmp/chord.log")
    }
}
