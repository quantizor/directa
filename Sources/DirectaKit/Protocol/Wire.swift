import Foundation

/** Central JSON coding: deterministic key order (golden tests depend on it) and
    ISO-8601 timestamps with milliseconds everywhere on the wire and in files. */
public enum JSONCoding {
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { d in
            let container = try d.singleValueContainer()
            let raw = try container.decode(String.self)
            guard let date = parseISO8601(raw) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "unparseable ISO-8601 date: \(raw)")
            }
            return date
        }
        return decoder
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, e in
            var container = e.singleValueContainer()
            try container.encode(formatISO8601(date))
        }
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /** For on-disk config only, never a wire frame. The no-interior-newlines
        rule protects NDJSON line framing, and devservers.json is a file a person
        reads, edits, and diffs, so it gets the same deterministic sorted keys
        with indentation. */
    public static func fileEncoder() -> JSONEncoder {
        let encoder = encoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    public static func formatISO8601(_ date: Date) -> String {
        /** The fractional digits come from the ms integer directly:
            ISO8601FormatStyle TRUNCATES fractional seconds, so formatting
            Double(ms)/1000 (which can sit a hair below the true ms) would emit
            ms-1 and break round-trip equality. */
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        /** Floored, not truncated. Swift's `/` and `%` round toward zero, so a
            pre-1970 date took the second that is too late and a remainder that
            is negative, emitting `.-500Z`, which nothing can parse back. Every
            date directa formats today is `Date()` or a parse of its own output,
            so this is not reachable; a formatter that can emit text its own
            parser rejects is worth closing anyway. Identical output for every
            non-negative value, which is what the round-trip goldens pin. */
        let seconds = Int64((Double(ms) / 1000).rounded(.down))
        let millis = Int(ms - seconds * 1000)
        let base = iso8601Plain.format(Date(timeIntervalSince1970: Double(seconds)))
        return base.replacing("Z", with: String(format: ".%03dZ", millis))
    }

    /** The wire and file format carry millisecond precision, and Date equality
        across a store/parse round trip only holds if every path derives its
        Double from the same millisecond integer. canonicalMs is that fixpoint:
        format canonicalizes before emitting, parse canonicalizes after reading,
        so Date -> string -> Date is bit-identical. */
    public static func canonicalMs(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }

    public static func parseISO8601(_ string: String) -> Date? {
        let parsed = (try? iso8601Fractional.parse(string)) ?? (try? iso8601Plain.parse(string))
        return parsed.map(canonicalMs)
    }

    /** FormatStyle values are Sendable structs, unlike ISO8601DateFormatter.
        The fractional style exists for parsing only; see formatISO8601. */
    private static let iso8601Fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let iso8601Plain = Date.ISO8601FormatStyle()
}

/** Stable machine-readable failure codes agents branch on. Append-only. */
public enum WireErrorCode: String, Codable, Sendable {
    case alreadyExists = "already-exists"
    case configInvalid = "config-invalid"
    /** The daemon is up and accepting but has not finished bringing supervised
        servers back, so it declines work rather than acting on half-restored
        state. Distinct from `daemon-unreachable`, which means nothing answered:
        a client must retry this one and must not start a second daemon. */
    case daemonStarting = "daemon-starting"
    case daemonUnreachable = "daemon-unreachable"
    case internalError = "internal-error"
    case notFound = "not-found"
    case notTrusted = "not-trusted"
    case portDrift = "port-drift"
    case portHeld = "port-held"
    /** `project.forget` refuses a project whose checkout still exists: acting
        on it would drop trust and delete logs for a project that is still
        live, not merely stale. */
    case projectStillExists = "project-still-exists"
    /** A request line grew past the daemon's pending-request cap with no
        newline yet seen, so the connection was closed before any frame on it
        could be decoded. */
    case requestTooLarge = "request-too-large"
    case resourceLocked = "resource-locked"
    case resourceMutated = "resource-mutated"
    case spawnFailed = "spawn-failed"
    case usage
    case versionMismatch = "version-mismatch"
}

/** Wire and CLI error shape; `hint` is the literal remediation command when one exists. */
public struct WireError: Codable, Equatable, Error, Sendable {
    public var code: WireErrorCode
    public var hint: String?
    public var message: String

    public init(code: WireErrorCode, hint: String? = nil, message: String) {
        self.code = code
        self.hint = hint
        self.message = message
    }

    /** The exact `usage` message `Router.handle` writes when `head.method`
        names no case this build's `WireMethod` recognizes: a CLI talking to a
        daemon built before a method existed, or the reverse. Shared by the
        writer and any reader that wants to tell that specific refusal apart
        from every other `usage` failure (a daemon needing a restart to learn
        a new method, rather than a malformed request) without guessing at a
        substring. */
    public static func unknownMethodMessage(_ rawMethod: String) -> String {
        "unknown method \(rawMethod)"
    }

    /** True when this is a daemon's refusal of `method` as a method it does
        not know: a daemon older than this client, which a restart updates. */
    public func isUnknownMethod(_ method: WireMethod) -> Bool {
        code == .usage && message == Self.unknownMethodMessage(method.rawValue)
    }

    /** Exact message `DaemonClient` emits when a socket read hits `SO_RCVTIMEO`
        (`EAGAIN`/`EWOULDBLOCK`), so callers can tell a wedged-daemon timeout
        apart from a peer EOF (daemon restart) without substring guessing. */
    public static let readTimeoutMessage = "the daemon did not answer in time; it may be wedged"

    public var isReadTimeout: Bool {
        code == .daemonUnreachable && message == Self.readTimeoutMessage
    }
}

/** Without this, `localizedDescription` renders a WireError as "The operation
    couldn't be completed. (DirectaKit.WireError error 1.)", which is what the
    menu bar logged, and showed in the popover, for a failed agent register. It
    names nothing wrong, nowhere it happened, and nothing to do about it, while
    the message and the remediation hint sat unread on the value itself. Every
    caller that reaches for `localizedDescription` now gets those instead. */
extension WireError: LocalizedError {
    public var errorDescription: String? {
        guard let hint else { return message }
        return "\(message) (\(hint))"
    }
}

/** A typed request frame. `params` is method-specific; the daemon sniffs
    `{id, method}` first, then re-decodes the full typed frame. */
public struct WireRequest<Params: Codable & Sendable>: Codable, Sendable {
    public var id: String
    public var method: String
    public var params: Params

    public init(id: String, method: String, params: Params) {
        self.id = id
        self.method = method
        self.params = params
    }
}

/** Minimal envelope used to sniff a frame before typed decoding. */
public struct WireRequestHead: Codable, Sendable {
    public var id: String
    public var method: String
}

public struct WireResponse<Result: Codable & Sendable>: Codable, Sendable {
    public var error: WireError?
    public var id: String
    public var ok: Bool
    public var result: Result?

    public init(error: WireError? = nil, id: String, ok: Bool, result: Result? = nil) {
        self.error = error
        self.id = id
        self.ok = ok
        self.result = result
    }
}

public struct WireResponseHead: Codable, Sendable {
    public var error: WireError?
    public var id: String
    public var ok: Bool
}

/** Server-push frame (hello, and later log/status/event streams). */
public struct WireEvent<Params: Codable & Sendable>: Codable, Sendable {
    public var event: String
    public var params: Params

    public init(event: String, params: Params) {
        self.event = event
        self.params = params
    }
}

public struct WireEventHead: Codable, Sendable {
    public var event: String
}

public struct HelloParams: Codable, Equatable, Sendable {
    public var daemonVersion: String
    public var proto: Int

    public init(daemonVersion: String, proto: Int) {
        self.daemonVersion = daemonVersion
        self.proto = proto
    }
}

/** Placeholder params/result for methods that need none. */
public struct WireEmpty: Codable, Equatable, Sendable {
    public init() {}
}

/** `daemon.shutdown`'s params. `handoff` true asks a daemon running as the
    background agent to exit without stopping its servers, so the next daemon
    adopts them; absent or false drains them first. A daemon that predates the
    field ignores it and drains, and a client that predates it sends `{}`,
    which decodes here as a drain. */
public struct ShutdownParams: Codable, Equatable, Sendable {
    public var handoff: Bool?

    public init(handoff: Bool? = nil) {
        self.handoff = handoff
    }
}

/** `server.awaitChange`'s params: the token the client last saw (absent on
    the first call) and how long to hold the request, which the daemon clamps. */
public struct AwaitChangeParams: Codable, Equatable, Sendable {
    public var after: String?
    public var timeoutSeconds: Double

    public init(after: String? = nil, timeoutSeconds: Double) {
        self.after = after
        self.timeoutSeconds = timeoutSeconds
    }
}

/** `server.awaitChange`'s result: whether status changed (or `after` was not
    the current token) and the token to send next. The token is opaque. */
public struct AwaitChangeResult: Codable, Equatable, Sendable {
    public var changed: Bool
    public var token: String

    public init(changed: Bool, token: String) {
        self.changed = changed
        self.token = token
    }
}

/** Method names; string-typed on the wire, enum-checked in code. */
public enum WireMethod: String, CaseIterable, Sendable {
    case budgetAcquire = "budget.acquire"
    case budgetConfigure = "budget.configure"
    case budgetRelease = "budget.release"
    case budgetStatus = "budget.status"
    case daemonInfo = "daemon.info"
    case daemonShutdown = "daemon.shutdown"
    case eventsQuery = "events.query"
    case groupDown = "group.down"
    case groupUp = "group.up"
    case lockAcquire = "lock.acquire"
    case lockRelease = "lock.release"
    case lockStatus = "lock.status"
    case logsMark = "logs.mark"
    case logsQuery = "logs.query"
    case logsRemoveOrphan = "logs.removeOrphan"
    case projectCheck = "project.check"
    case projectForget = "project.forget"
    case projectInitConfig = "project.initConfig"
    case projectTrust = "project.trust"
    case projectWriteConfig = "project.writeConfig"
    case serverAwaitChange = "server.awaitChange"
    case serverEnsure = "server.ensure"
    case serverRegister = "server.register"
    case serverRestart = "server.restart"
    case serverStart = "server.start"
    case serverStatus = "server.status"
    case serverStop = "server.stop"
    case serverUnregister = "server.unregister"
    case serverWait = "server.wait"
    case serverWhy = "server.why"
}

// MARK: - Method payloads

/** A wire request payload scoped to one project directory. The daemon's decode
    seam canonicalizes `project` once on entry so no project-scoped handler can
    forget to normalize symlinks or trailing slashes. */
public protocol ProjectScoped {
    var project: String { get set }
}

public struct ServerTargetParams: Codable, Equatable, ProjectScoped, Sendable {
    public var name: String
    public var port: Int?
    public var project: String

    public init(name: String, port: Int? = nil, project: String) {
        self.name = name
        self.port = port
        self.project = project
    }
}

public struct ProjectParams: Codable, Equatable, ProjectScoped, Sendable {
    public var name: String?
    public var project: String

    public init(name: String? = nil, project: String) {
        self.name = name
        self.project = project
    }
}

public struct RegisterParams: Codable, Equatable, ProjectScoped, Sendable {
    public var project: String
    public var spec: ServerSpec

    public init(project: String, spec: ServerSpec) {
        self.project = project
        self.spec = spec
    }
}

public struct EnsureParams: Codable, Equatable, ProjectScoped, Sendable {
    public var name: String
    /** One-shot port override for this ensure/start; flows through effectivePort. */
    public var port: Int?
    public var project: String
    public var timeoutSeconds: Double

    public init(name: String, port: Int? = nil, project: String, timeoutSeconds: Double) {
        self.name = name
        self.port = port
        self.project = project
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct WaitParams: Codable, Equatable, ProjectScoped, Sendable {
    public var condition: WaitCondition
    public var name: String
    public var project: String
    public var timeoutSeconds: Double

    public init(condition: WaitCondition, name: String, project: String, timeoutSeconds: Double) {
        self.condition = condition
        self.name = name
        self.project = project
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct ServerResult: Codable, Equatable, Sendable {
    public var server: ServerStatus

    public init(server: ServerStatus) {
        self.server = server
    }
}

public struct ServerListResult: Codable, Equatable, Sendable {
    public var servers: [ServerStatus]
    /** Whether the scoped project's committed config is trusted; absent for
        machine-wide queries. The hook only advertises trusted projects. */
    public var trusted: Bool?

    public init(servers: [ServerStatus], trusted: Bool? = nil) {
        self.servers = servers
        self.trusted = trusted
    }
}

/** A stop and a re-ensure as one daemon-side transition. Doing it from a client
    leaves a window where another session's ensure lands between the two, and a
    refusal (a held resource, a broken config) arrives after the server is
    already down. `names` nil restarts every server in the project. */
public struct RestartParams: Codable, Equatable, ProjectScoped, Sendable {
    public var names: [String]?
    /** One-shot port override, same pipeline as ensure and start. */
    public var port: Int?
    public var project: String
    public var timeoutSeconds: Double

    public init(
        names: [String]? = nil, port: Int? = nil, project: String, timeoutSeconds: Double = 60
    ) {
        self.names = names
        self.port = port
        self.project = project
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct GroupParams: Codable, Equatable, ProjectScoped, Sendable {
    public var only: [String]?
    /** One-shot port override applied to each server this up starts. */
    public var port: Int?
    public var project: String
    public var timeoutSeconds: Double

    public init(
        only: [String]? = nil, port: Int? = nil, project: String, timeoutSeconds: Double = 60
    ) {
        self.only = only
        self.port = port
        self.project = project
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct GroupResult: Codable, Equatable, Sendable {
    public var results: [EnsureResult]

    public init(results: [EnsureResult]) {
        self.results = results
    }
}

public struct LockParams: Codable, Equatable, ProjectScoped, Sendable {
    /** The lock auto-releases when this pid dies (a crashed harness never
        wedges the resource). */
    public var holderPid: Int
    /** When false (the default), acquire the mutex without stopping servers that
        declare the resource; when true, stop them for the hold and resume on
        release. Optional so older clients keep decoding. */
    public var pause: Bool?
    public var project: String
    public var resource: String
    /** Per-server health wait used when this hold ends (release or orphan
        cleanup). Optional so older clients keep decoding. */
    public var resumeTimeoutSeconds: Double?

    public init(
        holderPid: Int,
        pause: Bool? = nil,
        project: String,
        resource: String,
        resumeTimeoutSeconds: Double? = nil
    ) {
        self.holderPid = holderPid
        self.pause = pause
        self.project = project
        self.resource = resource
        self.resumeTimeoutSeconds = resumeTimeoutSeconds
    }
}

/** In-memory and on-disk lock record. `paused` is who the daemon stopped for
    this hold so a crash mid-lock can resume them when the holder is gone. */
public struct LockHolder: Codable, Equatable, Sendable {
    /** Declaring servers this hold left running (the default). Absent when
        `--pause` stopped them, and on files written before this field existed. */
    public var live: [String]?
    /** Whether this hold paused declarers. An empty `paused` is ambiguous on its
        own: nothing was running, or nothing was asked to stop. */
    public var pause: Bool?
    public var paused: [String]
    public var pid: Int
    public var resumeTimeoutSeconds: Double?
    public var since: Date

    public init(
        live: [String]? = nil, pause: Bool? = nil, paused: [String] = [], pid: Int,
        resumeTimeoutSeconds: Double? = nil, since: Date
    ) {
        self.live = live
        self.pause = pause
        self.paused = paused
        self.pid = pid
        self.resumeTimeoutSeconds = resumeTimeoutSeconds
        self.since = since
    }
}

public struct LockStatusParams: Codable, Equatable, ProjectScoped, Sendable {
    public var project: String
    public var resource: String

    public init(project: String, resource: String) {
        self.project = project
        self.resource = resource
    }
}

/** Who, if anyone, holds a resource right now. Read-only: a contended acquire
    asks once so the waiting run can name the holder instead of looking hung,
    which is what stops someone killing the run that is making progress. */
public struct LockStatusResult: Codable, Equatable, Sendable {
    public var holder: LockHolder?

    public init(holder: LockHolder? = nil) {
        self.holder = holder
    }
}

/** Result of lock.acquire / lock.release: which servers were paused or resumed. */
public struct LockResult: Codable, Equatable, Sendable {
    /** Declaring servers this hold left running (the default). */
    public var live: [String]?
    public var paused: [String]
    /** Absolute path to the resource's declared state, when a declarer names
        one. The daemon resolves it because it already holds the merged view;
        a second resolution in the CLI could disagree with the pause loop's. */
    public var statePath: String?

    public init(live: [String]? = nil, paused: [String] = [], statePath: String? = nil) {
        self.live = live
        self.paused = paused
        self.statePath = statePath
    }
}

/** Persisted resource locks (`locks.json`). Optional on load so a missing or
    pre-feature file is just empty. */
public struct LocksFile: Codable, Sendable {
    public var locks: [String: LockHolder]

    public init(locks: [String: LockHolder] = [:]) {
        self.locks = locks
    }
}

public struct ProjectOnlyParams: Codable, Equatable, ProjectScoped, Sendable {
    public var project: String

    public init(project: String) {
        self.project = project
    }
}

/** `project.forget`'s result: the ad hoc and persisted server names the daemon
    dropped along with the project row, trust, and log directory. Empty for a
    trusted project that carried no ad hoc or previously-run server. */
public struct ProjectForgetResult: Codable, Equatable, Sendable {
    public var servers: [String]

    public init(servers: [String]) {
        self.servers = servers
    }
}

/** `logs.removeOrphan`'s params: the name of one directory directly inside
    the daemon's own logs dir, never a path, so a client cannot aim the
    removal anywhere else. */
public struct LogsRemoveOrphanParams: Codable, Equatable, Sendable {
    public var directory: String

    public init(directory: String) {
        self.directory = directory
    }
}

/** `logs.removeOrphan`'s result. On the wire, `{outcome, path, reason?,
    remedy?}`: `reason` is present when the directory was left in place
    (`refused`) or the removal failed (`failed`), `remedy` only for a refusal a
    person can act on, and never a deletion command. In memory each outcome
    carries exactly the fields it has, so a refusal or failure always has a
    reason; one decoded without a reason gets a generic one at this seam. */
public struct LogsRemoveOrphanResult: Codable, Equatable, Sendable {
    public enum Outcome: Equatable, Sendable {
        case failed(reason: String)
        case refused(reason: String, remedy: String?)
        case removed
    }

    private enum CodingKeys: String, CodingKey {
        case outcome
        case path
        case reason
        case remedy
    }

    private enum OutcomeName: String, Codable {
        case failed
        case refused
        case removed
    }

    public var outcome: Outcome
    /** The full path the daemon checked, inside its own logs dir. */
    public var path: String

    public init(outcome: Outcome, path: String) {
        self.outcome = outcome
        self.path = path
    }

    public init(path: URL, removal: OrphanProjectLogs.Removal) {
        switch removal {
        case .removed:
            self.init(outcome: .removed, path: path.path)
        case .refused(let refusal):
            self.init(outcome: .refused(reason: refusal.reason, remedy: refusal.remedy), path: path.path)
        case .failed(let message):
            self.init(outcome: .failed(reason: message), path: path.path)
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        path = try container.decode(String.self, forKey: .path)
        let reason = try container.decodeIfPresent(String.self, forKey: .reason)
        switch try container.decode(OutcomeName.self, forKey: .outcome) {
        case .failed:
            outcome = .failed(reason: reason ?? "the removal failed")
        case .refused:
            outcome = .refused(
                reason: reason ?? "the daemon refused",
                remedy: try container.decodeIfPresent(String.self, forKey: .remedy))
        case .removed:
            outcome = .removed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(path, forKey: .path)
        switch outcome {
        case .failed(let reason):
            try container.encode(OutcomeName.failed, forKey: .outcome)
            try container.encode(reason, forKey: .reason)
        case .refused(let reason, let remedy):
            try container.encode(OutcomeName.refused, forKey: .outcome)
            try container.encode(reason, forKey: .reason)
            try container.encodeIfPresent(remedy, forKey: .remedy)
        case .removed:
            try container.encode(OutcomeName.removed, forKey: .outcome)
        }
    }
}

public struct WriteConfigParams: Codable, Equatable, ProjectScoped, Sendable {
    /** hash8 of the bytes the editor loaded; the daemon rejects on mismatch so
        an IDE's concurrent save is never silently clobbered. Empty = file must
        not exist yet. */
    public var baselineHash: String
    public var content: String
    public var project: String

    public init(baselineHash: String, content: String, project: String) {
        self.baselineHash = baselineHash
        self.content = content
        self.project = project
    }
}

public struct CheckResult: Codable, Equatable, Sendable {
    /** The host a start from this directory would actually use, when it differs
        from `host`. Produced for a `directa.local.json` overlay; a linked
        worktree is deliberately absent, because the declared host is used
        unchanged there so any origin the app itself pins (an auth callback, a
        CORS allow list, an API key referrer) keeps working. Omitted when it
        matches. */
    public var effectiveHost: String?
    public var effectiveHostReason: EffectiveHostReason?
    public var errors: [String]
    /** The host the file declares. */
    public var host: String?
    /** One entry per server whose effective host differs from the project's. */
    public var serverHosts: [EffectiveHost]?
    public var servers: [String]
    public var warnings: [String]
    /** Sanitized checkout-directory name when this directory is a linked git
        worktree; nil for a main checkout. Display only: the declared host is
        used unchanged, and the worktree name surfaces here and in
        status.worktree instead. */
    public var worktree: String?

    public init(
        effectiveHost: String? = nil, effectiveHostReason: EffectiveHostReason? = nil,
        errors: [String] = [], host: String? = nil, serverHosts: [EffectiveHost]? = nil,
        servers: [String] = [], warnings: [String] = [], worktree: String? = nil
    ) {
        self.effectiveHost = effectiveHost
        self.effectiveHostReason = effectiveHostReason
        self.errors = errors
        self.host = host
        self.serverHosts = serverHosts
        self.servers = servers
        self.warnings = warnings
        self.worktree = worktree
    }
}

/** How an init writes against whatever is already on disk. */
public enum ConfigInitMode: String, Codable, Sendable {
    /** Refuse when devservers.json already exists. */
    case create
    /** Add or replace only the named servers; every other entry survives. */
    case merge
    /** Rewrite the whole file from the projection. */
    case replace
}

public struct InitConfigParams: Codable, Equatable, ProjectScoped, Sendable {
    /** Compute the content and return it without touching disk. */
    public var dryRun: Bool?
    /** Overwrite an existing file (replace) or an existing entry (merge). */
    public var force: Bool?
    /** Include the servers the daemon already knows for this project. Default
        true: recovering a lost file is why this method exists. */
    public var fromDaemon: Bool?
    public var host: String?
    public var mode: ConfigInitMode
    public var project: String
    /** Extra declarations from the caller, projected alongside the daemon's and
        winning on a name collision. */
    public var servers: [ServerSpec]?

    public init(
        dryRun: Bool? = nil, force: Bool? = nil, fromDaemon: Bool? = nil, host: String? = nil,
        mode: ConfigInitMode, project: String, servers: [ServerSpec]? = nil
    ) {
        self.dryRun = dryRun
        self.force = force
        self.fromDaemon = fromDaemon
        self.host = host
        self.mode = mode
        self.project = project
        self.servers = servers
    }
}

public struct InitConfigResult: Codable, Equatable, Sendable {
    public var check: CheckResult
    /** The exact bytes written, so a dry run and the goldens can assert them. */
    public var content: String
    /** Declared config the projection cannot recover from runtime state. */
    public var notRecovered: [String]?
    public var path: String
    public var written: Bool

    public init(
        check: CheckResult, content: String, notRecovered: [String]? = nil, path: String,
        written: Bool
    ) {
        self.check = check
        self.content = content
        self.notRecovered = notRecovered
        self.path = path
        self.written = written
    }
}

/** A position in a server's log family: every record before `at`, plus the
    first `count` records stamped exactly `at` (all streams, file order), lie
    behind it. Many records share one millisecond (a spool chunk is appended
    under one timestamp), so a timestamp alone cannot say where a reader
    stopped. */
public struct LogCursor: Codable, Equatable, Sendable {
    public var at: Date
    public var count: Int
    /** Where the newest record behind the cursor ends, carried once `count`
        is large enough that skipping that many records costs a real read:
        the daemon resumes there instead of counting through the
        millisecond again. Ignored, with `count` applying, when it no longer
        names such a record in the family. */
    public var position: LogFilePosition?

    public init(at: Date, count: Int, position: LogFilePosition? = nil) {
        self.at = at
        self.count = count
        self.position = position
    }

    /** The cursor of a family with no records yet: nothing lies behind it. */
    public static let origin = LogCursor(at: Date(timeIntervalSince1970: 0), count: 0)
}

/** A byte position in one file of a log family. `file` is the file's inode
    number, which a rotation's rename keeps, so the position survives the
    file moving from current.log to current.log.1. */
public struct LogFilePosition: Codable, Equatable, Sendable {
    public var file: UInt64
    public var offset: Int

    public init(file: UInt64, offset: Int) {
        self.file = file
        self.offset = offset
    }
}

/** A per-stream trim (`tailByStream`): nil leaves that stream untrimmed and
    0 excludes it. */
public struct LogStreamCounts: Codable, Equatable, Sendable {
    public var err: Int?
    public var mark: Int?
    public var out: Int?
    public var sys: Int?

    public init(err: Int? = nil, mark: Int? = nil, out: Int? = nil, sys: Int? = nil) {
        self.err = err
        self.mark = mark
        self.out = out
        self.sys = sys
    }

    public subscript(stream: LogStream) -> Int? {
        get {
            switch stream {
            case .err: err
            case .mark: mark
            case .out: out
            case .sys: sys
            }
        }
        set {
            switch stream {
            case .err: err = newValue
            case .mark: mark = newValue
            case .out: out = newValue
            case .sys: sys = newValue
            }
        }
    }
}

/** Records matched per stream, every stream counted. Encodes exactly as a
    `LogStreamCounts` with every field set. */
public struct LogStreamTotals: Codable, Equatable, Sendable {
    public var err: Int
    public var mark: Int
    public var out: Int
    public var sys: Int

    public init(err: Int = 0, mark: Int = 0, out: Int = 0, sys: Int = 0) {
        self.err = err
        self.mark = mark
        self.out = out
        self.sys = sys
    }

    public var sum: Int { err + mark + out + sys }

    public subscript(stream: LogStream) -> Int {
        get {
            switch stream {
            case .err: err
            case .mark: mark
            case .out: out
            case .sys: sys
            }
        }
        set {
            switch stream {
            case .err: err = newValue
            case .mark: mark = newValue
            case .out: out = newValue
            case .sys: sys = newValue
            }
        }
    }
}

public struct LogsQueryParams: Codable, Equatable, ProjectScoped, Sendable {
    /** Exclusive lower bound: only records past this cursor. */
    public var after: LogCursor?
    public var grep: String?
    /** The oldest N matching records. */
    public var head: Int?
    /** Each returned text is cut to this many characters, ending in `…`. */
    public var maxLineCharacters: Int?
    public var name: String
    public var project: String
    public var since: Date?
    public var sinceMark: String?
    public var streams: [LogStream]?
    public var tail: Int?
    /** The newest N matching records per stream, so one stream's burst never
        crowds another out of the answer. */
    public var tailByStream: LogStreamCounts?

    public init(
        after: LogCursor? = nil,
        grep: String? = nil,
        head: Int? = nil,
        maxLineCharacters: Int? = nil,
        name: String,
        project: String,
        since: Date? = nil,
        sinceMark: String? = nil,
        streams: [LogStream]? = nil,
        tail: Int? = nil,
        tailByStream: LogStreamCounts? = nil
    ) {
        self.after = after
        self.grep = grep
        self.head = head
        self.maxLineCharacters = maxLineCharacters
        self.name = name
        self.project = project
        self.since = since
        self.sinceMark = sinceMark
        self.streams = streams
        self.tail = tail
        self.tailByStream = tailByStream
    }

    /** Why the daemon must refuse these parameters, or nil when they are
        coherent. The wire is untrusted: a negative count is refused rather
        than trimmed, since a trim of a negative size has no meaning. Every
        count is otherwise safe at any size, because nothing is allocated
        ahead of the records that fill it. A grep pattern must pass
        `LogQuery.grepRejection`. */
    public func refusal() -> WireError? {
        if after != nil, since != nil || sinceMark != nil {
            return WireError(
                code: .usage, hint: "send after, or since/sinceMark, not both",
                message: "a logs query takes one lower bound: after, or since/sinceMark")
        }
        if tail != nil, tailByStream != nil {
            return WireError(
                code: .usage, hint: "send tail or tailByStream, not both",
                message: "a logs query takes one tail: tail, or tailByStream")
        }
        if head != nil, tail != nil || tailByStream != nil {
            return WireError(
                code: .usage, hint: "send head, or tail/tailByStream, not both",
                message: "a logs query keeps the oldest lines (head) or the newest (tail), not both")
        }
        var counts: [(String, Int?)] = [
            ("after.count", after?.count), ("head", head), ("tail", tail),
        ]
        for stream in LogStream.allCases {
            counts.append(("tailByStream.\(stream.rawValue)", tailByStream?[stream]))
        }
        for case let (field, value?) in counts where value < 0 {
            return WireError(
                code: .usage, hint: "send \(field) as 0 or more",
                message: "\(field) is \(value), but a line count cannot be negative")
        }
        if let maxLineCharacters, maxLineCharacters < 1 {
            return WireError(
                code: .usage, hint: "send maxLineCharacters as 1 or more, or omit it",
                message: "maxLineCharacters is \(maxLineCharacters), but a line needs room for at least one character")
        }
        if let grep, let why = LogQuery.grepRejection(grep) {
            return WireError(
                code: .usage,
                hint: "fix the pattern, or drop --grep to see every line",
                message: "--grep is not a valid regular expression: \(why)")
        }
        return nil
    }
}

public struct LogsQueryResult: Codable, Equatable, Sendable {
    /** The position after the newest record in the family when the query
        ran, present even when no line matched: the next query's `after`. A
        daemon older than this field omits it. */
    public var cursor: LogCursor?
    public var lines: [LogRecord]
    /** Records matched per stream before trimming, present when the query
        carried `after` or `tailByStream`. A `head` without `after` omits it,
        so the daemon can stop reading at the Nth line. */
    public var totals: LogStreamTotals?

    public init(cursor: LogCursor? = nil, lines: [LogRecord], totals: LogStreamTotals? = nil) {
        self.cursor = cursor
        self.lines = lines
        self.totals = totals
    }
}

public struct MarkParams: Codable, Equatable, ProjectScoped, Sendable {
    /** Mark every server in the project instead of one by name. */
    public var all: Bool?
    public var label: String?
    public var name: String?
    public var project: String
    public var text: String

    public init(all: Bool? = nil, label: String? = nil, name: String? = nil, project: String, text: String) {
        self.all = all
        self.label = label
        self.name = name
        self.project = project
        self.text = text
    }
}

public struct MarkResult: Codable, Equatable, Sendable {
    public var marks: [PlacedMark]

    public init(marks: [PlacedMark]) {
        self.marks = marks
    }
}

public struct PlacedMark: Codable, Equatable, Sendable {
    public var at: Date
    public var id: String
    public var server: String

    public init(at: Date, id: String, server: String) {
        self.at = at
        self.id = id
        self.server = server
    }
}

public struct EventsQueryParams: Codable, Equatable, Sendable {
    public var project: String?
    public var since: Date?
    public var sinceMark: String?
    public var tail: Int?

    public init(project: String? = nil, since: Date? = nil, sinceMark: String? = nil, tail: Int? = nil) {
        self.project = project
        self.since = since
        self.sinceMark = sinceMark
        self.tail = tail
    }

    /** Why the daemon must refuse these parameters, or nil when they are
        coherent. A negative tail is refused, as `LogsQueryParams` refuses
        one, rather than trimmed. */
    public func refusal() -> WireError? {
        guard let tail, tail < 0 else { return nil }
        return WireError(
            code: .usage, hint: "send tail as 0 or more",
            message: "tail is \(tail), but an event count cannot be negative")
    }
}

public struct EventsQueryResult: Codable, Equatable, Sendable {
    public var events: [EventRecord]

    public init(events: [EventRecord]) {
        self.events = events
    }
}

// MARK: - Machine budget payloads

public enum BudgetWireEvent {
    public static let waiting = "budget.waiting"
}

/** The scheduling lane a caller picks for a run: `fast` for a short run
    expected to saturate and finish quickly, `default` for a full suite or
    build, `idle` for background work that can wait for spare CPU. */
public enum BudgetLane: String, Codable, Equatable, Sendable, CaseIterable {
    case `default`
    case fast
    case idle
}

public struct BudgetAcquireParams: Codable, Equatable, Sendable {
    public static let maxCheckoutBytes = 1_024
    public static let maxTextCharacters = 200

    public var checkout: String
    public var holderPid: Int?
    public var kind: String
    public var label: String
    public var lane: BudgetLane
    public var pid: Int

    public init(
        checkout: String,
        holderPid: Int? = nil,
        kind: String,
        label: String,
        lane: BudgetLane = .default,
        pid: Int
    ) {
        self.checkout = checkout
        self.holderPid = holderPid
        self.kind = kind
        self.label = label
        self.lane = lane
        self.pid = pid
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        checkout = try container.decode(String.self, forKey: .checkout)
        holderPid = try container.decodeIfPresent(Int.self, forKey: .holderPid)
        kind = try container.decode(String.self, forKey: .kind)
        label = try container.decode(String.self, forKey: .label)
        lane = try container.decodeIfPresent(BudgetLane.self, forKey: .lane) ?? .default
        pid = try container.decode(Int.self, forKey: .pid)
    }

    public func refusal() -> WireError? {
        guard pid >= 1, pid <= Int(Int32.max) else {
            return WireError(
                code: .usage,
                message: "pid must be between 1 and \(Int32.max), got \(pid)")
        }
        if let holderPid, holderPid <= 1 || holderPid > Int(Int32.max) {
            return WireError(
                code: .usage,
                message: "holderPid must be between 2 and \(Int32.max) (pid 1 is launchd, which never exits), got \(holderPid)")
        }
        guard !kind.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return WireError(code: .usage, message: "kind must not be empty")
        }
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return WireError(code: .usage, message: "label must not be empty")
        }
        for (field, text) in [("kind", kind), ("label", label)] {
            let length = text.count
            guard length <= Self.maxTextCharacters else {
                return WireError(
                    code: .usage,
                    message: "\(field) must be at most \(Self.maxTextCharacters) characters, got \(length)")
            }
        }
        let checkoutBytes = checkout.utf8.count
        guard checkoutBytes <= Self.maxCheckoutBytes else {
            return WireError(
                code: .usage,
                message: "checkout must be at most \(Self.maxCheckoutBytes) bytes, got \(checkoutBytes)")
        }
        return nil
    }
}

public struct BudgetAcquireResult: Codable, Equatable, Sendable {
    public var joinedAncestorPid: Int?
    public var lane: BudgetLane
    public var leaseId: String

    public init(joinedAncestorPid: Int? = nil, lane: BudgetLane, leaseId: String) {
        self.joinedAncestorPid = joinedAncestorPid
        self.lane = lane
        self.leaseId = leaseId
    }
}

public struct BudgetReleaseParams: Codable, Equatable, Sendable {
    public var leaseId: String

    public init(leaseId: String) {
        self.leaseId = leaseId
    }
}

public struct BudgetConfigureParams: Codable, Equatable, Sendable {
    public var sharePercent: Int?

    private enum CodingKeys: String, CodingKey {
        case sharePercent
    }

    public init(sharePercent: Int? = nil) {
        self.sharePercent = sharePercent
    }

    public init(from decoder: any Decoder) throws {
        sharePercent = try BudgetPolicy.decodedSharePercent(from: decoder)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(sharePercent, forKey: .sharePercent)
    }

    public func refusal() -> WireError? {
        guard let sharePercent else { return nil }
        guard sharePercent >= BudgetPolicy.minSharePercent,
            sharePercent <= BudgetPolicy.maxSharePercent
        else {
            return WireError(
                code: .usage,
                hint: "run: directa budget set --percent \(BudgetPolicy.defaultSharePercent)",
                message: "sharePercent must be between \(BudgetPolicy.minSharePercent) and \(BudgetPolicy.maxSharePercent), got \(sharePercent)")
        }
        return nil
    }
}

public enum BudgetWaitReasonKind: String, Codable, Equatable, Sendable {
    case cpuBusy = "cpu-busy"
    case critical
    case diskLow = "disk-low"
    case room
    case swapping
    case turn
}

/** Why a waiter cannot start, with the readings behind `reason`. */
public struct BudgetWaitReason: Codable, Equatable, Sendable {
    public var cpuIdlePercent: Double?
    public var freeDiskMb: Int?
    public var pressureLevel: Int?
    public var reason: BudgetWaitReasonKind
    public var roomMb: Int?
    public var swapMbPerSecond: Double?

    public init(
        cpuIdlePercent: Double? = nil,
        freeDiskMb: Int? = nil,
        pressureLevel: Int? = nil,
        reason: BudgetWaitReasonKind,
        roomMb: Int? = nil,
        swapMbPerSecond: Double? = nil
    ) {
        self.cpuIdlePercent = cpuIdlePercent
        self.freeDiskMb = freeDiskMb
        self.pressureLevel = pressureLevel
        self.reason = reason
        self.roomMb = roomMb
        self.swapMbPerSecond = swapMbPerSecond
    }
}

public struct BudgetLeaseInfo: Codable, Equatable, Sendable {
    /** What the lease counts against `roomMb`. */
    public var chargeMb: Int
    public var checkout: String
    public var kind: String
    public var label: String
    public var lane: BudgetLane
    public var leaseId: String
    /** Highest measured footprint; absent until first measured. */
    public var peakMb: Int?
    public var pid: Int
    public var startedAt: Date
    /** True until the lease's warm-up ends. */
    public var warming: Bool

    public init(
        chargeMb: Int,
        checkout: String,
        kind: String,
        label: String,
        lane: BudgetLane,
        leaseId: String,
        peakMb: Int? = nil,
        pid: Int,
        startedAt: Date,
        warming: Bool
    ) {
        self.chargeMb = chargeMb
        self.checkout = checkout
        self.kind = kind
        self.label = label
        self.lane = lane
        self.leaseId = leaseId
        self.peakMb = peakMb
        self.pid = pid
        self.startedAt = startedAt
        self.warming = warming
    }
}

public struct BudgetWaiterInfo: Codable, Equatable, Sendable {
    public var checkout: String
    public var kind: String
    public var label: String
    public var lane: BudgetLane
    public var pid: Int
    public var queuedAt: Date
    public var stopped: Bool?
    public var waiterId: String

    public init(
        checkout: String,
        kind: String,
        label: String,
        lane: BudgetLane,
        pid: Int,
        queuedAt: Date,
        stopped: Bool? = nil,
        waiterId: String
    ) {
        self.checkout = checkout
        self.kind = kind
        self.label = label
        self.lane = lane
        self.pid = pid
        self.queuedAt = queuedAt
        self.stopped = stopped
        self.waiterId = waiterId
    }
}

public struct BudgetWaitingEvent: Codable, Equatable, Sendable {
    public var head: BudgetWaiterInfo?
    public var lane: BudgetLane
    public var leases: [BudgetLeaseInfo]
    public var now: Date
    /** True when `why.reason == .diskLow` and the waiting checkout is a
        registered directa project, enabling a project-scoped cleanup hint. */
    public var registeredCheckout: Bool?
    public var why: BudgetWaitReason

    public init(
        head: BudgetWaiterInfo? = nil,
        lane: BudgetLane,
        leases: [BudgetLeaseInfo],
        now: Date,
        registeredCheckout: Bool? = nil,
        why: BudgetWaitReason
    ) {
        self.head = head
        self.lane = lane
        self.leases = leases
        self.now = now
        self.registeredCheckout = registeredCheckout
        self.why = why
    }
}

/** `budget.status` and `budget.configure` result: every figure comes from the
    daemon's latest machine sample (`sampledAt`). A reading the daemon could
    not take is absent. */
public struct BudgetStatusResult: Codable, Equatable, Sendable {
    public var cpuIdlePercent: Double?
    public var cpuSpare: Bool
    public var critical: Bool
    public var devServerMb: Int
    public var freeDiskMb: Int?
    public var governedMb: Int
    public var headroomMb: Int?
    public var leases: [BudgetLeaseInfo]
    public var occupiedMb: Int?
    public var pendingMb: Int
    public var physicalMb: Int
    public var pressureLevel: Int?
    public var queue: [BudgetWaiterInfo]
    public var roomMb: Int
    public var sampledAt: Date
    public var sharePercent: Int
    public var swapMbPerSecond: Double?
    public var swapping: Bool
    public var thresholdMb: Int

    public init(
        cpuIdlePercent: Double? = nil,
        cpuSpare: Bool,
        critical: Bool,
        devServerMb: Int,
        freeDiskMb: Int? = nil,
        governedMb: Int,
        headroomMb: Int? = nil,
        leases: [BudgetLeaseInfo],
        occupiedMb: Int? = nil,
        pendingMb: Int,
        physicalMb: Int,
        pressureLevel: Int? = nil,
        queue: [BudgetWaiterInfo],
        roomMb: Int,
        sampledAt: Date,
        sharePercent: Int,
        swapMbPerSecond: Double? = nil,
        swapping: Bool,
        thresholdMb: Int
    ) {
        self.cpuIdlePercent = cpuIdlePercent
        self.cpuSpare = cpuSpare
        self.critical = critical
        self.devServerMb = devServerMb
        self.freeDiskMb = freeDiskMb
        self.governedMb = governedMb
        self.headroomMb = headroomMb
        self.leases = leases
        self.occupiedMb = occupiedMb
        self.pendingMb = pendingMb
        self.physicalMb = physicalMb
        self.pressureLevel = pressureLevel
        self.queue = queue
        self.roomMb = roomMb
        self.sampledAt = sampledAt
        self.sharePercent = sharePercent
        self.swapMbPerSecond = swapMbPerSecond
        self.swapping = swapping
        self.thresholdMb = thresholdMb
    }
}

// MARK: - NDJSON framing

/** NDJSON frame assembly. JSONCoding never emits an interior newline, so a
    frame is exactly one line. The control server caps `pendingByteCount` on
    its untrusted-client side to bound memory; a client reading the daemon's
    own responses, which can legitimately run tens of megabytes, never
    consults it. */
public typealias NDJSONBuffer = LineFramer

public enum NDJSON {
    /** Encodes one frame with its trailing newline. */
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        var data = try JSONCoding.encoder().encode(value)
        data.append(0x0A)
        return data
    }
}
