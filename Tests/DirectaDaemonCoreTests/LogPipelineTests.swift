import DirectaKit
import DirectaTestSupport
import Foundation
import Testing
import os

@testable import DirectaDaemonCore

private func tempDir() throws -> URL {
    try TemporaryTree.directory(named: "pipe")
}

/** A settable clock the stores' `now` seam reads. */
private final class TestClock: Sendable {
    private let state: OSAllocatedUnfairLock<Date>

    init(_ start: Date) { state = OSAllocatedUnfairLock(initialState: start) }

    var now: Date { state.withLock { $0 } }

    func set(_ date: Date) { state.withLock { $0 = date } }
}

private let clockEpoch = Date(timeIntervalSince1970: 1_700_000_000)

@Suite(.temporaryTree) struct LogStoreTests {
    private func writeLog(_ records: [LogRecord], to url: URL) throws {
        try Data(records.map { $0.formatted() + "\n" }.joined().utf8).write(to: url)
    }

    /** The clamp is far ahead of the clock when the store opens: the old file
        rotates away and the new line is stamped now, not pinned to the future. */
    @Test func aFarFutureLastLineRotatesAtOpenAndTheClampRestartsAtNow() async throws {
        let current = try tempDir().appending(path: "current.log")
        let skewed = clockEpoch.addingTimeInterval(86_400)
        try writeLog(
            [
                LogRecord(at: clockEpoch.addingTimeInterval(-600), stream: .out, text: "old"),
                LogRecord(at: skewed, stream: .out, text: "skewed"),
            ], to: current)
        let store = LogStore(currentURL: current, now: { clockEpoch })

        await store.append(stream: .out, text: "new", at: clockEpoch)

        let live = try String(contentsOf: current, encoding: .utf8)
        #expect(LogQuery.lastRecordDate(of: current) == clockEpoch)
        #expect(!live.contains("skewed"))
        #expect(LogQuery.lastRecordDate(of: current.appendingPathExtension("1")) == skewed)
        #expect(await store.query(LogQueryOptions(streams: [.out])).map(\.text) == ["old", "skewed", "new"])
    }

    /** The clock was ahead and is corrected back mid-run: the next append
        rotates and stamps at the corrected time. */
    @Test func aClockStepBackPastToleranceMidRunRotatesAndRestartsTheClamp() async throws {
        let current = try tempDir().appending(path: "current.log")
        let clock = TestClock(clockEpoch.addingTimeInterval(3_600))
        let store = LogStore(currentURL: current, now: { clock.now })
        await store.append(stream: .out, text: "ahead", at: clock.now)

        clock.set(clockEpoch)
        let record = await store.append(stream: .out, text: "corrected", at: clock.now)

        #expect(record.at == clockEpoch)
        #expect(LogQuery.lastRecordDate(of: current) == clockEpoch)
        #expect(LogQuery.lastRecordDate(of: current.appendingPathExtension("1")) == clockEpoch.addingTimeInterval(3_600))
    }

    /** A rotation that cannot move the file leaves the future records in the
        live file, so the clamp stays at them and the file stays sorted. */
    @Test func aFailedSkewRotationKeepsTheClampAtTheNewestRecord() async throws {
        let dir = try tempDir()
        let current = dir.appending(path: "current.log")
        let skewed = clockEpoch.addingTimeInterval(86_400)
        try writeLog([LogRecord(at: skewed, stream: .out, text: "skewed")], to: current)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let store = LogStore(currentURL: current, now: { clockEpoch })

        let record = await store.append(stream: .out, text: "new", at: clockEpoch)

        #expect(record.at == skewed)
        #expect(await store.query(LogQueryOptions(streams: [.out])).map(\.at) == [skewed, skewed])
    }

    @Test func clampKeepsTimestampsMonotonic() async throws {
        let store = LogStore(currentURL: try tempDir().appending(path: "current.log"))
        let late = Date()
        let early = late.addingTimeInterval(-3600)
        let first = await store.append(stream: .out, text: "one", at: late)
        /** A clock step backwards must not write a regressing timestamp. */
        let second = await store.append(stream: .out, text: "two", at: early)
        #expect(second.at >= first.at)
    }

    @Test func rotationShiftsFamilyAndKeepsWriting() async throws {
        let current = try tempDir().appending(path: "current.log")
        let store = LogStore(currentURL: current, maxBytes: 1200)
        for index in 0..<40 {
            await store.append(stream: .out, text: "line \(index) padding padding padding")
        }
        let rotated = current.appendingPathExtension("1")
        #expect(FileManager.default.fileExists(atPath: rotated.path))
        /** The whole family still reads back in order through the query engine. */
        let all = await store.query(LogQueryOptions(streams: [.out]))
        #expect(all.count == 40)
        #expect(all.first?.text.hasPrefix("line 0 ") == true)
        #expect(all.last?.text.hasPrefix("line 39 ") == true)
    }

    /** A store opened over a log whose last record is later than the clock
        (a backward clock step across a daemon restart) stamps even its very
        first append at or after that record, one line or a burst. */
    @Test func theFirstAppendResumesTheClampFromDisk() async throws {
        let dir = try tempDir()
        let later = clockEpoch.addingTimeInterval(30)
        for burst in [false, true] {
            let current = dir.appending(path: "current-\(burst).log")
            try Data((LogRecord(at: later, stream: .out, text: "from the last run").formatted() + "\n").utf8)
                .write(to: current)
            let store = LogStore(currentURL: current, now: { clockEpoch })
            if burst {
                await store.append(stream: .out, texts: ["one", "two"], at: clockEpoch)
            } else {
                await store.append(stream: .out, text: "one", at: clockEpoch)
            }
            let stamps = await store.query(LogQueryOptions()).map(\.at)
            #expect(stamps.count == (burst ? 3 : 2))
            #expect(stamps.allSatisfy { $0 >= later }, "burst \(burst): \(stamps)")
        }
    }

    /** A burst lands in order, one timestamp for every line up to the first
        rotation, and each rotated file ends on the line that carried it past
        the cap, exactly where appending one line at a time would rotate. */
    @Test func aBurstIsWrittenInOrderAndRotatesOnTheLineThatCrossesTheCap() async throws {
        let current = try tempDir().appending(path: "current.log")
        let maxBytes = 1200
        let store = LogStore(currentURL: current, maxBytes: maxBytes)
        let at = Date(timeIntervalSince1970: 1_700_000_000.123)
        let texts = (0..<40).map { "line \($0) padding padding padding" }
        await store.append(stream: .out, texts: texts, at: at)
        let all = await store.query(LogQueryOptions())
        #expect(all.filter { $0.stream == .out }.map(\.text) == texts)
        #expect(all.filter { $0.stream == .sys }.map(\.text) == ["rotated", "rotated"])
        #expect(zip(all, all.dropFirst()).allSatisfy { $0.at <= $1.at })
        #expect(all.prefix { $0.stream == .out }.allSatisfy { $0.at == at })
        for rotation in [2, 1] {
            let bytes = try Data(contentsOf: current.appendingPathExtension("\(rotation)"))
            let lastLine = try #require(bytes.dropLast().split(separator: 0x0A).last)
            #expect(bytes.count > maxBytes, "rotation \(rotation)")
            #expect(bytes.count - (lastLine.count + 1) <= maxBytes, "rotation \(rotation)")
        }
    }

    @Test func marksCarryIDAndResolve() async throws {
        let currentURL = try tempDir().appending(path: "current.log")
        let store = LogStore(currentURL: currentURL)
        /** An explicit earlier timestamp: a ms-granular since-bound necessarily
            includes same-millisecond neighbors, so "before" must not share the
            mark's millisecond for this assertion to be deterministic. */
        await store.append(stream: .out, text: "before", at: Date().addingTimeInterval(-1))
        let mark = await store.appendMark(label: "pid-1", text: "test begins")
        await store.append(stream: .out, text: "after")
        #expect(await store.resolveMark(mark.id) == mark.at)
        let since = await store.query(LogQueryOptions(since: mark.at, streams: [.out]))
        #expect(since.map(\.text) == ["after"])
    }
}

@Suite struct TimestampClampTests {
    private let day = TimeInterval(86_400)

    @Test func aFreshClampIsNeverAhead() {
        #expect(!TimestampClamp().isAhead(of: clockEpoch))
    }

    @Test func theClampIsAheadOnlyPastTheTolerance() {
        var clamp = TimestampClamp()
        clamp.resume(at: clockEpoch.addingTimeInterval(TimestampClamp.toleranceSeconds))
        #expect(!clamp.isAhead(of: clockEpoch))

        clamp.resume(at: clockEpoch.addingTimeInterval(TimestampClamp.toleranceSeconds + 1))
        #expect(clamp.isAhead(of: clockEpoch))
    }

    @Test func resumeOnlyRaisesTheClamp() {
        var clamp = TimestampClamp()
        clamp.resume(at: clockEpoch.addingTimeInterval(10))
        clamp.resume(at: clockEpoch)
        #expect(clamp.stamp(clockEpoch) == clockEpoch.addingTimeInterval(10))
    }

    @Test func stampNeverGoesBackward() {
        var clamp = TimestampClamp()
        #expect(clamp.stamp(clockEpoch) == clockEpoch)
        #expect(clamp.stamp(clockEpoch.addingTimeInterval(-5)) == clockEpoch)
        #expect(clamp.stamp(clockEpoch.addingTimeInterval(5)) == clockEpoch.addingTimeInterval(5))
    }

    @Test func settleDoesNotRotateAClampWithinTheTolerance() {
        var clamp = TimestampClamp()
        clamp.resume(at: clockEpoch.addingTimeInterval(30))
        var rotations = 0

        let restarted = clamp.settle(now: clockEpoch) {
            rotations += 1
            return true
        }

        #expect(!restarted)
        #expect(rotations == 0)
        #expect(clamp.stamp(clockEpoch) == clockEpoch.addingTimeInterval(30))
    }

    @Test func settleRestartsAnAheadClampAtNowOnceTheRotationSucceeds() {
        var clamp = TimestampClamp()
        clamp.resume(at: clockEpoch.addingTimeInterval(day))

        let restarted = clamp.settle(now: clockEpoch) { true }

        #expect(restarted)
        #expect(!clamp.isAhead(of: clockEpoch))
        #expect(clamp.stamp(clockEpoch) == clockEpoch)
    }

    @Test func settleKeepsAnAheadClampAndRefusesEveryLaterRotationOnceOneFails() {
        var clamp = TimestampClamp()
        clamp.resume(at: clockEpoch.addingTimeInterval(day))
        var rotations = 0

        let first = clamp.settle(now: clockEpoch) {
            rotations += 1
            return false
        }
        let second = clamp.settle(now: clockEpoch) {
            rotations += 1
            return true
        }

        #expect(!first)
        #expect(!second)
        #expect(rotations == 1)
        #expect(!clamp.isAhead(of: clockEpoch))
        #expect(clamp.stamp(clockEpoch) == clockEpoch.addingTimeInterval(day))
    }
}

@Suite struct SpoolReleaseTests {
    private func range(ingested: UInt64, released: UInt64 = 0, retain: Int = 64 * 1024) -> Range<UInt64>? {
        SpoolRelease.range(
            blockBytes: 4096, ingestedThrough: ingested, releasedThrough: released, retainBytes: retain)
    }

    @Test func releasesBlockAlignedUpToTheRetainedWindow() {
        /** 1_000_000 - 65_536 = 934_464, rounded down to a block. */
        #expect(range(ingested: 1_000_000) == 0..<933_888)
        #expect(range(ingested: 1_000_000, released: 409_600) == 409_600..<933_888)
    }

    @Test func holdsBackUntilAStepIsEligible() {
        /** A quarter of the retained window is the step. */
        #expect(range(ingested: 65_536 + 12_288) == nil)
        #expect(range(ingested: 65_536 + 16_384) == 0..<16_384)
        #expect(range(ingested: 65_536 + 16_384 + 12_288, released: 16_384) == nil)
        #expect(range(ingested: 65_536) == nil)
        #expect(range(ingested: 1_000) == nil)
    }

    @Test func aZeroWindowReleasesEveryWholeBlock() {
        #expect(range(ingested: 4095, retain: 0) == nil)
        #expect(range(ingested: 8191, retain: 0) == 0..<4096)
        #expect(range(ingested: 8192, released: 8192, retain: 0) == nil)
    }
}

@Suite struct SkipReportTests {
    /** The first skip reports at once; skips inside the next second add up
        and report together once it has passed, never one line each. */
    @Test func skipsInsideAnIntervalReportAsOneTotal() {
        let start = ContinuousClock.now
        var report = SkipReport(interval: .seconds(1))
        #expect(report.add(100, now: start) == 100)
        #expect(report.add(20, now: start + .milliseconds(50)) == nil)
        #expect(report.add(30, now: start + .milliseconds(400)) == nil)
        #expect(report.due(now: start + .milliseconds(999)) == nil)
        #expect(report.due(now: start + .milliseconds(1000)) == 50)
        #expect(report.due(now: start + .milliseconds(5000)) == nil)
        #expect(report.add(7, now: start + .milliseconds(5000)) == 7)
    }

    @Test func aFlushReportsWhateverIsPendingAtOnce() {
        let start = ContinuousClock.now
        var report = SkipReport(interval: .seconds(1))
        #expect(report.flush(now: start) == nil)
        #expect(report.add(10, now: start) == 10)
        #expect(report.add(5, now: start + .milliseconds(10)) == nil)
        #expect(report.flush(now: start + .milliseconds(20)) == 5)
        #expect(report.flush(now: start + .milliseconds(30)) == nil)
        #expect(report.add(1, now: start + .milliseconds(40)) == nil)
    }
}

/** A writer on a thread of its own that appends `linesPerWrite` 1000-byte
    lines to `spool` every `pauseMicroseconds` until `writing` clears. */
private func floodWriter(
    to spool: URL, linesPerWrite: Int, pauseMicroseconds: UInt32, writing: OSAllocatedUnfairLock<Bool>
) -> Task<Void, Never> {
    Task {
        await offPool {
            let descriptor = open(spool.path, O_WRONLY | O_APPEND | O_CLOEXEC)
            guard descriptor >= 0 else { return }
            defer { close(descriptor) }
            let line = [UInt8](repeating: 0x61, count: 999) + [0x0A]
            let block = Array((0..<linesPerWrite).map { _ in line }.joined())
            while writing.withLock({ $0 }) {
                _ = write(descriptor, block, block.count)
                usleep(pauseMicroseconds)
            }
        }
    }
}

@Suite(.temporaryTree) struct SpoolTailerTests {
    @Test func tailsIncrementallyAndSanitizes() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        FileManager.default.createFile(atPath: spool.path, contents: nil)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()
        let handle = try FileHandle(forWritingTo: spool)
        try handle.write(contentsOf: Data("plain line\n10%\r99%\rdone\n\u{1B}[32mgreen\u{1B}[0m\n".utf8))
        /** Binary junk must not break the pipeline. */
        try handle.write(contentsOf: Data([0xFF, 0xFE, 0x80] + Array("tail\n".utf8)))
        try handle.close()
        /** Lines ingest in order, so the last one landing means all did. */
        let ingested = try await eventually(within: .seconds(5), every: .milliseconds(20)) {
            await store.query(LogQueryOptions(streams: [.out])).contains { $0.text.hasSuffix("tail") }
        }
        #expect(ingested, "the tailer never ingested the last line")
        await tailer.stop()
        let records = await store.query(LogQueryOptions(streams: [.out]))
        let texts = records.map(\.text)
        #expect(texts.contains("plain line"))
        #expect(texts.contains("done"))
        #expect(texts.contains("green"))
        #expect(texts.contains { $0.hasSuffix("tail") })
    }

    /** A spool nobody writes to never wakes the tailer: after the attach
        drain, no drain runs over the idle window. The write that ends the
        window then wakes the tailer however long it was quiet: the line
        lands in the store within a bound loose enough for a loaded runner. */
    @Test func aQuietSpoolCostsNoDrainsAndAWriteAfterIdleWakesIt() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        FileManager.default.createFile(atPath: spool.path, contents: nil)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let drains = OSAllocatedUnfairLock(initialState: 0)
        let tailer = SpoolTailer(onDrain: { drains.withLock { $0 += 1 } }, store: store, stream: .out, url: spool)
        await tailer.start()
        try await Task.sleep(for: .milliseconds(300))
        let settled = drains.withLock { $0 }
        let woke = try await eventually(within: .seconds(1), every: .milliseconds(50)) {
            drains.withLock { $0 } != settled
        }
        #expect(!woke, "a quiet spool drained \(drains.withLock { $0 } - settled) more times")

        let handle = try FileHandle(forWritingTo: spool)
        try handle.write(contentsOf: Data("after idle\n".utf8))
        try handle.close()
        /** A generous bound: the wake is the kernel's, but the drain and the
            store append wait for pool threads the parallel suite saturates. */
        let ingested = try await eventually(within: .seconds(10), every: .milliseconds(20)) {
            await store.query(LogQueryOptions(streams: [.out])).map(\.text) == ["after idle"]
        }
        #expect(ingested, "a line written after idle never reached the store")
        await tailer.stop()
    }

    /** A spool that appears after `start` (an adopted run whose spool vanished
        reaches this; the daemon creates both spools before any spawn) is
        found and followed. */
    @Test func aSpoolCreatedAfterStartIsFollowed() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()
        try await Task.sleep(for: .milliseconds(200))
        try Data("first\n".utf8).write(to: spool)
        let found = try await eventually(within: .seconds(3), every: .milliseconds(20)) {
            await ingested(store) == ["first"]
        }
        #expect(found, "a spool created after start was never opened")
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("second\n".utf8))
        try handle.close()
        let followed = try await eventually(within: .milliseconds(500), every: .milliseconds(5)) {
            await ingested(store) == ["first", "second"]
        }
        #expect(followed, "a late spool was opened but never watched")
        await tailer.stop()
    }

    /** `catchUp` is the ordering fence a mark relies on: a line written an
        instant earlier is in the store when it returns, with no wait for the
        tailer's own wakeup, and the tailer keeps running afterward. */
    @Test func catchUpIngestsALineWrittenJustBeforeIt() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        FileManager.default.createFile(atPath: spool.path, contents: nil)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()
        try await Task.sleep(for: .milliseconds(300))
        let handle = try FileHandle(forWritingTo: spool)
        try handle.write(contentsOf: Data("just written\n".utf8))
        await tailer.catchUp()
        #expect(await ingested(store) == ["just written"])
        try handle.write(contentsOf: Data("and then\n".utf8))
        try handle.close()
        let followed = try await eventually(within: .seconds(2), every: .milliseconds(5)) {
            await ingested(store) == ["just written", "and then"]
        }
        let texts = await ingested(store)
        #expect(followed, "the tailer stopped following after catchUp: \(texts)")
        await tailer.stop()
    }

    /** The tailer's own block release writes to the spool, which wakes it
        once; that drain finds nothing to release, so the wakeups end. */
    @Test func releasingIngestedBlocksDoesNotKeepTheTailerWaking() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let block = SpoolRelease.blockBytes(path: dir.path)
        try Data(repeating: 0x61, count: 64 * block - 1).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let drains = OSAllocatedUnfairLock(initialState: 0)
        let releases = OSAllocatedUnfairLock(initialState: 0)
        let tailer = SpoolTailer(
            onDrain: { drains.withLock { $0 += 1 } }, readChunkBytes: block,
            releaseHole: { path, range in
                releases.withLock { $0 += 1 }
                return SpoolRelease.punchHole(path: path, range: range)
            },
            retainBytes: 2 * block, store: store, stream: .out, url: spool)
        await tailer.start()
        let released = try await eventually(within: .seconds(5), every: .milliseconds(10)) {
            releases.withLock { $0 } > 0
        }
        #expect(released, "the tailer never released a block")
        try await Task.sleep(for: .milliseconds(300))
        let settled = drains.withLock { $0 }
        let looped = try await eventually(within: .seconds(1), every: .milliseconds(50)) {
            drains.withLock { $0 } != settled
        }
        #expect(!looped, "the tailer kept draining after its releases: \(drains.withLock { $0 } - settled) more")
        await tailer.stop()
    }

    @Test func assemblesALineTornAcrossReadChunks() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("hello world\nnext\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            readChunkBytes: 8, store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let texts = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        #expect(texts == ["hello world", "next"])
    }

    @Test func truncationResetsTheCursorWithoutReplaying() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("first line\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.catchUp()
        /** Shorter than the prior offset, which is the truncation signal. */
        try Data("new\n".utf8).write(to: spool)
        await tailer.catchUp()
        await tailer.stop()
        let texts = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        #expect(texts == ["first line", "new"])
    }

    /** A stop issued from a task that is already cancelled (a supervisor
        torn down mid-teardown) still drains what the child wrote on exit. */
    @Test func stopFromACancelledTaskStillDrains() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("last words\npartial".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        let stopping = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await tailer.stop()
        }
        await stopping.value
        let texts = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        #expect(texts == ["last words", "partial"])
    }

    @Test func stopFlushesAPartialLine() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("no newline".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let texts = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        #expect(texts == ["no newline"])
    }

    @Test func aBurstOfShortLinesIsIngestedInFull() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        var payload = Data()
        payload.reserveCapacity(4_000 * 12)
        for index in 0..<4_000 {
            payload.append(contentsOf: "line \(index)\n".utf8)
        }
        try payload.write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            maxCatchUpBytes: 0, readChunkBytes: 64, store: store, stream: .out,
            url: spool)
        await tailer.start()
        await tailer.stop()
        let records = await store.query(LogQueryOptions(streams: [.out]))
        #expect(records.count == 4_000)
        #expect(records.first?.text == "line 0")
        #expect(records.last?.text == "line 3999")
    }

    @Test func aNewlineLessBlobIsFlushedInSegments() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data(repeating: 0x61, count: 40 * 1024).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            maxCatchUpBytes: 0, store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let texts = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        #expect(texts.map(\.count) == [16 * 1024, 16 * 1024, 8 * 1024])
        #expect(texts.allSatisfy { $0.allSatisfy { $0 == "a" } })
    }

    @Test func catchUpSkipKeepsTheRecentTail() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        var payload = Data()
        for index in 0..<20 {
            payload.append(contentsOf: "line-\(index)\n".utf8)
        }
        try payload.write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        /** 30 bytes of tail: enough for the last few lines, not the head. */
        let tailer = SpoolTailer(
            maxCatchUpBytes: 30, store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let out = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        let sys = await store.query(LogQueryOptions(streams: [.sys])).map(\.text)
        #expect(out.contains("line-19"))
        #expect(!out.contains("line-0"))
        #expect(sys.contains { $0.hasPrefix("spool catch-up skipped ") })
    }

    /** A catch-up skip releases the skipped backlog before the tailer reads
        the chunk after it, so no await (the skip report, the chunk's emit)
        leaves skipped bytes holding data behind the read point. Every size
        is a whole number of the volume's blocks, so each release lands
        exactly: the skipped span less the window first, then one block per
        chunk read. */
    @Test func aCatchUpSkipReleasesTheSkippedBacklogBeforeReadingOn() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let block = SpoolRelease.blockBytes(path: dir.path)
        let line = Data(repeating: 0x61, count: block - 1) + Data("\n".utf8)
        let backlog = 64 * block
        try Data((0..<64).flatMap { _ in line }).write(to: spool)
        let cap = 8 * block
        let retain = 2 * block
        let releases = OSAllocatedUnfairLock<[Range<UInt64>]>(initialState: [])
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            maxCatchUpBytes: cap, readChunkBytes: block,
            releaseHole: { _, range in
                releases.withLock { $0.append(range) }
                return 0
            },
            retainBytes: retain, store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let skippedEnd = UInt64(backlog - cap - retain)
        let perChunk = (1...(cap / block)).map { index in
            (skippedEnd + UInt64((index - 1) * block))..<(skippedEnd + UInt64(index * block))
        }
        #expect(releases.withLock { $0 } == [0..<skippedEnd] + perChunk)
    }

    /** Re-attach to a spool a prior run already wrote into (adoption's use
        case): the seed-to-end drain must ingest nothing that predates it, and
        only bytes appended after that point. */
    @Test func startAtEndIngestsOnlyBytesAppendedAfterAttach() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("preexisting line\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            startAtEnd: true, store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.catchUp()
        var texts = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        #expect(texts.isEmpty)
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("appended after attach\n".utf8))
        try handle.close()
        await tailer.catchUp()
        await tailer.stop()
        texts = await store.query(LogQueryOptions(streams: [.out])).map(\.text)
        #expect(texts == ["appended after attach"])
    }

    /** The identity a handoff records for `url`, with `bytesRead` as its offset. */
    private func position(
        of url: URL, bytesRead: UInt64, discarding: Bool? = false, inodeShift: UInt64 = 0
    ) throws -> SpoolPosition {
        var info = stat()
        try #require(stat(url.path, &info) == 0)
        return SpoolPosition(
            bytesRead: bytesRead, device: Int(info.st_dev), discarding: discarding,
            inode: UInt64(info.st_ino) + inodeShift)
    }

    private func ingested(_ store: LogStore) async -> [String] {
        await store.query(LogQueryOptions(streams: [.out])).map(\.text)
    }

    /** A handoff pause logs the complete lines the spool holds and answers
        the start of the line still in progress, so the next daemon logs that
        line whole rather than from its middle. */
    @Test func pauseAnswersWhereTheNextDaemonResumes() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("one\ntwo\nthr".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()

        let paused = await tailer.pause()

        #expect(paused == (try position(of: spool, bytesRead: 8)))
        #expect(await ingested(store) == ["one", "two"])
    }

    /** When a catch-up skip lands in the middle of a line and `pause()` runs
        before that line's newline arrives, resuming from the recorded position
        must drop the remainder of that cut line instead of logging a fragment
        as a whole line, while still ingesting complete lines written after it. */
    @Test func pauseDuringAMidLineCatchUpSkipDoesNotLogTheDroppedFragmentOnResume() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let skippedLineStart = "old\n" + String(repeating: "x", count: 200)
        try Data(skippedLineStart.utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let first = SpoolTailer(maxCatchUpBytes: 50, store: store, stream: .out, url: spool)
        await first.start()
        let paused = try #require(await first.pause())
        #expect(paused.bytesRead == UInt64(skippedLineStart.utf8.count))
        #expect(await ingested(store).isEmpty)

        /** Child finishes the skipped line during the bounce and writes a fresh
            complete line after it. */
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("tail-of-skipped-line\ncomplete-after-skip\n".utf8))
        try handle.close()

        let resumed = SpoolTailer(
            resumeFrom: paused, startAtEnd: true, store: store, stream: .out, url: spool)
        await resumed.start()
        await resumed.stop()
        #expect(await ingested(store) == ["complete-after-skip"])
    }

    /** When the dropped line's newline is already on disk after a catch-up
        skip (past a chunk/limit boundary), `pause()` advances its recorded
        resume offset past that newline so the adopting daemon starts cleanly
        on the next line. */
    @Test func pauseAdvancesOffsetPastADiscardedLineWhoseNewlineHasArrived() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let prefix = "old\n" + String(repeating: "a", count: 200)
        try Data(prefix.utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let first = SpoolTailer(maxCatchUpBytes: 50, store: store, stream: .out, url: spool)
        await first.start()
        await first.catchUp()

        /** Append the rest of the skipped line plus a new line before pause. */
        let tailOfCut = "rest-of-cut\n"
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((tailOfCut + "fresh-line\n").utf8))
        try handle.close()

        let paused = try #require(await first.pause())
        #expect(paused.bytesRead == UInt64(prefix.utf8.count + tailOfCut.utf8.count + "fresh-line\n".utf8.count))
        #expect(await ingested(store) == ["fresh-line"])
    }

    /** Pausing after a line longer than 16 KiB already flushed its first
        segment leaves `bytesRead` mid-line (not preceded by `0x0A`) while
        `discarding` is false. Resuming must keep ingesting the rest of that
        line instead of discarding it. */
    @Test func pauseAfterA16KiBSegmentKeepsTheRemainderOnResume() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let firstSegment = String(repeating: "a", count: 16 * 1024)
        let partialTail = "continued-after-16k"
        try Data((firstSegment + partialTail).utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let first = SpoolTailer(maxCatchUpBytes: 0, store: store, stream: .out, url: spool)
        await first.start()
        let paused = try #require(await first.pause())
        #expect(paused.bytesRead == UInt64(16 * 1024))
        #expect(await ingested(store) == [firstSegment])

        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("-finished\nnext-line\n".utf8))
        try handle.close()

        let resumed = SpoolTailer(
            resumeFrom: paused, startAtEnd: true, store: store, stream: .out, url: spool)
        await resumed.start()
        await resumed.stop()
        #expect(await ingested(store) == [firstSegment, "continued-after-16k-finished", "next-line"])
    }

    /** A mid-line catch-up skip whose last byte before `pause()` is a literal
        `0x00` must still discard the remainder of that cut line on resume, not
        mistake the NUL byte for a hole-punched line boundary. */
    @Test func pauseDuringMidLineCatchUpSkipEndingWithNULStillDiscardsOnResume() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        var payload = Data("old\n".utf8)
        payload.append(Data(repeating: 0x78, count: 199))
        payload.append(0x00)
        try payload.write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let first = SpoolTailer(maxCatchUpBytes: 50, store: store, stream: .out, url: spool)
        await first.start()
        let paused = try #require(await first.pause())
        #expect(paused.bytesRead == UInt64(payload.count))

        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("dropped-after-nul\nkept-line\n".utf8))
        try handle.close()

        let resumed = SpoolTailer(
            resumeFrom: paused, startAtEnd: true, store: store, stream: .out, url: spool)
        await resumed.start()
        await resumed.stop()
        #expect(await ingested(store) == ["kept-line"])
    }

    /** A legacy `state.json` entry without `discarding` decodes with
        `discarding == nil` and falls back to the byte-before check (`0x0A`),
        discarding mid-line even when preceded by `0x00`. */
    @Test func legacySpoolPositionWithoutDiscardingFallsBackToByteBeforeCheck() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        var payload = Data("old\n".utf8)
        payload.append(0x00)
        try payload.write(to: spool)
        var info = stat()
        try #require(stat(spool.path, &info) == 0)
        let legacyJSON = #"{"bytesRead":\#(payload.count),"device":\#(info.st_dev),"inode":\#(info.st_ino)}"#
        let decoded = try JSONCoding.decoder().decode(SpoolPosition.self, from: Data(legacyJSON.utf8))
        #expect(decoded.discarding == nil)

        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("fragment-after-nul\nnext-clean\n".utf8))
        try handle.close()

        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let resumed = SpoolTailer(
            resumeFrom: decoded, startAtEnd: true, store: store, stream: .out, url: spool)
        await resumed.start()
        await resumed.stop()
        #expect(await ingested(store) == ["next-clean"])
    }

    @Test func pauseOfAMissingSpoolAnswersNothing() async throws {
        let dir = try tempDir()
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: dir.appending(path: "out.spool"))
        #expect(await tailer.pause() == nil)
    }

    /** The adopting daemon reads from the recorded byte: the lines written
        during the bounce arrive once, and the torn line arrives whole. */
    @Test func resumingFromARecordedPositionIngestsWhatFollowsIt() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("old\nnew 1\nnew 2\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            resumeFrom: try position(of: spool, bytesRead: 4), startAtEnd: true, store: store,
            stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        #expect(await ingested(store) == ["new 1", "new 2"])
    }

    /** A recorded position that does not describe this file seeds at the end,
        as an adoption after a crash does: a different inode (the spool was
        replaced) or a file shorter than the offset. */
    @Test(arguments: [
        (inodeShift: UInt64(1), bytesRead: UInt64(4)),
        (inodeShift: UInt64(0), bytesRead: UInt64(1_000)),
    ])
    func aPositionThatDoesNotMatchTheSpoolSeedsAtTheEnd(inodeShift: UInt64, bytesRead: UInt64) async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("old\nnew 1\nnew 2\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            resumeFrom: try position(of: spool, bytesRead: bytesRead, inodeShift: inodeShift),
            startAtEnd: true, store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.catchUp()
        #expect(await ingested(store).isEmpty)
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("after\n".utf8))
        try handle.close()
        await tailer.catchUp()
        await tailer.stop()
        #expect(await ingested(store) == ["after"])
    }

    /** A resumed backlog is held to the catch-up cap like any other, and the
        skip is named. */
    @Test func aResumedBacklogPastTheCatchUpCapIsSkippedAndNamed() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        var payload = Data()
        for index in 0..<20 {
            payload.append(contentsOf: "line-\(index)\n".utf8)
        }
        try payload.write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            maxCatchUpBytes: 30, resumeFrom: try position(of: spool, bytesRead: 0), startAtEnd: true,
            store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let out = await ingested(store)
        let sys = await store.query(LogQueryOptions(streams: [.sys])).map(\.text)
        #expect(out.contains("line-19"))
        #expect(!out.contains("line-0"))
        #expect(sys.contains { $0.hasPrefix("spool catch-up skipped ") })
    }

    /** A pause ingests what the spool holds when it begins and returns, even
        though the child keeps writing faster than the tailer reads. */
    @Test func pauseDoesNotChaseAFloodingChild() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data().write(to: spool)
        /** Appends faster than one-byte reads can follow, so a drain that
            chases end of file never reaches it. The tailer releases what it
            ingests, which keeps the disk use small however large the file
            grows. */
        let writing = OSAllocatedUnfairLock(initialState: true)
        let flood = floodWriter(to: spool, linesPerWrite: 64, pauseMicroseconds: 200, writing: writing)
        defer { writing.withLock { $0 = false } }
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            maxCatchUpBytes: 2048, readChunkBytes: 1, retainBytes: 16 * 1024, store: store,
            stream: .out, url: spool)
        await tailer.start()
        _ = try await eventually(within: .seconds(20), every: .milliseconds(20)) {
            try spoolSizes(spool).apparent >= 1_048_576
        }
        let finished = OSAllocatedUnfairLock(initialState: false)
        let paused = Task {
            let answer = await tailer.pause()
            finished.withLock { $0 = true }
            return answer
        }
        let returned = try await eventually(within: .seconds(20), every: .milliseconds(20)) {
            finished.withLock { $0 }
        }
        #expect(returned, "pause was still chasing the flood after 20 seconds")
        writing.withLock { $0 = false }
        await flood.value
        let answer = await paused.value
        #expect((answer?.bytesRead ?? 0) > 0)
        #expect((answer?.bytesRead ?? .max) <= UInt64(try spoolSizes(spool).apparent))
    }

    /** The final drain reads to the size the spool has when it begins, so an
        orphan still writing to an exited root's spool cannot hold `stop`. */
    @Test func stopDoesNotChaseAFloodingOrphan() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data().write(to: spool)
        /** Far more than one-byte reads cover between writes, so a drain that
            chases end of file never reaches it. */
        let writing = OSAllocatedUnfairLock(initialState: true)
        let flood = floodWriter(to: spool, linesPerWrite: 256, pauseMicroseconds: 100, writing: writing)
        defer { writing.withLock { $0 = false } }
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            maxCatchUpBytes: 2048, readChunkBytes: 1, retainBytes: 16 * 1024, store: store,
            stream: .out, url: spool)
        await tailer.start()
        _ = try await eventually(within: .seconds(20), every: .milliseconds(20)) {
            try spoolSizes(spool).apparent >= 1_048_576
        }
        let finished = OSAllocatedUnfairLock(initialState: false)
        let stopping = Task {
            await tailer.stop()
            finished.withLock { $0 = true }
        }
        let returned = try await eventually(within: .seconds(5), every: .milliseconds(20)) {
            finished.withLock { $0 }
        }
        writing.withLock { $0 = false }
        await flood.value
        await stopping.value
        #expect(returned, "stop was still chasing the orphan's writes after 5 seconds")
    }

    /** A catch-up that reaches a tailer through actor reentrancy after a
        pause must not ingest past the position the pause recorded, or the
        adopting daemon logs those lines twice. */
    @Test func aPausedTailerNeverReadsAgain() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("one\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()
        let paused = await tailer.pause()
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("two\n".utf8))
        try handle.close()
        await tailer.catchUp()
        #expect(paused == (try position(of: spool, bytesRead: 4)))
        #expect(await ingested(store) == ["one"])
    }

    /** A catch-up after `stop` must not reopen the spool `stop` closed. */
    @Test func aStoppedTailerNeverReadsAgain() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("one\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("two\n".utf8))
        try handle.close()
        await tailer.catchUp()
        #expect(await ingested(store) == ["one"])
    }

    /** A skip notice held inside its one-second window is released by a timed
        drain, so the last skip of a flood is named though the server goes
        quiet and no write drives another drain. */
    @Test func aHeldSkipNoticeIsReportedWithoutAnotherWrite() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let payload = Data((0..<1_000).flatMap { Array("line-\($0)\n".utf8) }.prefix(10 * 1024))
        try payload.write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(maxCatchUpBytes: 1024, store: store, stream: .out, url: spool)
        await tailer.start()
        try await Task.sleep(for: .milliseconds(150))
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: payload)
        try handle.close()
        let named = try await eventually(within: .seconds(3), every: .milliseconds(50)) {
            await store.query(LogQueryOptions(streams: [.sys])).count == 2
        }
        let sys = await store.query(LogQueryOptions(streams: [.sys])).map(\.text)
        #expect(named, "the held skip notice never reached the store: \(sys)")
        await tailer.stop()
    }

    /** A spool whose write watch cannot be armed (descriptor exhaustion) is
        still tailed, by a timed drain. */
    @Test func aSpoolWhoseWatchCannotBeArmedIsStillTailed() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data("first\n".utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            armWatch: { _ in
                errno = EMFILE
                return -1
            }, store: store, stream: .out, url: spool)
        await tailer.start()
        let attached = try await eventually(within: .seconds(2), every: .milliseconds(10)) {
            await ingested(store) == ["first"]
        }
        try #require(attached, "the attach drain never ran")
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("second\n".utf8))
        try handle.close()
        let followed = try await eventually(within: .seconds(2), every: .milliseconds(20)) {
            await ingested(store) == ["first", "second"]
        }
        let texts = await ingested(store)
        #expect(followed, "an unwatched spool was never tailed: \(texts)")
        await tailer.stop()
    }

    /** The two ways a child's spool descriptor is opened: the daemon's own
        open for a direct spawn, and launchd's for an agent-mode job (read
        and write, appending, never truncating; observed on a real job). */
    static let spoolOpenFlags: [Int32] = [O_WRONLY | O_CREAT | O_TRUNC, O_RDWR | O_CREAT | O_APPEND]

    /** A flooding child writes through a descriptor the tailer can neither
        reopen nor reposition. Released blocks keep the spool's data near the
        retained window while its apparent size grows many times past it,
        every line still reaches the structured log, and the child's writes
        keep landing at the end of the file. The bound is on the bytes that
        still hold data (the SEEK_DATA walk), which is what the tailer
        controls: `st_blocks` also counts the preallocation APFS reserves
        ahead of a fast sequential writer, which no hole punch reaches and
        which the file grows into, so it swings with the volume's own
        policy rather than with anything the tailer did. Mid-flood, the data
        is the retained window plus what the tailer has not read yet, and the
        unread part is whatever the child wrote since the tailer last ran,
        which a starved cooperative pool stretches without limit, so that
        bound is measured against the tailer's own read point. */
    @Test(arguments: spoolOpenFlags)
    func aFloodingChildsSpoolStaysBoundedOnDisk(openFlags: Int32) async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let child = try spawnFloodingFixture(into: spool, openFlags: openFlags)
        defer { killAndReap(child) }
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let retain = 16 * 1024
        let chunk = 64 * 1024
        let tailer = SpoolTailer(
            maxCatchUpBytes: 256 * 1024, readChunkBytes: chunk, retainBytes: retain, store: store,
            stream: .out, url: spool)
        await tailer.start()
        let floodBytes: Int64 = 2 * 1024 * 1024
        _ = try await eventually(within: .seconds(20), every: .milliseconds(20)) {
            try spoolSizes(spool).apparent >= floodBytes
        }
        /** Measured mid-flood, while a drain never reaches end of file. The
            tailer answers between chunks, so its read point can lead its last
            release by a chunk read but not yet released, on top of the window,
            one release step, and a block of rounding; everything past the
            read point is unread, counted up to the file's size after the
            walk, since the walk sees whatever the child appends during it. */
        let ingested = await tailer.ingestedThrough
        let floodingData = try spoolDataBytes(spool)
        let flooding = try spoolSizes(spool)
        #expect(flooding.apparent >= floodBytes)
        let unread = flooding.apparent - Int64(ingested)
        let block = SpoolRelease.blockBytes(path: spool.path)
        #expect(
            floodingData <= unread + Int64(retain + retain / 4 + block + chunk),
            "data mid-flood \(floodingData) with \(unread) unread")
        kill(child, SIGSTOP)
        await tailer.stop()
        let stopped = try spoolSizes(spool)
        #expect(stopped.apparent >= floodBytes)
        /** The retained window, one release step, and a block of rounding at
            each end. */
        let stoppedData = try spoolDataBytes(spool)
        #expect(stoppedData <= Int64(retain + retain / 4 + 2 * 4096), "data after stop \(stoppedData)")

        let rawTail = try spoolTailText(spool)
        let newest = await store.query(LogQueryOptions(streams: [.out], tail: 1)).map(\.text)
        #expect(newest == [rawTail])

        kill(child, SIGCONT)
        _ = try await eventually(within: .seconds(20), every: .milliseconds(20)) {
            try spoolSizes(spool).apparent > stopped.apparent
        }
        #expect(kill(child, 0) == 0)
        #expect(try spoolSizes(spool).apparent > stopped.apparent)
        #expect(try spoolTailText(spool).hasPrefix("heartbeat"))
    }

    /** A flood that outruns the tailer is skipped chunk by chunk, but named
        in at most one sys line a second, never one per skip. */
    @Test func aFloodThatOutrunsTheTailerIsNamedAboutOnceASecond() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        let child = try spawnFloodingFixture(into: spool, openFlags: Self.spoolOpenFlags[0])
        defer { killAndReap(child) }
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        /** Sixteen-byte reads cannot keep up with the fixture's flood. */
        let tailer = SpoolTailer(
            maxCatchUpBytes: 2048, readChunkBytes: 16, retainBytes: 16 * 1024, store: store,
            stream: .out, url: spool)
        let started = ContinuousClock.now
        await tailer.start()
        try await Task.sleep(for: .milliseconds(1500))
        kill(child, SIGSTOP)
        await tailer.stop()
        let elapsed = ContinuousClock.now - started
        let skips = await store.query(LogQueryOptions(streams: [.sys])).map(\.text)
            .filter { $0.hasPrefix("spool catch-up skipped ") }
        let skipped = skips.compactMap { UInt64($0.split(separator: " ")[3]) }
        #expect(skipped.count == skips.count)
        #expect(!skips.isEmpty)
        #expect(skipped.reduce(0, +) > 0)
        /** One per elapsed second, plus the first (reported at once) and the
            final flush. */
        #expect(skips.count <= Int(elapsed.components.seconds) + 2, "\(skips.count) lines in \(elapsed)")
    }

    /** Attaching to a spool a prior run filled (adoption) releases that
        backlog too, without ingesting any of it. */
    @Test func startAtEndReleasesAPriorRunsBacklog() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data(String(repeating: "earlier run line\n", count: 64 * 1024).utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let tailer = SpoolTailer(
            retainBytes: 32 * 1024, startAtEnd: true, store: store, stream: .out, url: spool)
        await tailer.start()
        await tailer.stop()
        let sizes = try spoolSizes(spool)
        #expect(sizes.apparent == 64 * 1024 * 17)
        #expect(sizes.allocated <= 32 * 1024 + 8 * 1024 + 2 * 4096, "allocated \(sizes.allocated)")
        #expect(await store.query(LogQueryOptions()).isEmpty)
    }

    /** A volume that cannot release blocks is named once in the sys stream,
        not retried every tick, and ingestion carries on. */
    @Test func aVolumeThatRefusesToReleaseIsReportedOnce() async throws {
        let dir = try tempDir()
        let spool = dir.appending(path: "out.spool")
        try Data(String(repeating: "line\n", count: 8 * 1024).utf8).write(to: spool)
        let store = LogStore(currentURL: dir.appending(path: "current.log"))
        let attempts = OSAllocatedUnfairLock<Int>(initialState: 0)
        let tailer = SpoolTailer(
            maxCatchUpBytes: 0,
            releaseHole: { _, _ in
                attempts.withLock { $0 += 1 }
                return ENOTSUP
            },
            retainBytes: 4096, store: store, stream: .out, url: spool)
        await tailer.start()
        let handle = try FileHandle(forWritingTo: spool)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(String(repeating: "more\n", count: 8 * 1024).utf8))
        try handle.close()
        await tailer.stop()
        #expect(attempts.withLock { $0 } == 1)
        let sys = await store.query(LogQueryOptions(streams: [.sys])).map(\.text)
        #expect(sys == ["out.spool cannot shrink on this volume (Operation not supported), so it grows until the server restarts"])
        #expect(await store.query(LogQueryOptions(streams: [.out])).count == 16 * 1024)
    }

    private func spoolSizes(_ url: URL) throws -> (allocated: Int64, apparent: Int64) {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(.ENOENT) }
        return (Int64(info.st_blocks) * 512, Int64(info.st_size))
    }

    /** The bytes of `url` that still hold data: the sum of the extents a
        SEEK_DATA / SEEK_HOLE walk reports, so a punched range counts as
        zero whatever the volume still has allocated around it. */
    private func spoolDataBytes(_ url: URL) throws -> Int64 {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.ENOENT) }
        defer { close(descriptor) }
        var total: Int64 = 0
        var cursor: off_t = 0
        while true {
            let data = lseek(descriptor, cursor, SEEK_DATA)
            /** ENXIO: no data at or past `cursor`, the walk's normal end. */
            guard data >= 0 else {
                guard errno == ENXIO else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                return total
            }
            let hole = lseek(descriptor, data, SEEK_HOLE)
            guard hole > data else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            total += Int64(hole - data)
            cursor = hole
        }
    }

    /** The newest line in the raw spool (a trailing unterminated one
        included), read from its last bytes only. */
    private func spoolTailText(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        try handle.seek(toOffset: size > 4096 ? size - 4096 : 0)
        let bytes = try handle.readToEnd() ?? Data()
        return String(decoding: bytes, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true).last.map(String.init) ?? ""
    }

    /** The fixture server flooding stdout into a fresh `spool` opened with `openFlags`. */
    private func spawnFloodingFixture(into spool: URL, openFlags: Int32) throws -> pid_t {
        let fixture = try #require(fixtureServerExecutable(), "fixture-server is not built; run swift build")
        let descriptor = open(spool.path, openFlags | O_CLOEXEC, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        return try spawnBare([fixture, "--flood"], stdoutFD: descriptor)
    }

    private func killAndReap(_ child: pid_t) {
        kill(child, SIGKILL)
        var status: Int32 = 0
        waitpid(child, &status, 0)
    }
}

@Suite(.temporaryTree) struct EventStoreTests {
    @Test func postAndQueryWithFilters() async throws {
        let store = EventStore(url: try tempDir().appending(path: "events.log"))
        await store.post(kind: .started, project: "/a", server: "web", detail: "pid 1")
        await store.post(kind: .crashed, project: "/a", server: "web", detail: "code=1")
        await store.post(kind: .started, project: "/b", server: "api")
        let all = await store.query()
        #expect(all.count == 3)
        let projectA = await store.query(project: "/a")
        #expect(projectA.map(\.kind) == [.started, .crashed])
        let tail = await store.query(tail: 1)
        #expect(tail.first?.server == "api")
    }

    @Test func aForcedRotateKeepsTheNewestAndTheRotatedFile() async throws {
        let url = try tempDir().appending(path: "events.log")
        let store = EventStore(url: url, maxBytes: 4_096)
        for index in 0..<80 {
            await store.post(
                kind: .started, project: "/p", server: "web-\(index)",
                detail: String(repeating: "x", count: 80))
        }
        #expect(FileManager.default.fileExists(atPath: url.appendingPathExtension("1").path))
        let all = await store.query()
        #expect(!all.isEmpty)
        #expect(all.last?.server == "web-79")
    }

    private func record(_ offset: Int, project: String = "/p", detail: String? = nil) -> EventRecord {
        EventRecord(
            at: Date(timeIntervalSince1970: 1_700_000_000 + Double(offset)), detail: detail,
            kind: .started, project: project, server: "web-\(offset)")
    }

    private func writeLines(_ records: [EventRecord], to url: URL) throws {
        var data = Data()
        for record in records { data.append(try NDJSON.encodeLine(record)) }
        try data.write(to: url)
    }

    @Test func sinceReadsBackwardAcrossBlockBoundariesAndKeepsTheBoundaryRecords() async throws {
        let url = try tempDir().appending(path: "events.log")
        /** Long details put each line near 200 bytes, so 1,200 lines span
            several 64 KiB blocks and a line straddles each boundary. */
        let detail = String(repeating: "d", count: 100)
        let all = (0..<1_200).map { record($0, project: $0 % 2 == 0 ? "/p" : "/q", detail: detail) }
        try writeLines(all, to: url)
        let store = EventStore(url: url)

        let from = Date(timeIntervalSince1970: 1_700_000_000 + 300)
        #expect(await store.query(since: from) == Array(all[300...]))
        #expect(await store.query(project: "/q", since: from) == all[300...].filter { $0.project == "/q" })
        #expect(await store.query(since: from, tail: 2) == Array(all.suffix(2)))
        #expect(await store.query(since: Date(timeIntervalSince1970: 1_700_000_000 + 5_000)) == [])
        #expect(await store.query(since: Date(timeIntervalSince1970: 0)) == all)
    }

    @Test func recordsSharingTheBoundaryMillisecondAreAllKept() async throws {
        let url = try tempDir().appending(path: "events.log")
        let tie = Date(timeIntervalSince1970: 1_700_000_100)
        let all = [
            EventRecord(at: tie.addingTimeInterval(-1), kind: .started, project: "/p", server: "before"),
            EventRecord(at: tie, kind: .started, project: "/p", server: "first"),
            EventRecord(at: tie, kind: .crashed, project: "/p", server: "second"),
            EventRecord(at: tie.addingTimeInterval(1), kind: .started, project: "/p", server: "after"),
        ]
        try writeLines(all, to: url)
        let events = await EventStore(url: url).query(since: tie)
        #expect(events.map(\.server) == ["first", "second", "after"])
    }

    @Test func aSinceInsideTheLiveFileNeverReadsTheRotatedOne() async throws {
        let url = try tempDir().appending(path: "events.log")
        try Data("not json at all\n".utf8).write(to: url.appendingPathExtension("1"))
        try writeLines((10..<20).map { record($0) }, to: url)
        let events = await EventStore(url: url).query(since: Date(timeIntervalSince1970: 1_700_000_015))
        #expect(events.map(\.server) == (15..<20).map { "web-\($0)" })
    }

    @Test func aSinceBeforeTheLiveFileContinuesIntoTheRotatedOneInOrder() async throws {
        let url = try tempDir().appending(path: "events.log")
        try writeLines((0..<10).map { record($0) }, to: url.appendingPathExtension("1"))
        try writeLines((10..<20).map { record($0) }, to: url)
        let store = EventStore(url: url)

        let events = await store.query(since: Date(timeIntervalSince1970: 1_700_000_007))
        #expect(events.map(\.server) == (7..<20).map { "web-\($0)" })
        #expect(await store.query().map(\.server) == (0..<20).map { "web-\($0)" })
        #expect(await store.query(tail: 3).map(\.server) == ["web-17", "web-18", "web-19"])
    }

    /** A clock that stepped back across a restart must not write a record
        older than the file's last one, or a backward `since` read would stop
        before it. */
    @Test func aReopenedStoreNeverWritesBehindTheFilesLastRecord() async throws {
        let url = try tempDir().appending(path: "events.log")
        let future = Date().addingTimeInterval(30)
        try writeLines(
            [EventRecord(at: JSONCoding.canonicalMs(future), kind: .started, project: "/p", server: "old")],
            to: url)
        let store = EventStore(url: url)

        await store.post(kind: .stopped, project: "/p", server: "new")
        let events = await store.query(since: JSONCoding.canonicalMs(future))
        #expect(events.map(\.server) == ["old", "new"])
        #expect(try #require(events.last).at >= JSONCoding.canonicalMs(future))
    }

    @Test func aReopenedStoreSeedsFromTheRotatedFileWhenTheLiveOneIsEmpty() async throws {
        let url = try tempDir().appending(path: "events.log")
        let future = JSONCoding.canonicalMs(Date().addingTimeInterval(30))
        try writeLines(
            [EventRecord(at: future, kind: .started, project: "/p", server: "old")],
            to: url.appendingPathExtension("1"))
        try Data().write(to: url)
        let store = EventStore(url: url)

        await store.post(kind: .stopped, project: "/p", server: "new")
        #expect(await store.query(since: future).map(\.server) == ["old", "new"])
    }

    /** One record stamped a day ahead (the clock was briefly wrong) must not
        pin every later event's time to it, or the app's `at > lastEventCheck`
        crash filter drops them. */
    @Test func aFarFutureLastRecordRotatesAndTheNewPostIsStampedNow() async throws {
        let url = try tempDir().appending(path: "events.log")
        let dayAhead = JSONCoding.canonicalMs(Date().addingTimeInterval(86_400))
        let past = JSONCoding.canonicalMs(Date().addingTimeInterval(-600))
        try writeLines(
            [
                EventRecord(at: past, kind: .started, project: "/p", server: "old"),
                EventRecord(at: dayAhead, kind: .started, project: "/p", server: "skewed"),
            ], to: url)
        let store = EventStore(url: url)

        let before = Date()
        await store.post(kind: .stopped, project: "/p", server: "new")
        let posted = try #require(await store.query(since: before.addingTimeInterval(-1)).last)
        #expect(posted.server == "new")
        #expect(posted.at < before.addingTimeInterval(60))
        #expect(FileManager.default.fileExists(atPath: url.appendingPathExtension("1").path))

        #expect(await store.query(since: past).map(\.server) == ["old", "skewed", "new"])
        /** The skewed record keeps its stamp in the rotated file until that file rotates away. */
        #expect(await store.query(since: before.addingTimeInterval(-1)).map(\.server) == ["skewed", "new"])
        #expect(await store.query(tail: 1).map(\.server) == ["new"])
    }

    /** The clock was ahead and is corrected back mid-run: later posts are
        stamped at the corrected time, not the old future. */
    @Test func aClockStepBackPastToleranceMidRunRotatesAndRestartsTheClamp() async throws {
        let url = try tempDir().appending(path: "events.log")
        let ahead = clockEpoch.addingTimeInterval(3_600)
        let clock = TestClock(ahead)
        let store = EventStore(url: url, now: { clock.now })
        await store.post(kind: .started, project: "/p", server: "ahead")

        clock.set(clockEpoch)
        await store.post(kind: .stopped, project: "/p", server: "corrected")

        #expect(await store.query(tail: 1).map(\.at) == [clockEpoch])
        #expect(FileManager.default.fileExists(atPath: url.appendingPathExtension("1").path))
        /** The ahead record keeps its stamp in the rotated file until that file rotates away. */
        #expect(await store.query().map(\.at) == [ahead, clockEpoch])
    }

    /** A rotation that cannot move the file leaves the future records in the
        live file, so the clamp stays at them and the file stays sorted. */
    @Test func aFailedSkewRotationKeepsTheClampAtTheNewestRecord() async throws {
        let dir = try tempDir()
        let url = dir.appending(path: "events.log")
        let skewed = clockEpoch.addingTimeInterval(86_400)
        try writeLines([EventRecord(at: skewed, kind: .started, project: "/p", server: "skewed")], to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
        let store = EventStore(url: url, now: { clockEpoch })

        await store.post(kind: .stopped, project: "/p", server: "new")

        #expect(await store.query().map(\.at) == [skewed, skewed])
    }

    @Test func aPostThatCannotWriteStillWakesParkedClients() async throws {
        let dir = try tempDir()
        let blocker = dir.appending(path: "not-a-directory")
        try Data().write(to: blocker)
        let store = EventStore(url: blocker.appending(path: "events.log"))
        let before = store.changes.token

        await store.post(kind: .started, project: "/p", server: "web")
        #expect(store.changes.token != before)
    }

    @Test func tailKeepsTheNewestMatchingRecordsWhenTheProjectFilterSkipsSome() async throws {
        let url = try tempDir().appending(path: "events.log")
        let all = (0..<400).map { record($0, project: $0 % 3 == 0 ? "/p" : "/q", detail: String(repeating: "d", count: 100)) }
        try writeLines(all, to: url)
        let store = EventStore(url: url)

        #expect(await store.query(project: "/p", tail: 2) == all.filter { $0.project == "/p" }.suffix(2))
        #expect(await store.query(tail: 0) == [])
        #expect(await store.query(tail: -3) == [])
        #expect(await store.query(tail: 1_000) == all)
    }

    @Test func missingEmptyAndUnterminatedFilesAnswerWhatTheyHold() async throws {
        let dir = try tempDir()
        let url = dir.appending(path: "events.log")
        #expect(await EventStore(url: url).query(since: .distantPast) == [])

        try Data().write(to: url)
        #expect(await EventStore(url: url).query(since: .distantPast) == [])

        var data = try NDJSON.encodeLine(record(1))
        data.append(try NDJSON.encodeLine(record(2)).dropLast())
        try data.write(to: url)
        #expect(await EventStore(url: url).query(since: .distantPast).map(\.server) == ["web-1", "web-2"])
    }

    @Test func aCapSizedFamilyStillAnswersSinceAndTail() async throws {
        /** Pre-written NDJSON, not 5 MB of actor posts: the same shape as a
            days-old events.log at the 5 MB rotate cap. */
        let dir = try tempDir()
        let current = dir.appending(path: "events.log")
        func event(_ offset: Int, project: String) throws -> Data {
            try NDJSON.encodeLine(
                EventRecord(
                    at: Date(timeIntervalSince1970: 1_700_000_000 + Double(offset)),
                    kind: offset % 3 == 0 ? .crashed : .started,
                    project: project, server: "web"))
        }
        var rotated = Data()
        rotated.reserveCapacity(8_000 * 120)
        for index in 0..<8_000 {
            rotated.append(try event(index, project: index < 100 ? "/other" : "/p"))
        }
        var live = Data()
        live.reserveCapacity(500 * 120)
        for index in 8_000..<8_500 {
            live.append(try event(index, project: "/p"))
        }
        try rotated.write(to: current.appendingPathExtension("1"))
        try live.write(to: current)
        let store = EventStore(url: current)
        let started = ContinuousClock.now
        let tail = await store.query(tail: 3)
        #expect(tail.map(\.at) == [
            Date(timeIntervalSince1970: 1_700_000_000 + 8_497),
            Date(timeIntervalSince1970: 1_700_000_000 + 8_498),
            Date(timeIntervalSince1970: 1_700_000_000 + 8_499),
        ])
        let window = await store.query(since: Date(timeIntervalSince1970: 1_700_000_000 + 8_400))
        #expect(window.count == 100)
        let other = await store.query(project: "/other")
        #expect(other.count == 100)
        #expect(ContinuousClock.now - started < Duration.seconds(2))
    }
}

@Suite(.temporaryTree) struct WhyEngineTests {
    private func status(_ name: String, _ phase: ServerPhase, exit: Int? = nil) -> ServerStatus {
        ServerStatus(
            lastExit: exit.map { LastExit(at: Date(timeIntervalSince1970: 1_700_000_000), code: $0) },
            logPath: "/logs/\(name)/current.log",
            phase: phase,
            project: "/p",
            server: name
        )
    }

    @Test func dependencyWalkFindsDeepRootCause() {
        let statuses = [
            "web": status("web", .unhealthy),
            "api": status("api", .crashed, exit: 1),
        ]
        let specs = [
            "web": ServerSpec(command: ["w"], dependsOn: ["api"], name: "web"),
            "api": ServerSpec(command: ["a"], name: "api"),
        ]
        /** The caller supplies already stream-tagged lines (production passes
            LogRecord.contextLine), so the engine appends them verbatim rather
            than owning the prefix. */
        let result = WhyEngine.diagnose(
            target: "web", statuses: statuses, specs: specs,
            evidenceLines: { name in name == "api" ? ["err: ECONNREFUSED db:5432"] : [] })
        #expect(result.rootCause?.hasPrefix("api: crashed (exit 1)") == true)
        #expect(result.findings.count == 2)
        #expect(result.findings.first?.server == "web")
        let apiFinding = result.findings.first { $0.server == "api" }
        #expect(apiFinding?.evidence.contains("err: ECONNREFUSED db:5432") == true)
    }

    @Test func healthyTargetHasNoRootCause() {
        let noCheck = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": status("web", .running)],
            specs: ["web": ServerSpec(command: ["w"], name: "web")],
            evidenceLines: { _ in [] })
        #expect(noCheck.rootCause == nil)
        #expect(noCheck.findings.first?.summary == "running (no healthcheck)")

        var checked = status("web", .running)
        checked.healthcheck = .http
        let healthy = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": checked],
            specs: ["web": ServerSpec(command: ["w"], name: "web")],
            evidenceLines: { _ in [] })
        #expect(healthy.rootCause == nil)
        #expect(healthy.findings.first?.summary == "running and healthy")
    }

    /** `running` holds until enough checks fail to turn the server unhealthy.
        A server answering 500 is running, not healthy. */
    @Test func aRunningServerIsHealthyOnlyWhileItsLatestCheckPasses() {
        func summary(_ check: HealthCheckResult?) -> String? {
            var running = status("web", .running)
            running.healthcheck = .http
            running.lastHealthCheck = check
            return WhyEngine.diagnose(
                target: "web",
                statuses: ["web": running],
                specs: ["web": ServerSpec(command: ["w"], name: "web")],
                evidenceLines: { _ in [] }
            ).findings.first?.summary
        }
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(summary(HealthCheckResult(at: at, failures: 0, passed: true)) == "running and healthy")
        #expect(
            summary(HealthCheckResult(at: at, detail: "HTTP 500", failures: 4, passed: false))
                == "running; 4 health checks failed in a row (HTTP 500)")
        #expect(
            summary(HealthCheckResult(at: at, detail: "timed out after 10s", failures: 1, passed: false))
                == "running; 1 health check failed in a row (timed out after 10s)")
        #expect(
            summary(HealthCheckResult(at: at, failures: 2, passed: false))
                == "running; 2 health checks failed in a row")
    }

    /** A running server whose latest check failed counts as broken in the
        dependency root-cause walk, both as the target itself and as a
        dependency deeper in the chain. */
    @Test func aRunningServerWithAFailingLatestCheckIsNamedAsRootCause() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        var failingApi = status("api", .running)
        failingApi.healthcheck = .http
        failingApi.lastHealthCheck = HealthCheckResult(
            at: at, detail: "HTTP 500", failures: 2, passed: false)

        let direct = WhyEngine.diagnose(
            target: "api",
            statuses: ["api": failingApi],
            specs: ["api": ServerSpec(command: ["a"], name: "api")],
            evidenceLines: { _ in [] })
        #expect(direct.rootCause == "api: running; 2 health checks failed in a row (HTTP 500)")

        let downstream = WhyEngine.diagnose(
            target: "web",
            statuses: [
                "web": status("web", .unhealthy),
                "api": failingApi,
            ],
            specs: [
                "web": ServerSpec(command: ["w"], dependsOn: ["api"], name: "web"),
                "api": ServerSpec(command: ["a"], name: "api"),
            ],
            evidenceLines: { _ in [] })
        #expect(downstream.rootCause == "api: running; 2 health checks failed in a row (HTTP 500)")
    }

    @Test func anUnhealthyServerNamesItsLatestFailure() {
        var unhealthy = status("web", .unhealthy)
        unhealthy.lastHealthCheck = HealthCheckResult(
            at: Date(timeIntervalSince1970: 1_700_000_000), detail: "connection refused", failures: 5,
            passed: false)
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": unhealthy],
            specs: ["web": ServerSpec(command: ["w"], name: "web")],
            evidenceLines: { _ in [] })
        #expect(
            result.findings.first?.summary
                == "healthcheck failing; last healthy startup; 5 health checks failed in a row (connection refused)")
    }

    @Test func portMismatchIsSurfaced() {
        var mismatched = status("web", .running)
        mismatched.declaredPort = 3000
        mismatched.observedPort = 3001
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": mismatched],
            specs: ["web": ServerSpec(command: ["w"], name: "web", port: 3000)],
            evidenceLines: { _ in [] })
        #expect(result.findings.first?.summary.contains("listening on 3001") == true)
    }

    @Test func crashedExit0SurfacesStdoutEvidence() {
        var crashed = status("web", .crashed, exit: 0)
        crashed.recentLogTail = ["[out] Another vinext REFUSAL-TOKEN already running"]
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": crashed],
            specs: ["web": ServerSpec(command: ["true"], name: "web")],
            evidenceLines: { _ in [] })
        let finding = result.findings.first
        #expect(finding?.summary.contains("exit 0") == true)
        #expect(finding?.summary.contains("controlled refusal") == true)
        #expect(finding?.evidence.contains(where: { $0.contains("REFUSAL-TOKEN") }) == true)
    }

    @Test func stoppedWithNoEventHistoryStaysABareNotRunning() {
        let stopped = status("web", .stopped, exit: 0)
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": stopped],
            specs: ["web": ServerSpec(command: ["w"], name: "web")],
            evidenceLines: { _ in [] })
        #expect(result.findings.first?.summary == "not running (stopped)")
    }

    @Test func ordinaryDirectaStopStaysABareNotRunning() {
        var stopped = status("web", .stopped, exit: 0)
        stopped.lastExit = LastExit(
            at: Date(timeIntervalSince1970: 1_700_000_000), signal: 15)
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": stopped],
            specs: ["web": ServerSpec(command: ["w"], name: "web")],
            evidenceLines: { _ in [] },
            lastStopDetail: { $0 == "web" ? "requested by stop" : nil })
        #expect(result.findings.first?.summary == "not running (stopped)")
    }

    @Test func externallySignaledStopNamesTheSignalAndThatItWasExternal() {
        var stopped = status("web", .stopped, exit: 0)
        stopped.lastExit = LastExit(
            at: Date(timeIntervalSince1970: 1_700_000_000), signal: 15)
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": stopped],
            specs: ["web": ServerSpec(command: ["w"], name: "web")],
            evidenceLines: { _ in [] },
            lastStopDetail: { $0 == "web" ? "signal=15 (external)" : nil })
        #expect(
            result.findings.first?.summary
                == "not running (stopped by signal 15 sent from outside directa)")
    }

    /** A watch-change detail names an arbitrary project file path, which can
        legitimately contain the literal substring "(external)" as a
        directory or file name. The anchored `ExternalSignalDetail.matches`
        must not read that as the external-signal marker, so the summary
        stays the bare "stopped" a directa-requested stop gets. */
    @Test func aWatchChangeDetailContainingTheSubstringIsNotMisreadAsExternal() {
        var stopped = status("web", .stopped, exit: 0)
        stopped.lastExit = LastExit(
            at: Date(timeIntervalSince1970: 1_700_000_000), signal: 15)
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": stopped],
            specs: ["web": ServerSpec(command: ["w"], name: "web")],
            evidenceLines: { _ in [] },
            lastStopDetail: { $0 == "web" ? "watch change in configs/(external)/app.json" : nil })
        #expect(result.findings.first?.summary == "not running (stopped)")
    }

    @Test func prefersTerminalEvidenceWhenTailCleared() {
        var crashed = status("web", .crashed, exit: 0)
        crashed.terminalEvidence = ["[out] persisted REFUSAL-TOKEN"]
        let result = WhyEngine.diagnose(
            target: "web",
            statuses: ["web": crashed],
            specs: ["web": ServerSpec(command: ["true"], name: "web")],
            evidenceLines: { _ in ["[err] should-not-win"] })
        let finding = result.findings.first
        #expect(finding?.evidence.contains(where: { $0.contains("persisted REFUSAL-TOKEN") }) == true)
        #expect(finding?.evidence.contains(where: { $0.contains("should-not-win") }) != true)
    }
}
