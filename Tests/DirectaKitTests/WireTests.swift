import Darwin
import DirectaTestSupport
import Foundation
import Testing

@testable import DirectaKit

@Suite struct WireCodecTests {
    @Test func requestRoundTrip() throws {
        let request = WireRequest(
            id: "c1", method: WireMethod.serverStart.rawValue,
            params: ServerTargetParams(name: "web", project: "/tmp/proj"))
        let line = try NDJSON.encodeLine(request)
        #expect(line.last == 0x0A)
        let decoded = try JSONCoding.decoder().decode(
            WireRequest<ServerTargetParams>.self, from: line.dropLast())
        #expect(decoded.id == "c1")
        #expect(decoded.params == request.params)
    }

    @Test func responseErrorEnvelope() throws {
        let response = WireResponse<WireEmpty>(
            error: WireError(code: .notFound, hint: "run: directa status --json", message: "nope"),
            id: "c2", ok: false)
        let line = try NDJSON.encodeLine(response)
        let head = try JSONCoding.decoder().decode(WireResponseHead.self, from: line.dropLast())
        #expect(head.ok == false)
        #expect(head.error?.code == .notFound)
        #expect(head.error?.hint == "run: directa status --json")
    }

    @Test func iso8601MillisecondRoundTrip() throws {
        let date = Date(timeIntervalSince1970: 1_752_868_000.123)
        let text = JSONCoding.formatISO8601(date)
        #expect(text.hasSuffix("Z"))
        #expect(text.contains("."))
        let parsed = JSONCoding.parseISO8601(text)
        #expect(parsed != nil)
        #expect(abs(parsed!.timeIntervalSince(date)) < 0.001)
    }

    /** The formatter builds its fractional digits from a millisecond integer.
        Flooring that division, rather than Swift's default `/` and `%`
        truncation toward zero, keeps a pre-epoch date's negative remainder
        from rendering as `.-500Z`, which the formatter's own parser rejects;
        a timestamp that will not parse is a log line that cannot be queried.
        Nothing in directa formats a pre-1970 date today, so this pins a property
        of the formatter rather than a live path. */
    @Test(arguments: [-0.5, -1.25, -1_000_000.001, -0.999])
    func aDateBeforeTheEpochStillRoundTrips(seconds: Double) throws {
        let date = Date(timeIntervalSince1970: seconds)
        let text = JSONCoding.formatISO8601(date)
        #expect(!text.contains(".-"))
        let parsed = try #require(JSONCoding.parseISO8601(text))
        #expect(abs(parsed.timeIntervalSince(date)) < 0.001)
    }

    @Test func ndjsonBufferSplitsFrames() {
        var buffer = NDJSONBuffer()
        let first = buffer.feed(Data("{\"a\":1}\n{\"b\":".utf8))
        #expect(first.count == 1)
        let second = buffer.feed(Data("2}\n".utf8))
        #expect(second.count == 1)
        #expect(String(data: second[0], encoding: .utf8) == "{\"b\":2}")
    }

    /** A single very long line (an unbounded `directa logs` response) fed in
        fixed-size chunks comes out as exactly one identical line. `NDJSONBuffer`
        tracks how far it has already scanned for a newline (`scanned`) so each
        chunk resumes from there instead of rescanning the whole buffer; feeding
        several thousand chunks here pins correctness across that many `feed`
        calls without asserting on timing. */
    @Test func ndjsonBufferFramesAMultiMegabyteLineSplitAcrossManyChunks() {
        var buffer = NDJSONBuffer()
        let payload = Data(repeating: UInt8(ascii: "x"), count: 2_000_000)
        var line = payload
        line.append(0x0A)
        var framed: [Data] = []
        var offset = line.startIndex
        let chunkSize = 8192
        while offset < line.endIndex {
            let end = line.index(offset, offsetBy: chunkSize, limitedBy: line.endIndex) ?? line.endIndex
            framed.append(contentsOf: buffer.feed(line[offset..<end]))
            offset = end
        }
        #expect(framed.count == 1)
        #expect(framed[0] == payload)
    }

    /** Several complete lines delivered in one chunk all come back from the
        same `feed` call, in order. */
    @Test func ndjsonBufferFramesSeveralLinesInOneChunk() {
        var buffer = NDJSONBuffer()
        let lines = buffer.feed(Data("{\"a\":1}\n{\"b\":2}\n{\"c\":3}\n".utf8))
        #expect(lines.map { String(data: $0, encoding: .utf8) } == ["{\"a\":1}", "{\"b\":2}", "{\"c\":3}"])
    }

    /** A chunk boundary that lands exactly on the newline byte: the first
        `feed` call ends with `\n` and nothing else, the second starts a fresh
        line with no leftover partial data from the first. */
    @Test func ndjsonBufferHandlesAChunkBoundaryOnTheNewlineByte() {
        var buffer = NDJSONBuffer()
        let first = buffer.feed(Data("{\"a\":1}\n".utf8))
        #expect(first.map { String(data: $0, encoding: .utf8) } == ["{\"a\":1}"])
        let second = buffer.feed(Data("{\"b\":2}\n".utf8))
        #expect(second.map { String(data: $0, encoding: .utf8) } == ["{\"b\":2}"])
    }

    /** Empty lines (a bare `\n`) are dropped rather than surfaced as
        zero-length frames. */
    @Test func ndjsonBufferSkipsEmptyLines() {
        var buffer = NDJSONBuffer()
        let lines = buffer.feed(Data("\n\n{\"a\":1}\n\n".utf8))
        #expect(lines.map { String(data: $0, encoding: .utf8) } == ["{\"a\":1}"])
    }

    /** A trailing partial line with no newline yet returns nothing and stays
        buffered until the newline arrives on a later `feed`. A third feed with
        two more lines, one of them starting well within the byte count the
        earlier partial line advanced the internal scan position by, catches a
        buffer that forgets to reset that position once a line drains: a stale
        position past a later chunk's first newline would skip it and merge two
        lines into one. */
    @Test func ndjsonBufferRetainsAPartialTailAcrossFeeds() {
        var buffer = NDJSONBuffer()
        let first = buffer.feed(Data("{\"a\":1".utf8))
        #expect(first.isEmpty)
        let second = buffer.feed(Data("}\n{\"b\":2}\n".utf8))
        #expect(second.map { String(data: $0, encoding: .utf8) } == ["{\"a\":1}", "{\"b\":2}"])
        let third = buffer.feed(Data("{}\n123\n".utf8))
        #expect(third.map { String(data: $0, encoding: .utf8) } == ["{}", "123"])
    }

    @Test func statusSchemaGolden() throws {
        let status = ServerStatus(
            declaredPort: 3000,
            healthcheck: .none,
            lastExit: LastExit(at: Date(timeIntervalSince1970: 1_752_868_000), code: 1),
            logPath: "/logs/web/current.log",
            phase: .crashed,
            project: "/tmp/proj",
            server: "web"
        )
        let json = String(data: try JSONCoding.encoder().encode(status), encoding: .utf8)!
        /** Sorted keys make this deterministic; the golden string is the contract.
            A nil errorSummary is omitted, so this shape is unchanged by the field. */
        #expect(
            json
                == #"{"declaredPort":3000,"healthcheck":"none","lastExit":{"at":"2025-07-18T19:46:40.000Z","code":1},"logPath":"/logs/web/current.log","phase":"crashed","project":"/tmp/proj","server":"web"}"#
        )
    }

    @Test func aMachineWideStatusListIsOneNDJSONLine() throws {
        /** `status --all` of a 24-server monorepo is one JSON array on one
            line. Interior newlines would break NDJSON framing; a failed
            round-trip would mean the client timed out on a frame it could not
            parse. */
        let servers = (0..<24).map { index in
            ServerStatus(
                declaredPort: 3000 + index,
                healthcheck: .tcp,
                logPath: "/logs/s\(index)/current.log",
                phase: .running,
                project: "/p",
                server: "s\(String(format: "%02d", index))",
                url: "http://p.localhost:\(3000 + index)/")
        }
        let line = try NDJSON.encodeLine(ServerListResult(servers: servers, trusted: true))
        #expect(line.last == 0x0A)
        #expect(line.dropLast().contains(0x0A) == false)
        let decoded = try JSONCoding.decoder().decode(
            ServerListResult.self, from: line.dropLast())
        #expect(decoded.servers.count == 24)
        #expect(decoded.servers.first?.server == "s00")
        #expect(decoded.servers.last?.server == "s23")
        #expect(decoded.trusted == true)
    }

    @Test func errorSummarySchemaGolden() throws {
        let status = ServerStatus(
            declaredPort: 3000,
            errorSummary: ErrorSummary(
                count: 3,
                firstAt: Date(timeIntervalSince1970: 1_752_868_000),
                lastAt: Date(timeIntervalSince1970: 1_752_868_004)),
            healthcheck: .none,
            logPath: "/logs/web/current.log",
            phase: .crashed,
            project: "/tmp/proj",
            server: "web"
        )
        let json = String(data: try JSONCoding.encoder().encode(status), encoding: .utf8)!
        #expect(
            json
                == #"{"declaredPort":3000,"errorSummary":{"count":3,"firstAt":"2025-07-18T19:46:40.000Z","lastAt":"2025-07-18T19:46:44.000Z"},"healthcheck":"none","logPath":"/logs/web/current.log","phase":"crashed","project":"/tmp/proj","server":"web"}"#
        )
    }

    /** `lastHealthCheck` sorts between `healthcheck` and `logPath`; `detail`
        is present on a failure and absent on a pass, and the goldens above,
        which carry no check, are unchanged by the field. */
    @Test func statusSchemaGoldenWithTheLatestHealthCheck() throws {
        let failed = ServerStatus(
            declaredPort: 3000,
            healthcheck: .http,
            lastHealthCheck: HealthCheckResult(
                at: Date(timeIntervalSince1970: 1_752_868_000), detail: "HTTP 500", failures: 4,
                passed: false),
            logPath: "/logs/web/current.log",
            phase: .running,
            project: "/tmp/proj",
            server: "web"
        )
        let failedJSON = String(data: try JSONCoding.encoder().encode(failed), encoding: .utf8)!
        #expect(
            failedJSON
                == #"{"declaredPort":3000,"healthcheck":"http","lastHealthCheck":{"at":"2025-07-18T19:46:40.000Z","detail":"HTTP 500","failures":4,"passed":false},"logPath":"/logs/web/current.log","phase":"running","project":"/tmp/proj","server":"web"}"#
        )

        var passed = failed
        passed.lastHealthCheck = HealthCheckResult(
            at: Date(timeIntervalSince1970: 1_752_868_002), failures: 0, passed: true)
        let passedJSON = String(data: try JSONCoding.encoder().encode(passed), encoding: .utf8)!
        #expect(
            passedJSON
                == #"{"declaredPort":3000,"healthcheck":"http","lastHealthCheck":{"at":"2025-07-18T19:46:42.000Z","failures":0,"passed":true},"logPath":"/logs/web/current.log","phase":"running","project":"/tmp/proj","server":"web"}"#
        )
        #expect(try JSONCoding.decoder().decode(ServerStatus.self, from: Data(failedJSON.utf8)) == failed)
    }

    /** The worktree display fields are a contract like any other: their key
        names and sort positions are pinned here, and their absence (a main
        checkout) is the golden above, which omits both. */
    @Test func statusSchemaGoldenWithAWorktreeLabel() throws {
        let status = ServerStatus(
            declaredPort: 3000,
            healthcheck: .none,
            logPath: "/logs/web/current.log",
            mainProject: "myproj",
            phase: .running,
            project: "/tmp/proj",
            server: "web",
            url: "http://proj.localhost:3000/",
            worktree: "review"
        )
        let json = String(data: try JSONCoding.encoder().encode(status), encoding: .utf8)!
        #expect(
            json
                == #"{"declaredPort":3000,"healthcheck":"none","logPath":"/logs/web/current.log","mainProject":"myproj","phase":"running","project":"/tmp/proj","server":"web","url":"http://proj.localhost:3000/","worktree":"review"}"#
        )
    }

    /** `daemon.info` is what every other command's hint points at, so its shape
        is a contract like any other and had no golden until it grew a field. A
        serving daemon encodes exactly what it always did: `restoring` is omitted
        rather than false, which is the compatibility claim. */
    @Test func daemonInfoSchemaGoldenOmitsRestoringWhenServing() throws {
        let info = DaemonInfo(
            dataDir: "/data", daemonVersion: "1.4.0", logsDir: "/logs", pid: 42, proto: 1,
            socketPath: "/data/daemon.sock")
        let json = String(data: try JSONCoding.encoder().encode(info), encoding: .utf8)!
        #expect(
            json
                == #"{"daemonVersion":"1.4.0","dataDir":"/data","logsDir":"/logs","pid":42,"proto":1,"socketPath":"/data/daemon.sock"}"#
        )
    }

    /** The one shape a client branches on to tell a daemon that is coming back
        from one that is gone. */
    @Test func daemonInfoSchemaGoldenWhileRestoring() throws {
        let info = DaemonInfo(
            dataDir: "/data", daemonVersion: "1.4.0", logsDir: "/logs", pid: 42, proto: 1,
            restoring: true, socketPath: "/data/daemon.sock")
        let json = String(data: try JSONCoding.encoder().encode(info), encoding: .utf8)!
        #expect(
            json
                == #"{"daemonVersion":"1.4.0","dataDir":"/data","logsDir":"/logs","pid":42,"proto":1,"restoring":true,"socketPath":"/data/daemon.sock"}"#
        )
    }

    /** `claimedProjects` is append-only like `restoring`: present only once a
        caller sets it, so `directa doctor` can tell a daemon that never
        claims anything (an empty array) apart from one built before the field
        existed (absent, and the orphan-log-dir finding must skip rather than
        guess). */
    @Test func daemonInfoSchemaGoldenWithClaimedProjects() throws {
        let info = DaemonInfo(
            claimedProjects: ["/p/api", "/p/web"], dataDir: "/data", daemonVersion: "1.4.0",
            logsDir: "/logs", pid: 42, proto: 1, socketPath: "/data/daemon.sock")
        let json = String(data: try JSONCoding.encoder().encode(info), encoding: .utf8)!
        #expect(
            json
                == #"{"claimedProjects":["/p/api","/p/web"],"daemonVersion":"1.4.0","dataDir":"/data","logsDir":"/logs","pid":42,"proto":1,"socketPath":"/data/daemon.sock"}"#
        )
    }

    /** A main checkout answers exactly as it did before the effective-host
        fields existed: they are omitted when nil, which is the compatibility
        claim, asserted rather than assumed. */
    @Test func checkResultSchemaGoldenIsUnchangedWithoutAnEffectiveHost() throws {
        let result = CheckResult(
            errors: [], host: "app.localhost", servers: ["api", "web"], warnings: [])
        let json = String(data: try JSONCoding.encoder().encode(result), encoding: .utf8)!
        #expect(
            json
                == #"{"errors":[],"host":"app.localhost","servers":["api","web"],"warnings":[]}"#
        )
    }

    @Test func checkResultSchemaGoldenWithAnOverlayHostAndAWorktreeLabel() throws {
        let result = CheckResult(
            effectiveHost: "pinned.localhost",
            effectiveHostReason: .localOverlay,
            errors: [],
            host: "app.localhost",
            serverHosts: [
                EffectiveHost(
                    declared: "app.localhost", effective: "pinned.localhost",
                    reason: .localOverlay, server: "api")
            ],
            servers: ["api", "web"],
            warnings: [],
            worktree: "review")
        let json = String(data: try JSONCoding.encoder().encode(result), encoding: .utf8)!
        #expect(
            json
                == #"{"effectiveHost":"pinned.localhost","effectiveHostReason":"local-overlay","errors":[],"host":"app.localhost","serverHosts":[{"declared":"app.localhost","effective":"pinned.localhost","reason":"local-overlay","server":"api"}],"servers":["api","web"],"warnings":[],"worktree":"review"}"#
        )
    }

    /** `daemon.shutdown`'s params: a plain drain encodes the `{}` every client
        has always sent, and `{}` or an unknown key from a newer client decodes
        as a drain. */
    @Test func shutdownParamsSchemaGolden() throws {
        func encoded(_ params: ShutdownParams) throws -> String {
            String(data: try JSONCoding.encoder().encode(params), encoding: .utf8)!
        }
        #expect(try encoded(ShutdownParams()) == "{}")
        #expect(try encoded(ShutdownParams(handoff: true)) == #"{"handoff":true}"#)
        #expect(try encoded(ShutdownParams(handoff: false)) == #"{"handoff":false}"#)
        let decoder = JSONCoding.decoder()
        #expect(try decoder.decode(ShutdownParams.self, from: Data("{}".utf8)) == ShutdownParams())
        #expect(
            try decoder.decode(ShutdownParams.self, from: Data(#"{"handoff":true,"later":1}"#.utf8))
                == ShutdownParams(handoff: true))
    }

    /** `server.awaitChange`'s params: the first call omits `after`. */
    @Test func awaitChangeParamsSchemaGolden() throws {
        func encoded(_ params: AwaitChangeParams) throws -> String {
            let data = try JSONCoding.encoder().encode(params)
            return try #require(String(data: data, encoding: .utf8))
        }
        #expect(try encoded(AwaitChangeParams(timeoutSeconds: 25)) == #"{"timeoutSeconds":25}"#)
        #expect(
            try encoded(AwaitChangeParams(after: "0B5C2A6E-1F3D-4E8A-9C7B-2D4F6A8C0E1B-7", timeoutSeconds: 25))
                == #"{"after":"0B5C2A6E-1F3D-4E8A-9C7B-2D4F6A8C0E1B-7","timeoutSeconds":25}"#)
        #expect(
            try JSONCoding.decoder().decode(AwaitChangeParams.self, from: Data(#"{"timeoutSeconds":1.5}"#.utf8))
                == AwaitChangeParams(timeoutSeconds: 1.5))
    }

    @Test func awaitChangeResultSchemaGolden() throws {
        let result = AwaitChangeResult(changed: true, token: "0B5C2A6E-1F3D-4E8A-9C7B-2D4F6A8C0E1B-8")
        #expect(
            String(data: try JSONCoding.encoder().encode(result), encoding: .utf8)
                == #"{"changed":true,"token":"0B5C2A6E-1F3D-4E8A-9C7B-2D4F6A8C0E1B-8"}"#)
        #expect(
            try JSONCoding.decoder().decode(
                AwaitChangeResult.self, from: Data(#"{"changed":false,"token":"x"}"#.utf8))
                == AwaitChangeResult(changed: false, token: "x"))
    }

    /** `project.forget`'s result names the servers it dropped along with the
        row, trust, and log directory: `doctor --fix` reports the count in its
        finding without a second query. */
    @Test func projectForgetResultSchemaGolden() throws {
        let result = ProjectForgetResult(servers: ["api", "web"])
        let json = String(data: try JSONCoding.encoder().encode(result), encoding: .utf8)!
        #expect(json == #"{"servers":["api","web"]}"#)
    }

    /** `logs.removeOrphan` carries a directory name, never a path, and answers
        with the outcome and the path it checked. */
    @Test func logsRemoveOrphanSchemaGolden() throws {
        let params = LogsRemoveOrphanParams(directory: "app-deadbeef")
        #expect(
            String(data: try JSONCoding.encoder().encode(params), encoding: .utf8)
                == #"{"directory":"app-deadbeef"}"#)
        let refused = LogsRemoveOrphanResult(
            path: URL(fileURLWithPath: "/logs/app-deadbeef"), removal: .refused(.link))
        #expect(
            String(data: try JSONCoding.encoder().encode(refused), encoding: .utf8)
                == #"{"outcome":"refused","path":"/logs/app-deadbeef","reason":"it is a link to another location, not a log directory directa created","remedy":"remove the link yourself if nothing needs it"}"#
        )
        let removed = LogsRemoveOrphanResult(
            path: URL(fileURLWithPath: "/logs/app-deadbeef"), removal: .removed)
        #expect(
            String(data: try JSONCoding.encoder().encode(removed), encoding: .utf8)
                == #"{"outcome":"removed","path":"/logs/app-deadbeef"}"#)
        let failed = LogsRemoveOrphanResult(
            path: URL(fileURLWithPath: "/logs/app-deadbeef"), removal: .failed("busy"))
        #expect(
            String(data: try JSONCoding.encoder().encode(failed), encoding: .utf8)
                == #"{"outcome":"failed","path":"/logs/app-deadbeef","reason":"busy"}"#)
        for result in [refused, removed, failed] {
            let decoded = try JSONCoding.decoder().decode(
                LogsRemoveOrphanResult.self, from: JSONCoding.encoder().encode(result))
            #expect(decoded == result)
        }
    }

    /** The contract makes `reason` optional on the wire, so a refusal or a
        failure that arrives without one still decodes, with a generic reason. */
    @Test func logsRemoveOrphanResultWithoutAReasonStillDecodes() throws {
        let refused = try JSONCoding.decoder().decode(
            LogsRemoveOrphanResult.self, from: Data(#"{"outcome":"refused","path":"/l/a-deadbeef"}"#.utf8))
        #expect(refused.outcome == .refused(reason: "the daemon refused", remedy: nil))
        let failed = try JSONCoding.decoder().decode(
            LogsRemoveOrphanResult.self, from: Data(#"{"outcome":"failed","path":"/l/a-deadbeef"}"#.utf8))
        #expect(failed.outcome == .failed(reason: "the removal failed"))
    }

    @Test func isUnknownMethodMatchesOnlyTheExactRefusalForThatMethod() {
        let refusal = WireError(
            code: .usage, message: WireError.unknownMethodMessage(WireMethod.projectForget.rawValue))
        #expect(refusal.isUnknownMethod(.projectForget))
        #expect(!refusal.isUnknownMethod(.logsRemoveOrphan))
        #expect(
            !WireError(code: .internalError, message: refusal.message).isUnknownMethod(.projectForget))
        #expect(!WireError(code: .usage, message: "bad params").isUnknownMethod(.projectForget))
    }

    /** Append-only is a wire promise: a reason the current daemon never
        produces (the worktree label host was removed) must still decode, so an
        older daemon on the socket does not break a newer CLI. */
    @Test func legacyWorktreeReasonStillDecodes() throws {
        let json =
            #"{"effectiveHost":"worktree-review.app.localhost","effectiveHostReason":"linked-worktree","errors":[],"host":"app.localhost","servers":["web"],"warnings":[]}"#
        let result = try JSONCoding.decoder().decode(CheckResult.self, from: Data(json.utf8))
        #expect(result.effectiveHost == "worktree-review.app.localhost")
        #expect(result.effectiveHostReason == .linkedWorktree)
    }

    /** An events response from a daemon newer than this build can carry a kind
        this build predates. Decoding must not fail the whole response over one
        unrecognized string, the rest of the events must stay intact, and the
        unrecognized kind must round-trip byte-identical (a client that only
        relays events, rather than interpreting them, must never mutate data it
        does not understand). */
    @Test func unknownEventKindDecodesAndRoundTripsWithTheRestOfTheEvents() throws {
        let json =
            #"{"events":[{"at":"2025-07-18T19:46:40.000Z","kind":"started","project":"/tmp/proj","server":"web"},{"at":"2025-07-18T19:46:40.000Z","kind":"rebalanced","project":"/tmp/proj","server":"web"}]}"#
        let result = try JSONCoding.decoder().decode(EventsQueryResult.self, from: Data(json.utf8))
        #expect(result.events.count == 2)
        #expect(result.events[0].kind == .started)
        #expect(result.events[1].kind == .unknown("rebalanced"))
        let reencoded = String(data: try JSONCoding.encoder().encode(result), encoding: .utf8)
        #expect(reencoded == json)
    }

    /** Every kind this build names decodes to that case, never to `.unknown`. */
    @Test func everyNamedEventKindDecodesToItsCase() throws {
        let expected: [String: EventKind] = [
            "crashed": .crashed, "failed": .failed, "healthy": .healthy, "marked": .marked,
            "registered": .registered, "started": .started, "stopped": .stopped,
            "unhealthy": .unhealthy, "unregistered": .unregistered,
        ]
        var decoded: [String: EventKind] = [:]
        for raw in expected.keys {
            decoded[raw] = try JSONCoding.decoder().decode(EventKind.self, from: Data("\"\(raw)\"".utf8))
        }
        #expect(decoded == expected)
    }

    private func encoded<T: Encodable>(_ value: T) throws -> String {
        try #require(String(data: JSONCoding.encoder().encode(value), encoding: .utf8))
    }

    private let logAt = Date(timeIntervalSince1970: 1_752_868_000)

    /** `LogStream` is not `CodingKeyRepresentable`, so a `[LogStream: Int]`
        would encode as an alternating array; both count types are structs so
        they encode as objects. */
    @Test func logCursorAndStreamCountsEncodeAsObjects() throws {
        #expect(try encoded(LogCursor(at: logAt, count: 3)) == #"{"at":"2025-07-18T19:46:40.000Z","count":3}"#)
        #expect(
            try encoded(LogStreamCounts(err: 1, mark: 0, out: 20, sys: 4))
                == #"{"err":1,"mark":0,"out":20,"sys":4}"#)
        #expect(try encoded(LogStreamCounts(out: 300)) == #"{"out":300}"#)
        #expect(
            try encoded(LogStreamTotals(err: 1, mark: 0, out: 20, sys: 4))
                == #"{"err":1,"mark":0,"out":20,"sys":4}"#)
        #expect(try encoded(LogStreamTotals()) == #"{"err":0,"mark":0,"out":0,"sys":0}"#)
        #expect(try encoded(LogCursor.origin) == #"{"at":"1970-01-01T00:00:00.000Z","count":0}"#)
        #expect(
            try encoded(LogCursor(at: logAt, count: 30_000, position: LogFilePosition(file: 1_234_567, offset: 2_097_151)))
                == #"{"at":"2025-07-18T19:46:40.000Z","count":30000,"position":{"file":1234567,"offset":2097151}}"#)
    }

    /** A cursor from a daemon that predates positions decodes with none,
        and one carrying a position decodes it whole. */
    @Test func logCursorsDecodeWithAndWithoutAPosition() throws {
        let plain = #"{"at":"2025-07-18T19:46:40.000Z","count":3}"#
        #expect(try JSONCoding.decoder().decode(LogCursor.self, from: Data(plain.utf8)) == LogCursor(at: logAt, count: 3))
        let positioned = #"{"at":"2025-07-18T19:46:40.000Z","count":3,"position":{"file":9,"offset":120}}"#
        #expect(
            try JSONCoding.decoder().decode(LogCursor.self, from: Data(positioned.utf8))
                == LogCursor(at: logAt, count: 3, position: LogFilePosition(file: 9, offset: 120)))
    }

    @Test func logsQueryParamsSchemaGolden() throws {
        let params = LogsQueryParams(
            after: LogCursor(at: logAt, count: 2), maxLineCharacters: 400, name: "web", project: "/tmp/proj",
            streams: [.out, .sys], tailByStream: LogStreamCounts(err: 300, mark: 50, out: 300, sys: 50))
        #expect(
            try encoded(params)
                == #"{"after":{"at":"2025-07-18T19:46:40.000Z","count":2},"maxLineCharacters":400,"name":"web","project":"/tmp/proj","streams":["out","sys"],"tailByStream":{"err":300,"mark":50,"out":300,"sys":50}}"#
        )
        #expect(
            try encoded(LogsQueryParams(head: 200, name: "web", project: "/tmp/proj"))
                == #"{"head":200,"name":"web","project":"/tmp/proj"}"#)
    }

    @Test func logsQueryResultSchemaGolden() throws {
        let result = LogsQueryResult(
            cursor: LogCursor(at: logAt, count: 1), lines: [LogRecord(at: logAt, stream: .out, text: "ready")],
            totals: LogStreamTotals(err: 0, mark: 0, out: 1, sys: 0))
        #expect(
            try encoded(result)
                == #"{"cursor":{"at":"2025-07-18T19:46:40.000Z","count":1},"lines":[{"at":"2025-07-18T19:46:40.000Z","stream":"out","text":"ready"}],"totals":{"err":0,"mark":0,"out":1,"sys":0}}"#
        )
    }

    /** Append-only both ways: an older client's params decode with every new
        field absent, and an older daemon's result (no cursor, no totals)
        decodes too, which is how a newer CLI tells it needs a restart. */
    @Test func olderLogsFramesStillDecode() throws {
        let oldParams = #"{"name":"web","project":"/tmp/proj","since":"2025-07-18T19:46:40.000Z","tail":5}"#
        let params = try JSONCoding.decoder().decode(LogsQueryParams.self, from: Data(oldParams.utf8))
        #expect(params == LogsQueryParams(name: "web", project: "/tmp/proj", since: logAt, tail: 5))
        #expect(params.refusal() == nil)
        let oldResult = #"{"lines":[]}"#
        let result = try JSONCoding.decoder().decode(LogsQueryResult.self, from: Data(oldResult.utf8))
        #expect(result == LogsQueryResult(lines: []))
        #expect(result.cursor == nil)
    }

    @Test func logsQueryParamsRefuseEachExclusivePair() {
        let cursor = LogCursor(at: logAt, count: 0)
        let byStream = LogStreamCounts(out: 10)
        let refused: [(LogsQueryParams, String)] = [
            (LogsQueryParams(after: cursor, name: "web", project: "/p", since: logAt), "after with since"),
            (LogsQueryParams(after: cursor, name: "web", project: "/p", sinceMark: "m1"), "after with sinceMark"),
            (LogsQueryParams(name: "web", project: "/p", tail: 5, tailByStream: byStream), "tail with tailByStream"),
            (LogsQueryParams(head: 5, name: "web", project: "/p", tail: 5), "head with tail"),
            (LogsQueryParams(head: 5, name: "web", project: "/p", tailByStream: byStream), "head with tailByStream"),
        ]
        for (params, label) in refused {
            #expect(params.refusal()?.code == .usage, "\(label)")
            #expect(params.refusal()?.hint != nil, "\(label)")
        }
        #expect(
            LogsQueryParams(after: cursor, head: 5, name: "web", project: "/p").refusal() == nil)
        #expect(
            LogsQueryParams(name: "web", project: "/p", since: logAt, sinceMark: "m1", tail: 5).refusal() == nil)
    }

    @Test func logsQueryParamsRefuseNegativeCountsAndAnEmptyLineBudget() {
        let refused: [(LogsQueryParams, String)] = [
            (LogsQueryParams(after: LogCursor(at: logAt, count: -1), name: "w", project: "/p"), "after.count"),
            (LogsQueryParams(head: -1, name: "w", project: "/p"), "head"),
            (LogsQueryParams(name: "w", project: "/p", tail: -1), "tail"),
            (LogsQueryParams(name: "w", project: "/p", tailByStream: LogStreamCounts(sys: -3)), "tailByStream.sys"),
        ]
        for (params, field) in refused {
            let refusal = params.refusal()
            #expect(refusal?.code == .usage, "\(field)")
            #expect(refusal?.message.hasPrefix("\(field) is ") == true, "\(field)")
        }
        #expect(LogsQueryParams(maxLineCharacters: 0, name: "w", project: "/p").refusal()?.code == .usage)
        #expect(LogsQueryParams(maxLineCharacters: 1, name: "w", project: "/p").refusal() == nil)
        #expect(
            LogsQueryParams(
                name: "w", project: "/p", tailByStream: LogStreamCounts(err: 0, mark: 0, out: Int.max, sys: 0)
            ).refusal() == nil)
    }

    @Test func eventsQueryParamsRefuseANegativeTailOnly() {
        #expect(
            EventsQueryParams(project: "/p", tail: -1).refusal()
                == WireError(
                    code: .usage, hint: "send tail as 0 or more",
                    message: "tail is -1, but an event count cannot be negative"))
        #expect(EventsQueryParams(tail: Int.min).refusal()?.code == .usage)
        #expect(EventsQueryParams(project: "/p", tail: 0).refusal() == nil)
        #expect(EventsQueryParams(project: "/p").refusal() == nil)
    }

    /** A pattern that does not compile, or that nests an unbounded repeat,
        is refused before any server is looked up; a safe one passes. */
    @Test func logsQueryParamsRefuseAnUnsafeGrep() throws {
        let broken = try #require(LogsQueryParams(grep: "(unbalanced", name: "w", project: "/p").refusal())
        #expect(broken.code == .usage)
        #expect(broken.hint == "fix the pattern, or drop --grep to see every line")
        #expect(broken.message.hasPrefix("--grep is not a valid regular expression: "))
        let nested = try #require(LogsQueryParams(grep: "^(a+)+$", name: "w", project: "/p").refusal())
        #expect(
            nested.message
                == "--grep is not a valid regular expression: '^(a+)+$' repeats a group that itself repeats without bound (like (a+)+), which can make the log reader run for minutes on a single line; rewrite it without the nested repeat"
        )
        #expect(LogsQueryParams(grep: "error|warn", name: "w", project: "/p").refusal() == nil)
    }

    /** `HealthCheckSpec.insecure` is optional so existing configs without it
        keep parsing and encode unchanged, while `insecure: true` round-trips
        in sorted key order. */
    @Test func healthCheckSpecInsecureRoundTripsAndOmitsWhenNil() throws {
        let plain = HealthCheckSpec(type: .http, url: "https://127.0.0.1:8443/health")
        #expect(
            try encoded(plain)
                == #"{"type":"http","url":"https://127.0.0.1:8443/health"}"#)
        let insecure = HealthCheckSpec(
            insecure: true, type: .http, url: "https://127.0.0.1:8443/health")
        let insecureJSON = try encoded(insecure)
        #expect(
            insecureJSON
                == #"{"insecure":true,"type":"http","url":"https://127.0.0.1:8443/health"}"#)
        #expect(
            try JSONCoding.decoder().decode(HealthCheckSpec.self, from: Data(insecureJSON.utf8))
                == insecure)
        #expect(
            try JSONCoding.decoder().decode(
                HealthCheckSpec.self,
                from: Data(#"{"type":"http","url":"https://127.0.0.1:8443/health"}"#.utf8)
            ).insecure == nil)
    }

    /** Every project-scoped wire param conforms to `ProjectScoped` so the
        daemon's decode seam can normalize `project` generically. */
    @Test func projectScopedParamsMutateProjectThroughTheProtocol() {
        func normalized<T: ProjectScoped>(_ value: T) -> String {
            var copy = value
            copy.project = "/canonical"
            return copy.project
        }
        #expect(normalized(ServerTargetParams(name: "web", project: "/raw")) == "/canonical")
        #expect(normalized(ProjectParams(project: "/raw")) == "/canonical")
        #expect(
            normalized(
                RegisterParams(project: "/raw", spec: ServerSpec(command: ["x"], name: "web")))
                == "/canonical")
        #expect(
            normalized(EnsureParams(name: "web", project: "/raw", timeoutSeconds: 5))
                == "/canonical")
        #expect(
            normalized(
                WaitParams(condition: .healthy, name: "web", project: "/raw", timeoutSeconds: 5))
                == "/canonical")
        #expect(normalized(RestartParams(project: "/raw")) == "/canonical")
        #expect(normalized(GroupParams(project: "/raw")) == "/canonical")
        #expect(
            normalized(LockParams(holderPid: 1, project: "/raw", resource: "db")) == "/canonical")
        #expect(normalized(LockStatusParams(project: "/raw", resource: "db")) == "/canonical")
        #expect(normalized(ProjectOnlyParams(project: "/raw")) == "/canonical")
        #expect(
            normalized(WriteConfigParams(baselineHash: "", content: "{}", project: "/raw"))
                == "/canonical")
        #expect(normalized(InitConfigParams(mode: .create, project: "/raw")) == "/canonical")
        #expect(normalized(LogsQueryParams(name: "web", project: "/raw")) == "/canonical")
        #expect(normalized(MarkParams(project: "/raw", text: "m")) == "/canonical")
    }

    @Test func serverSpecValidationRejectsInvalidHealthcheckURLs() {
        let empty = ServerSpec(
            command: ["x"], healthcheck: HealthCheckSpec(type: .http, url: ""), name: "api", port: 3000)
        #expect(empty.validationErrors().contains { $0.contains("healthcheck url is empty") })

        let relativeNoBase = ServerSpec(
            command: ["x"], healthcheck: HealthCheckSpec(type: .http, url: "/health"), name: "api")
        #expect(
            relativeNoBase.validationErrors().contains {
                $0.contains("healthcheck url") && $0.contains("no port or url to resolve it against")
            })

        let relativeWithPort = ServerSpec(
            command: ["x"], healthcheck: HealthCheckSpec(type: .http, url: "/health"), name: "api",
            port: 3000)
        #expect(relativeWithPort.validationErrors().isEmpty)

        let relativeWithURL = ServerSpec(
            command: ["x"], healthcheck: HealthCheckSpec(type: .http, url: "/health"), name: "api",
            url: "http://app.localhost:3000/")
        #expect(relativeWithURL.validationErrors().isEmpty)

        let hostless = ServerSpec(
            command: ["x"], healthcheck: HealthCheckSpec(type: .http, url: "health"), name: "api",
            port: 3000)
        #expect(
            hostless.validationErrors().contains {
                $0.contains("healthcheck url") && $0.contains("neither an absolute URL nor a path starting with '/'")
            })

        let emptyHost = ServerSpec(
            command: ["x"], healthcheck: HealthCheckSpec(type: .http, url: "http:///health"), name: "api",
            port: 3000)
        #expect(
            emptyHost.validationErrors().contains {
                $0.contains("healthcheck url") && $0.contains("neither an absolute URL nor a path starting with '/'")
            })

        let tokenized = ServerSpec(
            command: ["x"], healthcheck: HealthCheckSpec(type: .http, url: "http://{host}:{port}/health"),
            name: "api", port: 3000)
        #expect(tokenized.validationErrors().isEmpty)
    }
}

@Suite(.temporaryTree) struct PathTests {
    @Test func sunPathLimit() {
        #expect(DirectaPaths.fitsSunPath("/tmp/short.sock"))
        #expect(!DirectaPaths.fitsSunPath(String(repeating: "x", count: 104)))
    }

    /** The client and the daemon must refuse an over-long `DIRECTA_SOCKET` with
        the exact same text, since that is the one place either side names the
        cause: the client raises it before `connect(2)`, and the daemon raises
        it before taking the single-instance lock. */
    @Test func sunPathLimitMessageNamesTheOffendingPath() {
        #expect(
            DirectaPaths.sunPathLimitMessage("/tmp/too-long.sock")
                == "socket path exceeds sun_path limit: /tmp/too-long.sock")
    }

    @Test func serverIDShape() {
        #expect(serverID(project: "/a/b", name: "web") == "/a/b::web")
        #expect(parseServerID("/a/b::web")?.project == "/a/b")
        #expect(parseServerID("/a/b::web")?.name == "web")
        /** Last `::` wins, so a project path carrying the separator still
            round-trips. Front-split would call the project `/a` and the name
            `b::web`. */
        #expect(parseServerID("/a::b::web")?.project == "/a::b")
        #expect(parseServerID("/a::b::web")?.name == "web")
        #expect(parseServerID("no-separator") == nil)
    }

    /** The menu bar logs and displays failures through `localizedDescription`,
        and a bare Error struct renders there as "The operation couldn't be
        completed. (DirectaKit.WireError error 1.)". That is what a real failed
        agent register showed: nothing wrong, nowhere, nothing to do, while the
        message and its remediation command sat unread on the value. */
    @Test func wireErrorReadsAsItsOwnMessageAndHint() {
        let withHint = WireError(
            code: .daemonUnreachable, hint: "run: directa daemon start",
            message: "ddirecta is not listening")
        #expect(withHint.localizedDescription == "ddirecta is not listening (run: directa daemon start)")

        let withoutHint = WireError(code: .internalError, message: "ddirecta never answered")
        #expect(withoutHint.localizedDescription == "ddirecta never answered")

        /** The regression guard: the Foundation default must not come back. */
        #expect(withHint.localizedDescription.contains("couldn't be completed") == false)
    }

    @Test func hash8Stable() {
        #expect(DirectaPaths.hash8("/Users/x/code/proj") == DirectaPaths.hash8("/Users/x/code/proj"))
        #expect(DirectaPaths.hash8("/a") != DirectaPaths.hash8("/b"))
        #expect(DirectaPaths.hash8("/a").count == 8)
    }

    @Test func userLibraryResidueCoversCachesPrefsAndSavedState() {
        let paths = DirectaPaths.userLibraryResidue(home: URL(fileURLWithPath: "/Users/x")).map(\.path)
        #expect(paths.contains("/Users/x/Library/Caches/dev.quantizor.directa.app"))
        #expect(paths.contains("/Users/x/Library/Caches/dev.quantizor.ddirecta"))
        #expect(paths.contains("/Users/x/Library/Caches/ddirecta"))
        #expect(paths.contains("/Users/x/Library/HTTPStorages/dev.quantizor.ddirecta"))
        #expect(paths.contains("/Users/x/Library/HTTPStorages/ddirecta"))
        #expect(paths.contains("/Users/x/Library/Preferences/dev.quantizor.directa.app.plist"))
        #expect(
            paths.contains(
                "/Users/x/Library/Saved Application State/dev.quantizor.directa.app.savedState"))
    }

    @Test func atomicWriteAndDefensiveLoad() throws {
        let dir = try TemporaryTree.path(named: "atomic")
        let file = dir.appending(path: "state.json")
        struct Payload: Codable, Equatable {
            var value: Int
        }
        try AtomicFile.write(try JSONCoding.encoder().encode(Payload(value: 7)), to: file)
        #expect(AtomicFile.loadDefensively(Payload.self, from: file) == Payload(value: 7))
        /** Corruption quarantines instead of throwing, and the original is moved aside. */
        try Data("not json".utf8).write(to: file)
        #expect(AtomicFile.loadDefensively(Payload.self, from: file) == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        let quarantined = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.contains(".corrupt-") }
        #expect(quarantined.count == 1)
    }

    /** Two writers inside one process must both succeed: a pid-only temp name
        made them rename the same temp file out from under each other, which is
        how the app lost agent.path when launch registration and the recovery
        poll wrote it at the same moment. */
    @Test func concurrentWritesToOneFileAllSucceed() async throws {
        let dir = try TemporaryTree.path(named: "concurrent-writes")
        let file = dir.appending(path: "agent.path")
        let payloads = (0..<8).map { "payload-\($0)" }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for payload in payloads {
                group.addTask {
                    try AtomicFile.write(Data(payload.utf8), to: file)
                }
            }
            try await group.waitForAll()
        }
        let written = try String(decoding: Data(contentsOf: file), as: UTF8.self)
        #expect(payloads.contains(written))
        /** No temp files survive a clean run. */
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.hasPrefix(".agent.path.tmp-") }
        #expect(leftovers.isEmpty)
    }

    /** A rename that fails (here, a destination `chflags`'d immutable, which
        macOS refuses to replace) must not leave the temp file behind: nothing
        else ever names it, so a leftover here sits in the state directory
        forever, the same class of leak `sweepStaleTemps` exists to clean up
        for an earlier crash rather than a failed replace. */
    @Test func failedReplaceLeavesNoTempBehind() throws {
        let dir = try TemporaryTree.directory(named: "immutable")
        let file = dir.appending(path: "state.json")
        try Data("{}".utf8).write(to: file)
        #expect(chflags(file.path, UInt32(UF_IMMUTABLE)) == 0)
        #expect(throws: (any Error).self) {
            try AtomicFile.write(Data("{\"value\":1}".utf8), to: file)
        }
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.contains(".tmp-") }
        #expect(leftovers.isEmpty)
    }

    /** The boot-time sweep removes a temp whose writer already died and leaves
        alone one whose writer (this test process) is still running: the same
        distinction that keeps the sweep from ever touching a concurrent
        `write` mid-flight under a live daemon. */
    @Test func sweepRemovesADeadPidTempAndKeepsALivePidTemp() async throws {
        let dir = try TemporaryTree.directory(named: "sweep")

        let deadProcess = try await TestProcess.run("/usr/bin/true", [])
        let deadTemp = dir.appending(
            path: ".registry.json.tmp-\(deadProcess.pid)-\(UUID().uuidString)")
        let liveTemp = dir.appending(path: ".registry.json.tmp-\(getpid())-\(UUID().uuidString)")
        try Data().write(to: deadTemp)
        try Data().write(to: liveTemp)

        AtomicFile.sweepStaleTemps(in: dir) { pid in
            guard let narrow = pid_t(exactly: pid) else { return false }
            return kill(narrow, 0) == 0
        }

        #expect(!FileManager.default.fileExists(atPath: deadTemp.path))
        #expect(FileManager.default.fileExists(atPath: liveTemp.path))
    }

    /** `tempFilePid` is the seam `sweepStaleTemps` trusts to tell a `write`
        temp from anything else in the state directory; a bare `.corrupt-`
        quarantine file or an unrelated dotfile must never parse as one. */
    @Test func tempFilePidParsesOnlyTheWriteGeneratedShape() {
        #expect(AtomicFile.tempFilePid(".registry.json.tmp-4242-\(UUID().uuidString)") == 4242)
        #expect(
            AtomicFile.tempFilePid(AtomicFile.tempName(for: URL(fileURLWithPath: "/d/registry.json")))
                == Int(getpid()))
        #expect(AtomicFile.tempFilePid("registry.json") == nil)
        #expect(AtomicFile.tempFilePid("registry.json.corrupt-2025-07-18T19-46-40.000Z") == nil)
        #expect(AtomicFile.tempFilePid(".registry.json.tmp-not-a-pid-abc") == nil)
    }
}

@Suite struct BudgetWireTests {
    private static let t0 = Date(timeIntervalSince1970: 1_752_868_000.000)

    private static let lease = BudgetLeaseInfo(
        chargeMb: 6_000,
        checkout: "/Users/me/code/app",
        kind: "test",
        label: "pnpm test",
        lane: .default,
        leaseId: "lease-1",
        peakMb: 5_200,
        pid: 4_242,
        startedAt: t0,
        warming: false)

    private static let leaseJson =
        #"{"chargeMb":6000,"checkout":"/Users/me/code/app","kind":"test","label":"pnpm test","lane":"default","leaseId":"lease-1","peakMb":5200,"pid":4242,"startedAt":"2025-07-18T19:46:40.000Z","warming":false}"#

    private static let waiter = BudgetWaiterInfo(
        checkout: "/Users/me/code/app",
        kind: "build",
        label: "pnpm build",
        lane: .default,
        pid: 4_343,
        queuedAt: t0,
        stopped: true,
        waiterId: "w-1")

    private static let waiterJson =
        #"{"checkout":"/Users/me/code/app","kind":"build","label":"pnpm build","lane":"default","pid":4343,"queuedAt":"2025-07-18T19:46:40.000Z","stopped":true,"waiterId":"w-1"}"#

    private static func encoded<Value: Encodable>(_ value: Value) throws -> String {
        String(decoding: try JSONCoding.encoder().encode(value), as: UTF8.self)
    }

    private static func decoded<Value: Decodable>(_ type: Value.Type, from json: String) throws -> Value {
        try JSONCoding.decoder().decode(type, from: Data(json.utf8))
    }

    @Test func anAcquireEncodesItsLaneAndRoundTrips() throws {
        let acquire = BudgetAcquireParams(
            checkout: "/Users/me/code/app",
            kind: "test",
            label: "pnpm test",
            pid: 4_242)
        let json = try Self.encoded(acquire)
        #expect(
            json
                == #"{"checkout":"/Users/me/code/app","kind":"test","label":"pnpm test","lane":"default","pid":4242}"#
        )
        #expect(try Self.decoded(BudgetAcquireParams.self, from: json) == acquire)
    }

    @Test func anAcquiresHolderPidSortsBetweenCheckoutAndKind() throws {
        let acquire = BudgetAcquireParams(
            checkout: "/Users/me/code/app",
            holderPid: 9_876,
            kind: "test",
            label: "quick",
            lane: .fast,
            pid: 4_242)
        let json = try Self.encoded(acquire)
        #expect(
            json
                == #"{"checkout":"/Users/me/code/app","holderPid":9876,"kind":"test","label":"quick","lane":"fast","pid":4242}"#
        )
        #expect(try Self.decoded(BudgetAcquireParams.self, from: json) == acquire)
    }

    @Test func anAcquireReadsItsLaneAndRunsAnOlderClientsInTheDefaultLane() throws {
        #expect(
            try Self.decoded(
                BudgetAcquireParams.self, from: #"{"checkout":"/c","kind":"build","label":"b","lane":"idle","pid":7}"#)
                == BudgetAcquireParams(checkout: "/c", kind: "build", label: "b", lane: .idle, pid: 7))
        let olderClientJson =
            #"{"checkout":"/c","kind":"test","label":"x","memoryMb":6000,"pid":4242,"priority":"fast","scale":{"extraMb":1200,"maxWorkers":6,"minWorkers":2}}"#
        #expect(
            try Self.decoded(BudgetAcquireParams.self, from: olderClientJson)
                == BudgetAcquireParams(checkout: "/c", kind: "test", label: "x", pid: 4_242))
        #expect(throws: DecodingError.self) {
            try Self.decoded(
                BudgetAcquireParams.self, from: #"{"checkout":"/c","kind":"test","label":"x","lane":"turbo","pid":4242}"#
            )
        }
    }

    @Test func anAcquireResultEncodesItsLaneAndAnyJoinedAncestor() throws {
        #expect(
            try Self.encoded(BudgetAcquireResult(lane: .fast, leaseId: "lease-1"))
                == #"{"lane":"fast","leaseId":"lease-1"}"#)
        let joined = BudgetAcquireResult(joinedAncestorPid: 77, lane: .default, leaseId: "lease-2")
        let joinedJson = try Self.encoded(joined)
        #expect(joinedJson == #"{"joinedAncestorPid":77,"lane":"default","leaseId":"lease-2"}"#)
        #expect(try Self.decoded(BudgetAcquireResult.self, from: joinedJson) == joined)
    }

    @Test func everyWaitReasonEncodesItsReadingsAndRoundTrips() throws {
        let reasons: [(BudgetWaitReason, String)] = [
            (
                BudgetWaitReason(pressureLevel: 4, reason: .critical, swapMbPerSecond: 180.5),
                #"{"pressureLevel":4,"reason":"critical","swapMbPerSecond":180.5}"#
            ),
            (BudgetWaitReason(freeDiskMb: 9_216, reason: .diskLow), #"{"freeDiskMb":9216,"reason":"disk-low"}"#),
            (BudgetWaitReason(reason: .room, roomMb: 952), #"{"reason":"room","roomMb":952}"#),
            (
                BudgetWaitReason(reason: .swapping, swapMbPerSecond: 35.5),
                #"{"reason":"swapping","swapMbPerSecond":35.5}"#
            ),
            (
                BudgetWaitReason(cpuIdlePercent: 12.5, reason: .cpuBusy),
                #"{"cpuIdlePercent":12.5,"reason":"cpu-busy"}"#
            ),
            (BudgetWaitReason(reason: .turn), #"{"reason":"turn"}"#),
        ]
        for (reason, json) in reasons {
            #expect(try Self.encoded(reason) == json)
            #expect(try Self.decoded(BudgetWaitReason.self, from: json) == reason)
        }
    }

    @Test func aLeaseEncodesItsChargeAndWhetherItIsStillWarming() throws {
        #expect(try Self.encoded(Self.lease) == Self.leaseJson)

        let warmingLease = BudgetLeaseInfo(
            chargeMb: 2_048, checkout: "/c", kind: "lint", label: "l", lane: .fast, leaseId: "l2", pid: 9,
            startedAt: Self.t0, warming: true)
        #expect(
            try Self.encoded(warmingLease)
                == #"{"chargeMb":2048,"checkout":"/c","kind":"lint","label":"l","lane":"fast","leaseId":"l2","pid":9,"startedAt":"2025-07-18T19:46:40.000Z","warming":true}"#
        )
    }

    @Test func aWaiterEncodesItsLaneAndWhetherItIsTheStoppedHead() throws {
        #expect(try Self.encoded(Self.waiter) == Self.waiterJson)
    }

    @Test func aWaitingEventEncodesItsHeadLeasesAndReason() throws {
        let waiting = BudgetWaitingEvent(
            head: Self.waiter,
            lane: .idle,
            leases: [Self.lease],
            now: Self.t0.addingTimeInterval(30),
            registeredCheckout: true,
            why: BudgetWaitReason(cpuIdlePercent: 12.5, reason: .cpuBusy))
        let waitingJson = try Self.encoded(waiting)
        #expect(
            waitingJson
                == #"{"head":\#(Self.waiterJson),"lane":"idle","leases":[\#(Self.leaseJson)],"now":"2025-07-18T19:47:10.000Z","registeredCheckout":true,"why":{"cpuIdlePercent":12.5,"reason":"cpu-busy"}}"#
        )
        #expect(try Self.decoded(BudgetWaitingEvent.self, from: waitingJson) == waiting)
    }

    @Test func aStatusEncodesEveryReadingAndOmitsTheOnesTheDaemonCouldNotTake() throws {
        let status = BudgetStatusResult(
            cpuIdlePercent: 62.5,
            cpuSpare: true,
            critical: false,
            devServerMb: 1_576,
            freeDiskMb: 85_000,
            governedMb: 7_576,
            headroomMb: 9_000,
            leases: [Self.lease],
            occupiedMb: 21_000,
            pendingMb: 800,
            physicalMb: 32_768,
            pressureLevel: 2,
            queue: [Self.waiter],
            roomMb: 9_000,
            sampledAt: Self.t0,
            sharePercent: 75,
            swapMbPerSecond: 3.5,
            swapping: false,
            thresholdMb: 24_576)
        let statusJson = try Self.encoded(status)
        #expect(
            statusJson
                == #"{"cpuIdlePercent":62.5,"cpuSpare":true,"critical":false,"devServerMb":1576,"freeDiskMb":85000,"governedMb":7576,"headroomMb":9000,"leases":[\#(Self.leaseJson)],"occupiedMb":21000,"pendingMb":800,"physicalMb":32768,"pressureLevel":2,"queue":[\#(Self.waiterJson)],"roomMb":9000,"sampledAt":"2025-07-18T19:46:40.000Z","sharePercent":75,"swapMbPerSecond":3.5,"swapping":false,"thresholdMb":24576}"#
        )
        #expect(try Self.decoded(BudgetStatusResult.self, from: statusJson) == status)

        let bareStatus = BudgetStatusResult(
            cpuSpare: true,
            critical: false,
            devServerMb: 0,
            governedMb: 0,
            leases: [],
            pendingMb: 0,
            physicalMb: 32_768,
            queue: [],
            roomMb: 24_576,
            sampledAt: Self.t0,
            sharePercent: 75,
            swapping: false,
            thresholdMb: 24_576)
        #expect(
            try Self.encoded(bareStatus)
                == #"{"cpuSpare":true,"critical":false,"devServerMb":0,"governedMb":0,"leases":[],"pendingMb":0,"physicalMb":32768,"queue":[],"roomMb":24576,"sampledAt":"2025-07-18T19:46:40.000Z","sharePercent":75,"swapping":false,"thresholdMb":24576}"#
        )
    }

    @Test func aConfigureRequestAlsoSendsTheShareUnderTheKeyAnOlderDaemonReads() throws {
        #expect(
            try Self.encoded(BudgetConfigureParams(sharePercent: 60))
                == #"{"sharePercent":60,"usablePercent":60}"#)
        #expect(try Self.encoded(BudgetConfigureParams()) == "{}")
    }

    @Test func aConfigureRequestReadsTheShareFromEitherKeyOrNone() throws {
        #expect(
            try Self.decoded(BudgetConfigureParams.self, from: #"{"usablePercent":55}"#)
                == BudgetConfigureParams(sharePercent: 55))
        #expect(
            try Self.decoded(BudgetConfigureParams.self, from: #"{"sharePercent":60,"usablePercent":60}"#)
                == BudgetConfigureParams(sharePercent: 60))
        #expect(try Self.decoded(BudgetConfigureParams.self, from: "{}") == BudgetConfigureParams())
    }

    @Test(arguments: [Int(Int32.min), -1, 0, Int(Int32.max) + 1])
    func anAcquireWhosePidIsOutOfRangeIsRefused(pid: Int) {
        #expect(
            BudgetAcquireParams(checkout: "/tmp", kind: "test", label: "x", pid: pid).refusal()
                == WireError(code: .usage, message: "pid must be between 1 and \(Int32.max), got \(pid)"))
    }

    @Test(arguments: [1, 10, Int(Int32.max)])
    func anAcquireWhosePidIsInRangeIsAccepted(pid: Int) {
        #expect(BudgetAcquireParams(checkout: "/tmp", kind: "test", label: "x", pid: pid).refusal() == nil)
    }

    @Test(arguments: [Int(Int32.min), -1, 0, 1, Int(Int32.max) + 1])
    func anAcquireWhoseHolderPidIsOutOfRangeIsRefused(holderPid: Int) {
        #expect(
            BudgetAcquireParams(checkout: "/tmp", holderPid: holderPid, kind: "test", label: "x", pid: 10).refusal()
                == WireError(
                    code: .usage,
                    message:
                        "holderPid must be between 2 and \(Int32.max) (pid 1 is launchd, which never exits), got \(holderPid)"
                ))
    }

    @Test(arguments: [2, Int(Int32.max)])
    func anAcquireWhoseHolderPidIsInRangeIsAccepted(holderPid: Int) {
        #expect(
            BudgetAcquireParams(checkout: "/tmp", holderPid: holderPid, kind: "test", label: "x", pid: 10).refusal()
                == nil)
    }

    @Test func anAcquireNeedsAKindAndALabelWithSomethingInThem() {
        #expect(
            BudgetAcquireParams(checkout: "/tmp", kind: "   ", label: "x", pid: 10).refusal()
                == WireError(code: .usage, message: "kind must not be empty"))
        #expect(
            BudgetAcquireParams(checkout: "/tmp", kind: "test", label: "\n", pid: 10).refusal()
                == WireError(code: .usage, message: "label must not be empty"))
        #expect(BudgetAcquireParams(checkout: "/tmp", kind: "test", label: "x", pid: 10).refusal() == nil)
    }

    @Test(arguments: byteLimitCases)
    func anAcquiresTextFieldsAreCappedInBytesNotCharacters(limitCase: ByteLimitCase) {
        let refusal = BudgetAcquireParams(
            checkout: limitCase.checkout, kind: limitCase.kind, label: limitCase.label, pid: 10
        ).refusal()
        #expect(refusal == limitCase.refusalMessage.map { WireError(code: .usage, message: $0) })
    }

    @Test func theByteCapCasesWithMultipleBytesPerCharacterReallyDiffer() {
        #expect(ByteLimitCase.decomposed.count == 200)
        #expect(ByteLimitCase.combiningMarks.count == 1)
    }

    @Test(arguments: [10, 95])
    func aConfigureRequestWithinTheShareRangeIsAccepted(sharePercent: Int) {
        #expect(BudgetConfigureParams(sharePercent: sharePercent).refusal() == nil)
        #expect(BudgetConfigureParams(sharePercent: nil).refusal() == nil)
    }

    @Test(arguments: [5, 96])
    func aConfigureRequestOutsideTheShareRangeIsRefusedWithTheDefaultAsTheHint(sharePercent: Int) {
        #expect(
            BudgetConfigureParams(sharePercent: sharePercent).refusal()
                == WireError(
                    code: .usage,
                    hint: "run: directa budget set --percent 75",
                    message: "sharePercent must be between 10 and 95, got \(sharePercent)"))
    }

    @Test func onlyTheDaemonsReadTimeoutErrorReadsAsATimeout() {
        #expect(WireError(code: .daemonUnreachable, message: WireError.readTimeoutMessage).isReadTimeout)
        #expect(!WireError(code: .daemonUnreachable, message: "daemon closed the connection").isReadTimeout)
    }
}

struct ByteLimitCase: CustomTestStringConvertible, Sendable {
    static let decomposed = String(repeating: "e\u{0301}", count: 200)
    static let combiningMarks = "e" + String(repeating: "\u{0301}", count: 1_000)

    let checkout: String
    let kind: String
    let label: String
    let name: String
    let refusalMessage: String?

    var testDescription: String { name }

    init(
        checkout: String = "/tmp", kind: String = "test", label: String = "x", name: String,
        refusalMessage: String? = nil
    ) {
        self.checkout = checkout
        self.kind = kind
        self.label = label
        self.name = name
        self.refusalMessage = refusalMessage
    }
}

let byteLimitCases = [
    ByteLimitCase(
        kind: String(repeating: "k", count: 256), label: String(repeating: "k", count: 256),
        name: "kind and label at the limit"),
    ByteLimitCase(
        kind: String(repeating: "k", count: 257), name: "kind one byte over",
        refusalMessage: "kind must be at most 256 bytes, got 257"),
    ByteLimitCase(
        label: String(repeating: "k", count: 257), name: "label one byte over",
        refusalMessage: "label must be at most 256 bytes, got 257"),
    ByteLimitCase(
        kind: String(repeating: " ", count: 300), name: "blank kind over the limit",
        refusalMessage: "kind must be at most 256 bytes, got 300"),
    ByteLimitCase(label: String(repeating: "é", count: 128), name: "two-byte label at the limit"),
    ByteLimitCase(
        label: String(repeating: "é", count: 128) + "e", name: "two-byte label one byte over",
        refusalMessage: "label must be at most 256 bytes, got 257"),
    ByteLimitCase(
        label: ByteLimitCase.decomposed, name: "200 characters in 600 bytes",
        refusalMessage: "label must be at most 256 bytes, got 600"),
    ByteLimitCase(
        label: ByteLimitCase.combiningMarks, name: "one character in 2001 bytes",
        refusalMessage: "label must be at most 256 bytes, got 2001"),
    ByteLimitCase(checkout: "/" + String(repeating: "p", count: 1_023), name: "checkout at the limit"),
    ByteLimitCase(
        checkout: "/" + String(repeating: "p", count: 1_024), name: "checkout one byte over",
        refusalMessage: "checkout must be at most 1024 bytes, got 1025"),
    ByteLimitCase(
        checkout: "/" + String(repeating: "é", count: 512), name: "two-byte checkout over the limit",
        refusalMessage: "checkout must be at most 1024 bytes, got 1025"),
]
