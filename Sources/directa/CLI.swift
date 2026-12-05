import ArgumentParser
import Darwin
import DirectaKit
import Foundation

/** directa: the CLI. Agents are the primary consumer: every command supports
    --json with schemas documented in docs/cli-contract.md, and failures emit the
    error envelope on stdout so agents never scrape stderr prose. */
@main
struct Directa: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "directa",
        abstract: "Command center for local dev servers.",
        version: DirectaVersion.version,
        subcommands: [
            BudgetCommand.self, ConfigCommand.self, Context.self, Doctor.self, Down.self, Ensure.self, Events.self,
            HookCommand.self, Link.self, Logs.self, Mark.self, Monitor.self, Open.self, Register.self,
            Restart.self, Run.self, Start.self,
            Lock.self, Statusline.self, Status.self, Stop.self, Switch.self, Trust.self,
            Uninstall.self, Unregister.self, Up.self,
            Wait.self, Why.self, XURL.self, DaemonCommand.self,
        ]
    )
}

struct GlobalOptions: ParsableArguments {
    @Flag(help: "Emit machine-readable JSON (schemas: docs/cli-contract.md).")
    var json = false

    @Flag(help: "Never auto-install or auto-start the daemon on connection failure.")
    var noBootstrap = false

    @Option(
        help: "Project root; defaults to the nearest devservers.json ancestor (the search stops at a linked git worktree's root), then git root, then cwd."
    )
    var project: String?

    /** Resolution order: nearest ancestor with devservers.json → git root → cwd,
        then canonicalized (symlinks and on-disk case). The ancestor search
        stops at a linked worktree's root, so a worktree nested inside its main
        checkout (Claude Code's `.claude/worktrees/`) never picks up the main
        checkout's config and resolves to itself when it has none; `.git`
        directories and submodule `.git` files are crossed, so a devservers.json
        above several repositories, or in a superproject, still applies. A git
        worktree is a real distinct path and keeps its own project identity;
        canonicalization does not collapse sibling checkouts into one.

        When `allowMissing` is true (teardown and inspection commands), an
        explicit `--project` pointing at an absolute or `~`-prefixed path whose
        directory has vanished on disk is canonicalized through its nearest
        existing ancestor instead of being refused. */
    func resolvedProject(allowMissing: Bool = false) -> String {
        if let project {
            switch Self.resolveExplicitProject(project, allowMissing: allowMissing) {
            case .success(let resolved):
                return resolved
            case .failure(let error):
                CLIRunner.fail(error, json: json)
            }
        }
        guard let resolved = Self.resolveProject(from: FileManager.default.currentDirectoryPath) else {
            CLIRunner.fail(Self.goneWorkingDirectory, json: json)
        }
        return resolved
    }

    /** Validates and canonicalizes an explicit `--project` argument. A bare
        nonexistent relative name (like `--project myproj`) is always refused so
        a typo cannot produce phantom success against an empty project. When
        `allowMissing` is true, an absolute or `~`-prefixed path whose directory
        was deleted (a removed worktree) canonicalizes through its nearest
        existing ancestor via `canonicalProjectPath`. An existing regular file
        is always refused. */
    static func resolveExplicitProject(
        _ project: String,
        allowMissing: Bool = false
    ) -> Result<String, WireError> {
        let expanded = (project as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory)
        if exists {
            guard isDirectory.boolValue else {
                return .failure(
                    WireError(
                        code: .usage,
                        hint: "run: directa status --all --json to list projects; --project takes the checkout directory",
                        message: "--project expects a directory path, but '\(project)' does not exist as a directory"))
            }
            return .success(canonicalProjectPath(project))
        }
        guard allowMissing, expanded.hasPrefix("/") else {
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa status --all --json to list projects; --project takes the checkout directory",
                    message: "--project expects a directory path, but '\(project)' does not exist as a directory"))
        }
        return .success(canonicalProjectPath(project))
    }

    /** `FileManager.currentDirectoryPath` answers "" once the current
        directory is removed (a deleted worktree), and no project can be named
        from nowhere. */
    static let goneWorkingDirectory = WireError(
        code: .usage, hint: "run: directa status --all",
        message:
            "the current directory no longer exists (was a worktree removed?), so directa cannot tell which project you mean; "
            + "change into an existing project directory, or pass --project with its path")

    /** A timeout option's seconds, or the usage failure for a bad value. */
    func seconds(_ option: TimeoutOption, flag: String = "--timeout") -> Double {
        switch option.seconds(flag: flag) {
        case .success(let seconds):
            return seconds
        case .failure(let error):
            CLIRunner.fail(error, json: json)
        }
    }

    /** One walk up from `cwd`: it answers the first directory holding a
        devservers.json or rooting a linked worktree, and remembers the nearest
        `.git` on the way for when neither turns up. Nil when `cwd` is not an
        existing absolute directory (a gone current directory reads as ""):
        a relative URL never reaches the root, so the walk would spin. The
        walk is also bounded by `cwd`'s own depth. A hook takes the nil as
        its cue to stay silent. */
    static func resolveProject(from cwd: String) -> String? {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard cwd.hasPrefix("/"), fm.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue
        else { return nil }
        var nearestGitRoot: URL?
        var probe = URL(fileURLWithPath: cwd)
        for _ in 0...probe.pathComponents.count {
            if fm.fileExists(atPath: probe.appending(path: "devservers.json").path)
                || CheckoutIdentity.linkedWorktreeGitDir(of: probe.path) != nil
            {
                return canonicalProjectPath(probe.path)
            }
            if nearestGitRoot == nil, fm.fileExists(atPath: probe.appending(path: ".git").path) {
                nearestGitRoot = probe
            }
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        return canonicalProjectPath(nearestGitRoot?.path ?? cwd)
    }
}

/** Shared client construction + error rendering. Exit codes: 0 ok, 1 operation
    failed, 2 usage, 3 daemon unreachable, 4 named server not found. */
enum CLIRunner {
    static func client() -> DaemonClient {
        DaemonClient(socketPath: DirectaPaths.fromEnvironment().socketPath)
    }

    /** The `not-found` for a name `project` lacks, with the other registered
        projects that define it read in one machine-wide status query via
        `fetchStatus`. The lookup only sharpens the hint, so a failed one answers
        as if no other project had the name rather than hiding the not-found. */
    static func serverNotFound(
        name: String,
        project: String,
        fetchStatus: (ProjectParams, Double?) async throws -> ServerListResult
    ) async -> WireError {
        let everywhere = try? await fetchStatus(
            ProjectParams(name: name, project: ""), ProjectConfigLoader.notFoundLookupSeconds)
        return ProjectConfigLoader.serverNotFound(name: name, project: project, everywhere: everywhere)
    }

    static func serverNotFound(name: String, project: String) async -> WireError {
        await serverNotFound(name: name, project: project) { params, timeout in
            try await client().request(
                .serverStatus, params: params, expecting: ServerListResult.self,
                responseTimeoutSeconds: timeout)
        }
    }

    static func stdinData() -> Data {
        (try? FileHandle.standardInput.readToEnd()) ?? Data()
    }

    static func emit<T: Codable>(_ value: T, json: Bool, human: (T) -> String) {
        if json {
            let payload = (try? JSONCoding.encoder().encode(value)).flatMap { String(data: $0, encoding: .utf8) }
            print(payload ?? "{}")
        } else {
            print(human(value))
        }
    }

    /** Render the failure without deciding the exit status, so a caller that has
        its own status to honor (a guarded command's) can still report. */
    static func emitFailure(_ error: WireError, json: Bool) {
        if json {
            struct Envelope: Codable {
                var error: WireError
                var ok: Bool
            }
            let payload = (try? JSONCoding.encoder().encode(Envelope(error: error, ok: false)))
                .flatMap { String(data: $0, encoding: .utf8) }
            print(payload ?? #"{"ok":false}"#)
        } else {
            var text = noticeLine(error.message)
            if let hint = error.hint { text += "\n  \(hint)" }
            note(text)
        }
    }

    /** Writes `text` as one line on stderr, the channel for everything that
        is not the command's result: stdout belongs to the result (`--json`)
        or, under `lock`, to the guarded command. */
    static func note(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }

    /** Writes a `CLINotice` body on stderr under directa's own prefix. */
    static func notice(_ body: String) {
        note(noticeLine(body))
    }

    static func noticeLine(_ body: String) -> String {
        "directa: \(body)"
    }

    /** The response budget for a request that stops servers, which drains
        each one through its own stop grace. */
    static let stopOperationTimeoutSeconds: Double = 120

    static func fail(_ error: WireError, json: Bool) -> Never {
        emitFailure(error, json: json)
        Foundation.exit(exitStatus(for: error.code))
    }

    static func wireError(from error: any Error) -> WireError {
        (error as? WireError) ?? WireError(code: .internalError, message: String(describing: error))
    }

    /** A negative count for `flag` is nonsense to send to the daemon: refused
        here, before the request is built, through the same usage envelope
        every other bad flag takes, rather than reaching the daemon and
        coming back as a wire refusal. */
    static func negativeCountError(_ value: Int?, flag: String, noun: String) -> WireError? {
        guard let value, value < 0 else { return nil }
        return WireError(code: .usage, message: "\(flag) takes 0 or more \(noun), got \(value)")
    }

    /** The one mapping from an error code to the process exit status, for
        `fail` and for a command that reports its failure some other way
        (`monitor`'s ended line) but must still exit the same. */
    static func exitStatus(for code: WireErrorCode) -> Int32 {
        switch code {
        case .daemonStarting, .daemonUnreachable, .versionMismatch:
            3
        case .notFound:
            4
        case .usage:
            2
        case .alreadyExists, .configInvalid, .internalError, .notTrusted, .portDrift, .portHeld,
            .projectStillExists, .requestTooLarge, .resourceLocked, .resourceMutated, .spawnFailed:
            1
        }
    }

    static func run<R: Codable & Sendable>(
        json: Bool,
        bootstrap: Bool = true,
        _ body: (DaemonClient) async throws -> R
    ) async -> R {
        do {
            return try await awaitingRestore(body)
        } catch let error as WireError where error.code == .daemonUnreachable && bootstrap {
            if await attemptBootstrap() {
                do {
                    return try await awaitingRestore(body)
                } catch let retryError as WireError {
                    fail(retryError, json: json)
                } catch {
                    fail(WireError(code: .internalError, message: String(describing: error)), json: json)
                }
            }
            if let stoppedError = deliberateStopError() {
                fail(stoppedError, json: json)
            }
            fail(error, json: json)
        } catch let error as WireError {
            fail(error, json: json)
        } catch {
            fail(WireError(code: .internalError, message: String(describing: error)), json: json)
        }
    }

    static func deliberateStopError(paths: DirectaPaths = DirectaPaths.fromEnvironment()) -> WireError? {
        guard
            !AgentRebindPolicy.shouldRegisterAtLaunch(
                deliberatelyStopped: LaunchdAdmin.deliberatelyStopped(paths: paths),
                rebindNeeded: LaunchdAdmin.agentRebindNeeded(paths: paths))
        else { return nil }
        return WireError(
            code: .daemonUnreachable,
            hint: "run: directa daemon start",
            message: CLINotice.daemonDeliberatelyStopped)
    }

    /** A daemon answering `daemon-starting` is busy, not gone, so the command
        waits for it instead of failing or standing up a second one. Bounded, and
        it names what it is waiting for on the first retry: a gate that blocks in
        silence reads as a hang, and the reflex that invites is killing the
        process that is making progress.

        The wait belongs here rather than in `DaemonClient` so the session hook,
        which talks to the socket directly to stay fast, keeps failing instantly
        and silently. */
    static let restoreWaitBudget = Duration.seconds(30)
    static let restorePollInterval = Duration.milliseconds(250)

    /** `daemon-starting` is also how the daemon refuses a request for one
        server whose surviving process it has not yet decided about, long
        after restore finished. Only a daemon that says it is still restoring
        is waited on: `daemon.info` answers while restoring, so a daemon that
        answers without the restoring flag is serving, the refusal is about
        one server, and waiting would only turn its message into a bare
        "unreachable". An unanswered `daemon.info` keeps the wait. */
    static func refusalIsPerServer(info: DaemonInfo?) -> Bool {
        guard let info else { return false }
        return info.restoring != true
    }

    private static func liveDaemonInfo() async -> DaemonInfo? {
        try? await client().request(.daemonInfo, params: WireEmpty(), expecting: DaemonInfo.self)
    }

    static func awaitingRestore<R: Codable & Sendable>(
        budget: Duration = restoreWaitBudget,
        pollInterval: Duration = restorePollInterval,
        readInfo: (() async -> DaemonInfo?)? = nil,
        _ body: (DaemonClient) async throws -> R
    ) async throws -> R {
        let readInfo = readInfo ?? liveDaemonInfo
        let deadline = ContinuousClock.now.advanced(by: budget)
        var announced = false
        while true {
            do {
                return try await body(client())
            } catch let error as WireError where error.code == .daemonStarting {
                guard ContinuousClock.now < deadline else { throw error }
                let info = await readInfo()
                if refusalIsPerServer(info: info) {
                    /** Restore may have finished between the refusal and the
                        info read, in which case the same request now goes
                        through; one immediate retry tells the two apart. */
                    return try await body(client())
                }
                if !announced {
                    announced = true
                    notice(CLINotice.daemonRestoring)
                }
                /** A cancelled sleep just re-checks the deadline on the next
                    pass, so the loop still terminates and nothing is lost. */
                try? await Task.sleep(for: pollInterval)
            }
        }
    }

    /** Auto-bootstrap: only against the default layout (never under a
        `DIRECTA_SOCKET`, `DIRECTA_DATA_DIR`, or `DIRECTA_LOGS_DIR` override),
        never past a deliberate-stop marker, install-if-missing when the ddirecta
        binary ships alongside this CLI. */
    static func attemptBootstrap() async -> Bool {
        await LaunchdAdmin.attemptBootstrap(extraDaemonCandidates: [CLISelf.daemonSibling])
    }

    static func describe(_ status: ServerStatus) -> String {
        var parts = ["\(status.server): \(status.phase.rawValue)"]
        if let pid = status.pid { parts.append("pid \(pid)") }
        if let port = status.declaredPort { parts.append("port \(port)") }
        if let worktree = status.worktree { parts.append("worktree \(worktree)") }
        if let exit = status.lastExit {
            parts.append(exit.summary)
        }
        if status.blockedOn != nil {
            parts.append(
                "blocked on interactive auth (start once in a terminal, then: directa ensure \(status.server))")
        }
        if let spawn = status.spawnError {
            parts.append("spawn failed: \(spawn.message)")
        }
        /** The phase can read `running` while the latest checks fail, so the
            failing check is named beside it. */
        if let note = status.lastHealthCheck?.failureNote {
            parts.append(note)
        }
        parts.append("log \(status.logPath)")
        return parts.joined(separator: "  ·  ")
    }

    /** Exit code when every shortfall server timed out while still `.starting`:
        `EX_TEMPFAIL` (75), distinguishing an in-progress cold boot from a real
        failure (exit 1). */
    static let stillStartingExitStatus: Int32 = EX_TEMPFAIL

    /** Exit status for one or more ensure/wait outcomes: nil when every server
        reached its target, `EX_TEMPFAIL` (75) when waiting for health and every
        shortfall server timed out while still `.starting`, and 1 for any crash,
        failure, unhealthy, or non-starting timeout. */
    static func shortfallExitStatus(
        for results: [EnsureResult],
        condition: WaitCondition = .healthy
    ) -> Int32? {
        let shortfalls = results.filter { $0.reason != nil }
        guard !shortfalls.isEmpty else { return nil }
        if condition == .healthy,
            shortfalls.allSatisfy({ $0.reason == .timeout && $0.server.phase == .starting })
        {
            return stillStartingExitStatus
        }
        return 1
    }

    static func shortfallExitStatus(
        for result: EnsureResult,
        condition: WaitCondition = .healthy
    ) -> Int32? {
        shortfallExitStatus(for: [result], condition: condition)
    }

    /** What a timeout that caught the server still starting says: it is not
        failed, and the command that keeps waiting. Nil for every other
        outcome. */
    static func stillStartingNote(_ result: EnsureResult, name: String) -> String? {
        DeepLinkRunner.stillStartingNote(result, server: name)
    }

    /** One line per server of a group result (`up`, `restart`, `switch`): the
        server's line, with a `FELL SHORT` suffix naming the reason when the
        server did not reach the asked state, and the still-starting note after
        a timeout that caught it mid-start. */
    static func describeGroup(_ results: [EnsureResult]) -> String {
        results.map { entry in
            guard let reason = entry.reason else { return describe(entry.server) }
            var line = "\(describe(entry.server))  ·  FELL SHORT (\(reason.rawValue))"
            if let note = stillStartingNote(entry, name: entry.server.server) {
                line += "  ·  \(note)"
            }
            return line
        }.joined(separator: "\n")
    }
}

/** User-facing strings the CLI itself prints or fails with (never a message
    the daemon composed), named so the exact wording is pinned by a test. Each
    is a body without a prefix: `CLIRunner.notice` and `CLIRunner.emitFailure`
    print it after "directa: ", so a body names the daemon in plain English
    rather than as "ddirecta", which would read "directa: ddirecta …". */
enum CLINotice {
    /** What `directa daemon start` points at when auto-bootstrap declines to
        restart a daemon a person stopped on purpose. */
    static let daemonDeliberatelyStopped = "the daemon was deliberately stopped"
    /** A command that needs a result field only a newer daemon sends (the
        logs cursor) refuses rather than falling back to an unbounded read. */
    static let daemonOlderThanCLI = "the daemon is older than this CLI and cannot answer this command"
    /** Printed once per invocation when a request is retried against a daemon
        still finishing boot restore, so a silent wait does not read as a hang. */
    static let daemonRestoring = "the daemon is restoring supervised servers; waiting…"
    /** Printed by `daemon uninstall`, on stderr so `--json` stdout stays clean. */
    static let daemonUninstallDeprecated =
        "`directa daemon uninstall` is deprecated; use `directa uninstall` (or `directa uninstall --agent-only` to remove just the agent)"
    /** Printed once by `logs --follow` inside a Claude Code session whose
        stdout is not a terminal (`Logs.monitorHint`). */
    static let followUseMonitor =
        "to stream a server's output into this session, run directa monitor <name> with the Monitor tool"
    /** Printed once when `restart` loses the daemon mid-restart and starts
        recovering (`RestartSession`). */
    static let restartConnectionLost =
        "the daemon connection closed during the restart; waiting for it to come back and checking the server instead of restarting it again"
}

/** A `--timeout`/`--acquire-timeout` value as typed. The parser accepts any
    text (each option parses `.unconditional`, so `-1` is a value rather than
    an unknown flag) so a bad value reaches the command, which screens it with `seconds`
    before it ever reaches the wire and fails through the usage path every
    other bad flag takes (under `--json`, the error envelope on stdout, exit
    2). A non-finite seconds value (`inf`, `nan`) fatally traps
    `Duration.seconds` downstream (`ServerSupervisor.boundedTimeoutSeconds`,
    the client's own SO_RCVTIMEO deadline), and the daemon clamps those cases
    silently rather than telling the caller their input was nonsense, so a
    message naming the bad value and the accepted range is more useful. */
struct TimeoutOption: ExpressibleByArgument, Equatable {
    static let validRange: ClosedRange<Double> = 0...86400

    let raw: String

    init(argument: String) {
        raw = argument
    }

    /** A default, written the way `--help` shows it. */
    init(seconds: Int) {
        raw = String(seconds)
    }

    var defaultValueDescription: String { raw }

    /** The value in seconds, or the usage error naming `flag`. */
    func seconds(flag: String) -> Result<Double, WireError> {
        func refusal(_ message: String) -> Result<Double, WireError> {
            .failure(WireError(code: .usage, message: "\(flag) \(message)"))
        }
        guard let value = Double(raw) else {
            return refusal("takes a number of seconds, got '\(raw)'")
        }
        guard value.isFinite else {
            return refusal("must be a finite number of seconds, got '\(raw)'")
        }
        guard Self.validRange.contains(value) else {
            return refusal(
                "must be between \(Int(Self.validRange.lowerBound)) and \(Int(Self.validRange.upperBound)) seconds, got \(raw)"
            )
        }
        return .success(value)
    }
}

struct Ensure: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Idempotently start a server: healthy is a no-op, otherwise start and wait for health.")

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name (omit when the project defines a single server).")
    var name: String?

    @Option(help: "Override the declared port for this run.")
    var port: Int?

    @Option(parsing: .unconditional, help: "Seconds to wait for health before giving up.")
    var timeout = TimeoutOption(seconds: 60)

    /** Picks the sole server for a bare `directa ensure` (no `<name>`), or
        returns a usage error listing the available names (or how to register
        one when none exist). */
    static func resolveSingleServer(from servers: [ServerStatus], project: String) -> Result<String, WireError> {
        let names = Array(Set(servers.map(\.server))).sorted()
        if names.count == 1 {
            return .success(names[0])
        }
        if names.isEmpty {
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa register --name <name> -- <command>",
                    message: "no servers configured or registered for \(project)"))
        }
        let listed = names.joined(separator: ", ")
        return .failure(
            WireError(
                code: .usage,
                hint: "run: directa ensure \(ShellWord.argument(names[0]))",
                message:
                    "directa ensure needs a server name when a project defines more than one (available: \(listed)); or run directa up for the whole project"
            ))
    }

    func run() async throws {
        let timeout = global.seconds(timeout)
        let project = global.resolvedProject()
        let resolvedName: String
        if let name {
            resolvedName = name
        } else {
            let list = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
                try await client.request(
                    .serverStatus, params: ProjectParams(project: project), expecting: ServerListResult.self)
            }
            switch Self.resolveSingleServer(from: list.servers, project: project) {
            case .success(let only):
                resolvedName = only
            case .failure(let error):
                CLIRunner.fail(error, json: global.json)
            }
        }
        let params = EnsureParams(
            name: resolvedName, port: port, project: project, timeoutSeconds: timeout)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(
                .serverEnsure, params: params, expecting: EnsureResult.self,
                operationTimeoutSeconds: timeout)
        }
        CLIRunner.emit(result, json: global.json) { Self.humanText($0, name: resolvedName) }
        if let status = CLIRunner.shortfallExitStatus(for: result) {
            Foundation.exit(status)
        }
    }

    /** The server's line, led by the falls-short line and followed by the
        still-starting note when a timeout caught the server mid-start. */
    static func humanText(_ result: EnsureResult, name: String) -> String {
        guard let reason = result.reason else { return CLIRunner.describe(result.server) }
        var text = "ensure fell short (\(reason.rawValue))\n" + CLIRunner.describe(result.server)
        if let note = CLIRunner.stillStartingNote(result, name: name) {
            text += "\nhint: \(note)"
        }
        return text
    }
}

struct Wait: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Block until a server is healthy (or stopped); fails fast on crash.")

    @Flag(help: "Wait for the server to be healthy (the default).")
    var healthy = false

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name.")
    var name: String

    @Flag(help: "Wait for the server to be fully stopped instead.")
    var stopped = false

    @Option(parsing: .unconditional, help: "Seconds to wait before giving up.")
    var timeout = TimeoutOption(seconds: 60)

    func run() async throws {
        let timeout = global.seconds(timeout)
        let condition: WaitCondition = stopped ? .stopped : .healthy
        let params = WaitParams(
            condition: condition, name: name, project: global.resolvedProject(), timeoutSeconds: timeout)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(
                .serverWait, params: params, expecting: EnsureResult.self,
                operationTimeoutSeconds: timeout)
        }
        CLIRunner.emit(result, json: global.json) { Self.humanText($0, condition: condition, name: name) }
        if let status = CLIRunner.shortfallExitStatus(for: result, condition: condition) {
            Foundation.exit(status)
        }
    }

    /** The falls-short line, the server, and the command that moves it on: a
        `--healthy` wait that ended on a crash or a stop names `ensure`, one
        that timed out with the server still starting names the wait that
        keeps waiting, and a `--stopped` wait that timed out on a failed run
        whose process is still alive names `stop`. */
    static func humanText(_ result: EnsureResult, condition: WaitCondition, name: String) -> String {
        guard let reason = result.reason else { return CLIRunner.describe(result.server) }
        var text = "wait fell short (\(reason.rawValue))\n" + CLIRunner.describe(result.server)
        if condition == .healthy, reason == .crashed || reason == .stopped {
            text += "\nhint: directa ensure \(ShellWord.argument(name))"
        }
        if condition == .healthy, let note = CLIRunner.stillStartingNote(result, name: name) {
            text += "\nhint: \(note)"
        }
        if condition == .stopped, reason == .timeout, result.server.phase == .failed, result.server.hasLiveRun {
            text += "\nhint: directa stop \(ShellWord.argument(name))"
        }
        return text
    }
}

struct Register: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Register a server ad hoc into the machine registry.")

    /** unconditionalSingleValue lets argv words that start with dashes through
        (`--cmd --spawn-grandchild`), which agent-composed commands need. */
    @Option(
        parsing: .unconditionalSingleValue,
        help: "Command argv, repeated per word; values may start with dashes (or pass -- <command...>).")
    var cmd: [String] = []

    @Option(help: "Working directory relative to the project root.")
    var cwd: String?

    @Flag(help: "Replace an existing entry of the same name under --write.")
    var force = false

    @OptionGroup var global: GlobalOptions

    @Option(help: "HTTP(S) URL or root-relative path for healthchecks (implies type: http).")
    var healthcheckUrl: String?

    @Option(help: "Server name.")
    var name: String

    @Option(help: "Declared port.")
    var port: Int?

    @Flag(help: "Also append this server to devservers.json.")
    var write = false

    /** Declaration order is load-bearing for `--help`: `.postTerminator` must
        come last so options render before `-- <command...>`. */
    @Argument(
        parsing: .postTerminator,
        help: "Command argv after `--`; alternative to repeating --cmd.")
    var command: [String] = []

    /** Combines `--cmd` and `-- <command...>` plus optional `--healthcheck-url`
        into a validated `ServerSpec`, or returns a `.usage` refusal. */
    static func buildSpec(
        cmd: [String],
        command: [String],
        cwd: String?,
        healthcheckUrl: String?,
        name: String,
        port: Int?
    ) -> Result<ServerSpec, WireError> {
        if !cmd.isEmpty, !command.isEmpty {
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa register --name \(ShellWord.argument(name)) -- <command>",
                    message: "pass --cmd or -- <command>, not both"))
        }
        let argv = cmd.isEmpty ? command : cmd
        guard !argv.isEmpty else {
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa register --name \(ShellWord.argument(name)) -- <command>",
                    message: "a command is required: pass -- <command> (or repeat --cmd <word>)"))
        }
        var healthcheck: HealthCheckSpec?
        if let healthcheckUrl {
            guard !healthcheckUrl.isEmpty else {
                return .failure(
                    WireError(code: .usage, message: "--healthcheck-url must not be empty"))
            }
            if healthcheckUrl.hasPrefix("/") {
                guard port != nil else {
                    return .failure(
                        WireError(
                            code: .usage,
                            message:
                                "--healthcheck-url '\(healthcheckUrl)' is a relative path, which needs --port; pass --port or an absolute URL"
                        ))
                }
            } else if !healthcheckUrl.contains("{host}"), !healthcheckUrl.contains("{port}") {
                guard URLComponents(string: healthcheckUrl)?.host != nil else {
                    return .failure(
                        WireError(
                            code: .usage,
                            message:
                                "--healthcheck-url must be an absolute URL or a path starting with '/', got '\(healthcheckUrl)'"
                        ))
                }
            }
            healthcheck = HealthCheckSpec(type: .http, url: healthcheckUrl)
        }
        return .success(
            ServerSpec(command: argv, cwd: cwd, healthcheck: healthcheck, name: name, port: port))
    }

    func run() async throws {
        let spec: ServerSpec
        switch Self.buildSpec(
            cmd: cmd, command: command, cwd: cwd, healthcheckUrl: healthcheckUrl, name: name, port: port)
        {
        case .success(let built):
            spec = built
        case .failure(let error):
            CLIRunner.fail(error, json: global.json)
        }
        let project = global.resolvedProject()
        let params = RegisterParams(project: project, spec: spec)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            let registered = try await client.request(
                .serverRegister, params: params, expecting: ServerResult.self)
            guard write else { return registered }
            /** Merge mode so the rest of the file survives: the registry is not
                the file, and a register must never rewrite entries it never saw. */
            _ = try await client.request(
                .projectInitConfig,
                params: InitConfigParams(
                    force: force, fromDaemon: false, mode: .merge, project: project,
                    servers: [spec]),
                expecting: InitConfigResult.self)
            return registered
        }
        CLIRunner.emit(result, json: global.json) { "registered \(CLIRunner.describe($0.server))" }
    }
}

struct Start: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Start a registered server.")

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name.")
    var name: String

    @Option(help: "Override the declared port for this run.")
    var port: Int?

    func run() async throws {
        let params = ServerTargetParams(name: name, port: port, project: global.resolvedProject())
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.serverStart, params: params, expecting: ServerResult.self)
        }
        if result.server.phase == .failed {
            CLIRunner.fail(
                WireError(
                    code: .spawnFailed,
                    hint: "run: directa status \(ShellWord.argument(name)) --json",
                    message: result.server.spawnError?.message ?? "spawn failed"),
                json: global.json)
        }
        CLIRunner.emit(result, json: global.json) { CLIRunner.describe($0.server) }
    }
}

struct Status: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Show server status for the project.")

    @OptionGroup var global: GlobalOptions

    @Flag(help: "List every project the daemon knows (machine-wide).")
    var all = false

    @Argument(help: "Server name (omit for all servers in the project).")
    var name: String?

    func run() async throws {
        let project = all ? "" : global.resolvedProject(allowMissing: true)
        let params = ProjectParams(name: name, project: project)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.serverStatus, params: params, expecting: ServerListResult.self)
        }
        if let name, result.servers.isEmpty {
            let failure =
                all
                ? WireError(
                    code: .notFound, hint: "run: directa status --all --json",
                    message: "no server named '\(name)' is registered on this machine")
                : await CLIRunner.serverNotFound(name: name, project: project)
            CLIRunner.fail(failure, json: global.json)
        }
        /** Human mode on the empty scoped path only: one machine-wide read tells
            an empty project from an empty machine. The lookup is a hint, so a
            failed one falls back to the register text rather than failing a
            status that already answered. */
        var machineHasServers = false
        if !global.json, name == nil, !all, result.servers.isEmpty {
            let everything = try? await CLIRunner.client().request(
                .serverStatus, params: ProjectParams(name: nil, project: ""), expecting: ServerListResult.self)
            machineHasServers = everything?.servers.isEmpty == false
        }
        CLIRunner.emit(result, json: global.json) {
            Self.humanText($0, machineHasServers: machineHasServers)
        }
    }

    static func humanText(_ list: ServerListResult, machineHasServers: Bool) -> String {
        if !list.servers.isEmpty {
            return list.servers.map(CLIRunner.describe).joined(separator: "\n")
        }
        return machineHasServers
            ? "no servers registered for this project, but other projects on this machine have some (hint: directa status --all)"
            : "no servers registered for this project (hint: directa register --name myproj --cmd …)"
    }
}

/** One daemon-side transition rather than a client-side stop then ensure: that
    pair leaves a window for another session's ensure, and a refusal arrives only
    after the server is already down. */
struct Restart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop a server and start it again as one step.")

    @Flag(help: "Restart every server in the project.")
    var all = false

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name (omit with --all).")
    var name: String?

    @Option(help: "Override the declared port for this run.")
    var port: Int?

    @Option(parsing: .unconditional, help: "Per-server seconds to wait for health.")
    var timeout = TimeoutOption(seconds: 60)

    func run() async throws {
        /** A bare `restart` is far likelier to be typed by reflex than `down`
            is, and bouncing a whole project by accident is expensive. */
        if (name == nil) == !all {
            CLIRunner.fail(
                WireError(
                    code: .usage,
                    hint: "run: directa restart --all",
                    message: name == nil
                        ? "directa restart needs a server name, or --all for the whole project"
                        : "pass a server name or --all, not both"),
                json: global.json)
        }
        let params = RestartParams(
            names: name.map { [$0] }, port: port, project: global.resolvedProject(),
            timeoutSeconds: global.seconds(timeout))
        let session = RestartSession(
            clock: SystemRestartClock(),
            notice: { CLIRunner.notice($0) },
            params: params,
            requester: DaemonClientRestartRequester(client: CLIRunner.client()))
        let before = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { _ in
            try await session.readBefore()
        }
        /** Not through `CLIRunner.run`: once the restart is sent, its retry
            would send it again and bounce a server whose restart landed. */
        let result: GroupResult
        do {
            result = try await session.run(before: before)
        } catch let error as WireError {
            CLIRunner.fail(error, json: global.json)
        } catch {
            CLIRunner.fail(WireError(code: .internalError, message: String(describing: error)), json: global.json)
        }
        CLIRunner.emit(result, json: global.json) { CLIRunner.describeGroup($0.results) }
        if let status = CLIRunner.shortfallExitStatus(for: result.results) {
            Foundation.exit(status)
        }
    }
}

struct Stop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Stop a running server (whole process group).")

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name.")
    var name: String

    func run() async throws {
        let params = ServerTargetParams(name: name, project: global.resolvedProject(allowMissing: true))
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.serverStop, params: params, expecting: ServerResult.self)
        }
        CLIRunner.emit(result, json: global.json) { CLIRunner.describe($0.server) }
        /** Human mode only: stopping a server to get exclusive access to
            something it holds is the heavy way there, and `lock` does it without
            a bounce. `--json` carries `locks` instead, so stdout keeps its schema. */
        if !global.json, let resource = result.server.locks?.sorted().first {
            CLIRunner.note(
                "hint: \(name) holds '\(resource)'; directa lock \(ShellWord.argument(resource)) -- <command> gets exclusive access without stopping it"
            )
        }
    }
}

struct Unregister: AsyncParsableCommand {
    static let configuration = CommandConfiguration(abstract: "Remove a server from the machine registry.")

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name.")
    var name: String

    func run() async throws {
        let params = ServerTargetParams(name: name, project: global.resolvedProject(allowMissing: true))
        _ = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.serverUnregister, params: params, expecting: WireEmpty.self)
        }
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in "unregistered \(name)" }
    }
}

struct Logs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Query a server's structured logs (out/err/sys/mark streams).")

    /** With none of `--tail`/`--since`/`--since-mark`/`--follow`/`--all`, `logs`
        bounds itself to this many lines from the end instead of answering the
        whole history a long-running server has accumulated. */
    static let defaultTailLines = 200

    /** `--follow`'s own initial backlog, smaller than `defaultTailLines`:
        follow is about watching new lines arrive, not backfilling history. */
    static let followDefaultTailLines = 50

    @Flag(help: "Full history instead of the last \(defaultTailLines) lines.")
    var all = false

    @Flag(help: "Keep polling for new lines (Ctrl-C to stop).")
    var follow = false

    @OptionGroup var global: GlobalOptions

    @Option(help: "Regex filter (Swift Regex dialect) applied to line text.")
    var grep: String?

    @Option(
        parsing: .unconditional,
        help: "Only the first N lines of the window (oldest first); pairs with --since to read what came after a moment."
    )
    var head: Int?

    @Argument(help: "Server name.")
    var name: String

    @Option(help: "Only lines at or after this time: 5m/2h style or ISO-8601.")
    var since: String?

    @Option(help: "Only lines after the mark with this id (from directa mark).")
    var sinceMark: String?

    @Option(help: "Filter to one stream: out, err, sys, or mark.")
    var stream: [String] = []

    @Option(
        parsing: .unconditional,
        help: "Only the last N lines (default: \(defaultTailLines), unless --since/--since-mark/--follow/--all is given)."
    )
    var tail: Int?

    /** `--all` asks for the whole history outright, which is meaningless
        alongside a bounded `--tail`: the two name incompatible amounts of
        output. A negative `--tail` is refused here too, before it ever
        reaches the wire. */
    static func usageError(all: Bool, tail: Int?) -> WireError? {
        if all, tail != nil { return WireError(code: .usage, message: "pass --tail or --all, not both") }
        return CLIRunner.negativeCountError(tail, flag: "--tail", noun: "lines")
    }

    /** `--head` asks for a bounded slice from the start of the window, which
        conflicts with any other amount (`--tail`, `--all`) and with
        `--follow`, whose answer has no start. */
    static func usageError(all: Bool, follow: Bool, head: Int?, tail: Int?) -> WireError? {
        if let error = usageError(all: all, tail: tail) { return error }
        guard let head else { return nil }
        if let error = CLIRunner.negativeCountError(head, flag: "--head", noun: "lines") { return error }
        if tail != nil { return WireError(code: .usage, message: "pass --head or --tail, not both") }
        if all { return WireError(code: .usage, message: "pass --head or --all, not both") }
        if follow { return WireError(code: .usage, message: "pass --head or --follow, not both") }
        return nil
    }

    /** The notice `--follow` prints once on stderr inside a Claude Code
        session whose stdout is not a terminal: a polling command there is
        usually a harness waiting on it, and the monitor command is the
        streaming shape built for that. Nil everywhere else. */
    static func monitorHint(environment: [String: String], stdoutIsTerminal: Bool) -> String? {
        guard environment["CLAUDECODE"] == "1", !stdoutIsTerminal else { return nil }
        return CLINotice.followUseMonitor
    }

    /** `--head` and `--follow` need the result's cursor; a daemon older than
        that field omits it (and would ignore `head` and `after`, answering
        unbounded), so the command stops with this instead. */
    static let olderDaemon = WireError(
        code: .versionMismatch, hint: "run: directa daemon restart", message: CLINotice.daemonOlderThanCLI)

    /** Every poll after the first reads exactly what lies past the cursor the
        daemon issued last, whatever lower bound and tail seeded the first
        query; the cursor is exclusive and counts same-millisecond records,
        so nothing repeats and nothing is skipped. */
    static func followParams(_ first: LogsQueryParams, after cursor: LogCursor) -> LogsQueryParams {
        var params = first
        params.after = cursor
        params.since = nil
        params.sinceMark = nil
        params.tail = nil
        return params
    }

    /** The tail bound actually sent to the daemon. `--all` and `--head` send
        none (full history, even under `--follow`; `--head` bounds from the
        start instead). An explicit `--tail` wins next. Otherwise `--follow`
        keeps its own smaller backlog default, a bare `--since`/`--since-mark`
        is left unbounded (already scoped by time), and no bound at all falls
        back to `defaultTailLines`. */
    static func effectiveTail(
        all: Bool, follow: Bool, head: Int?, since: Date?, sinceMark: String?, tail: Int?
    ) -> Int? {
        if all || head != nil { return nil }
        if let tail { return tail }
        if follow { return followDefaultTailLines }
        if since != nil || sinceMark != nil { return nil }
        return defaultTailLines
    }

    func run() async throws {
        if let usage = Self.usageError(all: all, follow: follow, head: head, tail: tail) {
            CLIRunner.fail(usage, json: global.json)
        }
        var sinceDate: Date?
        if let since {
            sinceDate = Self.parseSince(since)
            if sinceDate == nil {
                CLIRunner.fail(
                    WireError(code: .usage, message: "--since takes 5m/2h/1d style or ISO-8601, got '\(since)'"),
                    json: global.json)
            }
        }
        let streams: [LogStream]? = stream.isEmpty ? nil : stream.compactMap { LogStream(rawValue: $0) }
        if let streams, streams.count != stream.count {
            CLIRunner.fail(
                WireError(code: .usage, message: "--stream takes out, err, sys, or mark"), json: global.json)
        }
        let first = LogsQueryParams(
            grep: grep, head: head, name: name, project: global.resolvedProject(), since: sinceDate,
            sinceMark: sinceMark, streams: streams,
            tail: Self.effectiveTail(
                all: all, follow: follow, head: head, since: sinceDate, sinceMark: sinceMark, tail: tail))
        let result = await query(first)
        var followCursor: LogCursor?
        if follow || head != nil {
            guard let cursor = result.cursor else { failOlderDaemon() }
            followCursor = cursor
        }
        emit(result.lines)
        /** Incremental polling past the daemon's cursor: restart-safe, no
            push machinery, and seeded by the first answer even when it
            matched nothing, so an empty start never re-reads history. */
        guard follow, var cursor = followCursor else { return }
        if let hint = Self.monitorHint(
            environment: ProcessInfo.processInfo.environment, stdoutIsTerminal: isatty(STDOUT_FILENO) == 1)
        {
            CLIRunner.notice(hint)
        }
        while true {
            try await Task.sleep(for: .milliseconds(300))
            let more = await query(Self.followParams(first, after: cursor))
            guard let next = more.cursor else { failOlderDaemon() }
            emit(more.lines)
            cursor = next
        }
    }

    private func query(_ params: LogsQueryParams) async -> LogsQueryResult {
        await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.logsQuery, params: params, expecting: LogsQueryResult.self)
        }
    }

    private func failOlderDaemon() -> Never {
        CLIRunner.fail(Self.olderDaemon, json: global.json)
    }

    private func emit(_ lines: [LogRecord]) {
        if global.json {
            for line in lines {
                if let data = try? JSONCoding.encoder().encode(line) {
                    print(String(decoding: data, as: UTF8.self))
                }
            }
        } else {
            for line in lines {
                print("\(JSONCoding.formatISO8601(line.at)) [\(line.stream.rawValue)] \(line.text)")
            }
        }
        /** `print` block-buffers into a pipe, so a follow reader would see
            nothing until kilobytes pile up; nil flushes every output stream
            without touching the `stdout` global, which strict concurrency
            rejects. */
        fflush(nil)
    }

    /** 5m / 2h / 1d / 30s relative forms, else ISO-8601. */
    static func parseSince(_ text: String) -> Date? {
        if let match = text.wholeMatch(of: /(\d+)([smhd])/) {
            let value = Double(match.1) ?? 0
            let unit: Double =
                switch match.2 {
                case "s": 1
                case "m": 60
                case "h": 3600
                default: 86400
                }
            return Date().addingTimeInterval(-value * unit)
        }
        return JSONCoding.parseISO8601(text)
    }
}

struct Mark: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Drop a correlation marker into a server's log stream.")

    @Flag(help: "Mark every server in the project.")
    var all = false

    @OptionGroup var global: GlobalOptions

    @Option(help: "Requester label recorded with the mark (defaults to the client pid).")
    var label: String?

    /** With --all the only argument is the text; otherwise name then text. */
    @Argument(help: "Server name (omitted with --all), then marker text.")
    var words: [String]

    func run() async throws {
        var name: String?
        var text: String
        if all {
            guard !words.isEmpty else {
                CLIRunner.fail(WireError(code: .usage, message: "mark --all needs marker text"), json: global.json)
            }
            text = words.joined(separator: " ")
        } else {
            guard words.count >= 2 else {
                CLIRunner.fail(
                    WireError(code: .usage, message: "usage: directa mark <name> <text> (or --all <text>)"),
                    json: global.json)
            }
            name = words[0]
            text = words.dropFirst().joined(separator: " ")
        }
        let params = MarkParams(
            all: all ? true : nil,
            label: label ?? "pid-\(getpid())",
            name: name,
            project: global.resolvedProject(),
            text: text)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.logsMark, params: params, expecting: MarkResult.self)
        }
        CLIRunner.emit(result, json: global.json) { r in
            r.marks.map { "marked \($0.server): \($0.id) at \(JSONCoding.formatISO8601($0.at))" }
                .joined(separator: "\n")
        }
    }
}

struct Events: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "The unified event feed: starts, stops, crashes, health changes, marks.")

    @Flag(help: "Events for every project, not just the current one.")
    var all = false

    @OptionGroup var global: GlobalOptions

    @Option(help: "Only events at or after this time: 5m/2h style or ISO-8601.")
    var since: String?

    @Option(help: "Only events after the mark with this id.")
    var sinceMark: String?

    @Option(parsing: .unconditional, help: "Only the last N events.")
    var tail: Int?

    /** A negative `--tail` names an impossible event count; refused here
        rather than reaching the daemon, which refuses the same value as a
        wire-level `EventsQueryParams.refusal()`. */
    static func usageError(tail: Int?) -> WireError? {
        CLIRunner.negativeCountError(tail, flag: "--tail", noun: "events")
    }

    func run() async throws {
        if let usage = Self.usageError(tail: tail) {
            CLIRunner.fail(usage, json: global.json)
        }
        var sinceDate: Date?
        if let since {
            sinceDate = Logs.parseSince(since)
            if sinceDate == nil {
                CLIRunner.fail(
                    WireError(code: .usage, message: "--since takes 5m/2h/1d style or ISO-8601, got '\(since)'"),
                    json: global.json)
            }
        }
        let params = EventsQueryParams(
            project: all ? nil : global.resolvedProject(),
            since: sinceDate,
            sinceMark: sinceMark,
            tail: tail)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.eventsQuery, params: params, expecting: EventsQueryResult.self)
        }
        CLIRunner.emit(result, json: global.json) { r in
            if r.events.isEmpty { return "no events" }
            return r.events.map { event in
                var text = "\(JSONCoding.formatISO8601(event.at)) \(event.server): \(event.kind.rawValue)"
                if let detail = event.detail { text += " (\(detail))" }
                return text
            }.joined(separator: "\n")
        }
    }
}

struct Why: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Diagnose a server: root cause across its dependency chain.")

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name.")
    var name: String

    func run() async throws {
        let params = ServerTargetParams(name: name, project: global.resolvedProject())
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.serverWhy, params: params, expecting: WhyResult.self)
        }
        CLIRunner.emit(result, json: global.json) { r in
            var sections: [String] = []
            if let root = r.rootCause {
                sections.append("root cause: \(root)")
            }
            for finding in r.findings {
                var block = "\(finding.server) [\(finding.phase.rawValue)]: \(finding.summary)"
                for line in finding.evidence {
                    block += "\n    \(line)"
                }
                sections.append(block)
            }
            return sections.joined(separator: "\n")
        }
    }
}

struct Context: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Fenced plain-text server context for any agent harness. Silent when there is nothing to say.")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        if let text = await HookContext.render(project: global.resolvedProject(), harness: .neutral) {
            print(text)
        }
    }
}

struct HookCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "hook",
        abstract: "Agent-harness session hooks.",
        subcommands: [
            HookInstall.self, HookUninstall.self, HookAntigravitySessionStart.self,
            HookAntigravityPostInvocation.self, HookClaudeSessionStart.self, HookClaudePostTool.self,
            HookCursorSessionStart.self, HookCursorPostTool.self, HookGrokPostTool.self,
            HookGrokSessionStart.self,
        ]
    )
}

struct HookInstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install",
        abstract: "Wire the session-start context hook into an agent harness (idempotent).")

    /** Absolute path to record in the hook command, overriding this binary's own
        resolved path. The menu bar app passes the CLI owner's path (brew's shim
        under a cask) so the hook points at a stable, on-PATH location instead of
        the internal bundle path this binary resolves to. */
    @Option(help: "Absolute directa path to record in the hook (default: this binary's path).")
    var cliPath: String?

    @OptionGroup var global: GlobalOptions

    @Option(
        help:
            "Harness to install for: \(harnessAdapters().map(\.name).joined(separator: ", ")) (default: every harness detected on this machine)."
    )
    var harness: String?

    @Flag(help: "Also print the statusline wiring suggestion.")
    var statusline = false

    /** The adapters `hook install` acts on, and the ones it leaves alone. */
    struct Targets {
        var install: [any HarnessAdapter]
        var skipped: [any HarnessAdapter]
    }

    /** Which adapters `hook install` acts on. An explicit `--harness` is
        unconditional: it installs that one adapter regardless of detection.
        Omitted, it installs every harness whose `hookState()` reads as present
        (installed or `notInstalled`, never `harnessAbsent`), so a harness this
        machine has never run stays untouched rather than gaining a settings
        file for a tool that was never there. Pure so the exact decision is
        asserted with stub adapters, without touching a harness's real
        settings file. */
    static func resolveTargets(harness: String?, adapters: [any HarnessAdapter]) -> Result<Targets, WireError> {
        if let harness {
            return HarnessBatch.adapter(named: harness, in: adapters, verb: .install)
                .map { Targets(install: [$0], skipped: []) }
        }
        var targets = Targets(install: [], skipped: [])
        for adapter in adapters {
            if adapter.hookState() == .harnessAbsent {
                targets.skipped.append(adapter)
            } else {
                targets.install.append(adapter)
            }
        }
        guard !targets.install.isEmpty else {
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa hook install --harness <name>",
                    message:
                        "no supported harness detected on this machine (checked: \(adapters.map(\.name).joined(separator: ", ")))"
                ))
        }
        return .success(targets)
    }

    /** The hint is the install with an absolute path in the spot the relative
        one was, using the usual Homebrew shim path as the example. */
    static func relativeCliPathError(_ override: String) -> WireError {
        WireError(
            code: .usage,
            hint: "run: directa hook install --cli-path /opt/homebrew/bin/directa",
            message: "--cli-path must be absolute, got '\(override)'")
    }

    func run() async throws {
        let targets: Targets
        switch Self.resolveTargets(harness: harness, adapters: harnessAdapters()) {
        case .failure(let error):
            CLIRunner.fail(error, json: global.json)
        case .success(let resolved):
            targets = resolved
        }
        if let override = cliPath, !override.hasPrefix("/") {
            CLIRunner.fail(Self.relativeCliPathError(override), json: global.json)
        }
        let cliPath = cliPath ?? CLISelf.path
        let result = HarnessBatch.run(targets.install) { try $0.install(cliPath: cliPath) }
        if let failure = result.failure(verb: .install) {
            CLIRunner.fail(failure, json: global.json)
        }
        var lines = result.summaries
        lines.append(
            contentsOf: targets.skipped.map { "\($0.name): not detected on this machine, skipped" })
        var output = lines.joined(separator: "\n")
        if statusline {
            output += "\n\nStatusline: pipe your statusline script through `directa statusline` to append server presence, e.g.\n  directa statusline <<< \"$STDIN_JSON\"  ->  myproj:3000 ok · api crashed"
        }
        /** The discovery tip is printed, never appended to CLAUDE.md/AGENTS.md:
            directa does not edit a project's files. Server names come from the
            nearest devservers.json (empty when there is none yet). */
        let serverNames: [String]
        if let view = try? ProjectConfigLoader.load(project: global.resolvedProject()) {
            serverNames = view.specs.map(\.name)
        } else {
            serverNames = []
        }
        output += "\n\nDiscovery tip: paste this bullet into the project's CLAUDE.md/AGENTS.md so agents find directa on their own (directa never edits those files):\n\(DiscoveryStanza.render(serverNames: serverNames))"
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in output }
    }
}

struct HookUninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall",
        abstract: "Remove directa's session hook from an agent harness (idempotent).")

    @OptionGroup var global: GlobalOptions

    /** Omitted means every harness, so a plain `hook uninstall` cleans up
        wherever directa wrote a hook rather than only the default one. */
    @Option(help: "Harness to remove from: \(harnessAdapters().map(\.name).joined(separator: ", ")) (default: all).")
    var harness: String?

    func run() async throws {
        let adapters: [any HarnessAdapter]
        if let harness {
            switch HarnessBatch.adapter(named: harness, in: harnessAdapters(), verb: .uninstall) {
            case .failure(let error):
                CLIRunner.fail(error, json: global.json)
            case .success(let adapter):
                adapters = [adapter]
            }
        } else {
            adapters = harnessAdapters()
        }
        let result = HarnessBatch.run(adapters) { try $0.uninstall() }
        if let failure = result.failure(verb: .uninstall) {
            CLIRunner.fail(failure, json: global.json)
        }
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in result.summaries.joined(separator: "\n") }
    }
}

/** One session hook. The command name is what the harness runs. The body asks
    `HookSpeak` and writes the envelope this harness reads. */
struct HookAntigravitySessionStart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "antigravity-session-start", shouldDisplay: false)

    func run() async throws {
        try await deliverAntigravity(continueOnNewErrors: false)
    }
}

struct HookAntigravityPostInvocation: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "antigravity-post-invocation", shouldDisplay: false)

    func run() async throws {
        try await deliverAntigravity(continueOnNewErrors: true)
    }
}

struct HookClaudeSessionStart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "claude-session-start", shouldDisplay: false)

    func run() async throws {
        try await deliverClaude(event: "SessionStart", boundary: true)
    }
}

struct HookClaudePostTool: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "claude-post-tool", shouldDisplay: false)

    func run() async throws {
        try await deliverClaude(event: "PostToolUse", boundary: false)
    }
}

struct HookCursorSessionStart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cursor-session-start", shouldDisplay: false)

    func run() async throws {
        try await deliverCursor(boundary: true)
    }
}

struct HookCursorPostTool: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "cursor-post-tool", shouldDisplay: false)

    func run() async throws {
        try await deliverCursor(boundary: false)
    }
}

struct HookGrokPostTool: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "grok-post-tool", shouldDisplay: false)

    func run() async throws {
        try await deliverGrok()
    }
}

/** Older installs still call this. It answers the same way as `grok-post-tool`. */
struct HookGrokSessionStart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "grok-session-start", shouldDisplay: false)

    func run() async throws {
        try await deliverGrok()
    }
}

private func deliverAntigravity(continueOnNewErrors: Bool) async throws {
    let payload = HookPayload.parse(CLIRunner.stdinData())
    let environment = ProcessInfo.processInfo.environment
    var pull = false
    guard let project = GlobalOptions.resolveProject(from: HookSessionCwd.resolve(payload)) else {
        /** A gone session directory names no project: the harness still
            reads an envelope from this hook, so it gets an empty one. */
        HookOutput.write(HookOutput.Antigravity(injectSteps: [], terminationBehavior: nil))
        return
    }
    await HookSpeak.deliver(
        project: project,
        harness: .antigravity,
        fileKey: AntigravityAdapter.conversationFileKey(payload: payload),
        environment: environment,
        boundary: {
            continueOnNewErrors
                ? false
                : AntigravityAdapter.isBoundary(
                    payload: payload, prior: $0?.antigravity?.lastInitialNumSteps)
        },
        amend: { record, answer, boundary in
            pull = AntigravityAdapter.note(
                &record, payload: payload, newErrorLines: answer.newErrorLines, boundary: boundary,
                continueOnNewErrors: continueOnNewErrors)
        },
        write: { answer in
            let steps = answer.text.map { [HookOutput.Antigravity.Step(ephemeralMessage: $0)] } ?? []
            HookOutput.write(
                HookOutput.Antigravity(
                    injectSteps: steps, terminationBehavior: pull ? "force_continue" : nil))
        })
}

private func deliverClaude(event: String, boundary: Bool) async throws {
    let payload = HookPayload.parse(CLIRunner.stdinData())
    let environment = ProcessInfo.processInfo.environment
    guard
        HookPayloadGate.claudeHookShouldEmit(
            payload, cursorHookInstalled: { CursorAdapter().hookState().isLive })
    else { return }
    guard
        let project = GlobalOptions.resolveProject(
            from: HookSessionCwd.resolve(payload, environment: environment))
    else { return }
    await HookSpeak.deliver(
        project: project,
        harness: .claude,
        fileKey: ClaudeCodeAdapter.conversationFileKey(payload: payload, environment: environment),
        environment: environment,
        boundary: { _ in boundary },
        write: { answer in
            guard let text = answer.text else { return }
            HookOutput.write(
                HookOutput.AdditionalContext(
                    hookSpecificOutput: .init(additionalContext: text, hookEventName: event)))
        })
}

private func deliverCursor(boundary: Bool) async throws {
    let payload = HookPayload.parse(CLIRunner.stdinData())
    let environment = ProcessInfo.processInfo.environment
    guard
        let project = GlobalOptions.resolveProject(
            from: HookSessionCwd.resolve(payload, environment: environment))
    else { return }
    await HookSpeak.deliver(
        project: project,
        harness: .cursor,
        fileKey: CursorAdapter.conversationFileKey(payload: payload),
        environment: environment,
        boundary: { _ in boundary },
        write: { answer in
            guard let text = answer.text else { return }
            HookOutput.write(HookOutput.Cursor(additionalContext: text))
        })
}

private func deliverGrok() async throws {
    let environment = ProcessInfo.processInfo.environment
    guard GrokHookEvent.parse(environment["GROK_HOOK_EVENT"]).deliversContext else { return }
    let payload = HookPayload.parse(CLIRunner.stdinData())
    guard
        let project = GlobalOptions.resolveProject(
            from: HookSessionCwd.resolve(payload, environment: environment))
    else { return }
    await HookSpeak.deliver(
        project: project,
        harness: .grok,
        fileKey: GrokAdapter.conversationFileKey(payload: payload, environment: environment),
        environment: environment,
        boundary: { _ in false },
        write: { answer in
            guard let text = answer.text else { return }
            HookOutput.write(
                HookOutput.AdditionalContext(
                    hookSpecificOutput: .init(additionalContext: text, hookEventName: "PostToolUse")))
        })
}

/** Statusline helper: reads the harness's statusline stdin JSON, prints one
    compact presence line for the cwd's project (empty when nothing to show). */
struct Statusline: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Compact server presence for a statusline; reads harness stdin JSON.")

    func run() async throws {
        let payload = HookPayload.parse(CLIRunner.stdinData())
        let cwd = payload?.workspaceCurrentDir ?? payload?.cwd ?? FileManager.default.currentDirectoryPath
        guard let project = GlobalOptions.resolveProject(from: cwd) else { return }
        let client = CLIRunner.client()
        guard
            let list = try? await client.request(
                .serverStatus, params: ProjectParams(project: project), expecting: ServerListResult.self),
            !list.servers.isEmpty
        else { return }
        let parts = list.servers.map { server in
            let port = server.displayPort.map { ":\($0)" } ?? ""
            let state =
                switch server.phase {
                case .running: "ok"
                default: server.phase.rawValue
                }
            return "\(server.server)\(port) \(state)"
        }
        print(parts.joined(separator: " · "))
    }
}

struct Up: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Start the whole project in dependency order, waiting per waitFor.")

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name (shorthand for --only; omit for the whole project).")
    var name: String?

    @Option(help: "Comma-separated server names (their dependencies come along).")
    var only: String?

    @Option(help: "Override the declared port for each server this up starts.")
    var port: Int?

    @Option(parsing: .unconditional, help: "Per-server seconds to wait for health.")
    var timeout = TimeoutOption(seconds: 60)

    /** Pure so the exact message is asserted without spawning the CLI: the
        positional name is shorthand for `--only <name>`, so both at once names
        two conflicting subsets rather than one. */
    static func usageError(name: String?, only: String?) -> WireError? {
        guard let name, only != nil else { return nil }
        return WireError(
            code: .usage,
            hint: "run: directa up \(ShellWord.argument(name))",
            message: "pass a server name or --only, not both")
    }

    func run() async throws {
        if let usage = Self.usageError(name: name, only: only) {
            CLIRunner.fail(usage, json: global.json)
        }
        let timeout = global.seconds(timeout)
        let params = GroupParams(
            only: name.map { [$0] } ?? only.map { $0.split(separator: ",").map(String.init) },
            port: port,
            project: global.resolvedProject(),
            timeoutSeconds: timeout)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(
                .groupUp, params: params, expecting: GroupResult.self,
                operationTimeoutSeconds: timeout)
        }
        CLIRunner.emit(result, json: global.json) { CLIRunner.describeGroup($0.results) }
        if let status = CLIRunner.shortfallExitStatus(for: result.results) {
            Foundation.exit(status)
        }
    }
}

struct Down: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop the whole project (or one server) in reverse dependency order.")

    @OptionGroup var global: GlobalOptions

    @Argument(help: "Server name (stops only this one; omit to stop the whole project).")
    var name: String?

    /** Which wire request `down` makes. A named server never pulls in
        dependents (the opposite of `up`'s `--only`, which does), so it goes
        straight to `server.stop`: every daemon build understands that
        method, unlike `group.down`'s `only`, a proto addition an older
        daemon silently ignores, stopping the whole project instead of just
        the named server. */
    enum DownRequest: Equatable {
        case group(GroupParams)
        case server(ServerTargetParams)
    }

    /** Pure so the choice of wire request is asserted without a live daemon. */
    static func request(name: String?, project: String) -> DownRequest {
        guard let name else { return .group(GroupParams(project: project)) }
        return .server(ServerTargetParams(name: name, project: project))
    }

    func run() async throws {
        let request = Self.request(name: name, project: global.resolvedProject(allowMissing: true))
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            switch request {
            case .server(let target):
                let stopped = try await client.request(
                    .serverStop, params: target, expecting: ServerResult.self,
                    operationTimeoutSeconds: CLIRunner.stopOperationTimeoutSeconds)
                return GroupResult(results: [EnsureResult(server: stopped.server)])
            case .group(let params):
                /** A deep dependency chain drains one wave at a time, each with
                    its own stop grace, so the client waits well past a single
                    stop. */
                return try await client.request(
                    .groupDown, params: params, expecting: GroupResult.self,
                    operationTimeoutSeconds: CLIRunner.stopOperationTimeoutSeconds)
            }
        }
        CLIRunner.emit(result, json: global.json) { r in
            r.results.isEmpty
                ? "nothing to stop"
                : r.results.map { CLIRunner.describe($0.server) }.joined(separator: "\n")
        }
    }
}

struct Trust: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Approve this project's devservers.json so the session hook advertises it.")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let params = ProjectOnlyParams(project: global.resolvedProject())
        _ = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.projectTrust, params: params, expecting: WireEmpty.self)
        }
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in "project trusted" }
    }
}

struct Open: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Open a server's URL (or one of a multi-headed server's named heads).")

    /** Positional order is load-bearing: the server name comes first, then the
        optional head, so declaration order deliberately breaks the alphabet. */
    @Argument(help: "Server name.")
    var name: String

    @Argument(help: "Head name for multi-headed servers (see directa status --json).")
    var head: String?

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let params = ProjectParams(name: name, project: global.resolvedProject())
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.serverStatus, params: params, expecting: ServerListResult.self)
        }
        guard let server = result.servers.first else {
            let failure = await CLIRunner.serverNotFound(name: name, project: params.project)
            CLIRunner.fail(failure, json: global.json)
        }
        var target = server.url
        if let head {
            guard let headURL = server.heads?[head] else {
                CLIRunner.fail(OpenFailure.headNotFound(head: head, server: server), json: global.json)
            }
            target = headURL
        }
        guard let url = target else {
            CLIRunner.fail(OpenFailure.noURL(server: server, code: .usage), json: global.json)
        }
        await LaunchdAdmin.shell("/usr/bin/open", [url])
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in "opened \(url)" }
    }
}

/** Print a `directa://` URL for the cwd project (Raycast snippets, docs, smoke). */
struct Link: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Print a directa:// URL for a verb and server in this project.")

    @Argument(help: "Verb: open, ensure, stop, or why.")
    var verb: String

    @Argument(help: "Server name.")
    var name: String

    @Argument(help: "Head name (open only).")
    var head: String?

    @OptionGroup var global: GlobalOptions

    /** The hint is the same command with a verb that exists; the message names
        every verb. */
    static func unknownVerbError(verb: String, name: String) -> WireError {
        WireError(
            code: .usage,
            hint: "run: directa link \(DeepLinkVerb.open.rawValue) \(ShellWord.argument(name))",
            message:
                "unknown verb '\(verb)' (verbs: \(DeepLinkVerb.allCases.map(\.rawValue).sorted().joined(separator: ", ")))"
        )
    }

    func run() async throws {
        guard let deepVerb = DeepLinkVerb(rawValue: verb.lowercased()) else {
            CLIRunner.fail(Self.unknownVerbError(verb: verb, name: name), json: global.json)
        }
        if head != nil, deepVerb != .open {
            CLIRunner.fail(
                WireError(
                    code: .usage, message: "a head is only valid with verb open"),
                json: global.json)
        }
        let project = global.resolvedProject()
        let slug = (project as NSString).lastPathComponent
        let link = DeepLink(verb: deepVerb, projectSlug: slug, server: name, head: head)
        struct LinkResult: Codable {
            var url: String
        }
        let url = link.urlString()
        CLIRunner.emit(LinkResult(url: url), json: global.json) { $0.url }
    }
}

/** Smoke/CI entry: run a `directa://` URL through DeepLinkRunner without Launch
    Services or the menu bar app. Hidden from `--help`. */
struct XURL: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "x-url",
        abstract: "Dispatch a directa:// URL via the daemon (smoke / agents).",
        shouldDisplay: false)

    @Argument(help: "A directa:// URL.")
    var url: String

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let link: DeepLink
        switch DeepLink.parse(url) {
        case .failure(let error):
            CLIRunner.fail(error, json: global.json)
        case .success(let parsed):
            link = parsed
        }
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await DeepLinkRunner(client: client, effects: CLIDeepLinkEffects()).run(link)
        }
        CLIRunner.emit(result, json: global.json) { r in
            var line = "\(r.verb.rawValue) \(r.projectPath)"
            if let detail = r.detail { line += ": \(detail)" }
            return line
        }
    }
}

/** CLI-side effects for x-url: open(1), pbcopy, stderr notify (no AppKit). */
struct CLIDeepLinkEffects: DeepLinkEffects {
    func copyToPasteboard(_ text: String) async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pbcopy")
        let pipe = Pipe()
        process.standardInput = pipe
        try? process.run()
        pipe.fileHandleForWriting.write(Data(text.utf8))
        try? pipe.fileHandleForWriting.close()
        process.waitUntilExit()
    }

    func notify(title: String, body: String) async {
        CLIRunner.notice("\(title): \(body)")
    }

    func openBrowser(_ url: URL) async {
        _ = await LaunchdAdmin.shell("/usr/bin/open", [url.absoluteString])
    }
}

struct ConfigCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Project configuration helpers.",
        subcommands: [ConfigCheck.self, ConfigInit.self]
    )
}

/** Writes a devservers.json from what the daemon already knows. The file is
    routinely gitignored per machine, so without this there is no way back from
    losing it, and a `git rm --cached` plus a branch switch deletes it outright. */
struct ConfigInit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "Write devservers.json from the servers the daemon already knows.")

    @Option(
        parsing: .unconditionalSingleValue,
        help: "Argv word for an extra server to declare (repeat); requires --name (or pass -- <command...>).")
    var cmd: [String] = []

    @Flag(help: "Print what would be written without touching the file.")
    var dryRun = false

    @Flag(help: "Replace an existing devservers.json.")
    var force = false

    @OptionGroup var global: GlobalOptions

    @Option(help: "Project host signature (default: <project-slug>.localhost).")
    var host: String?

    @Option(help: "Name for an extra server to declare alongside the known ones.")
    var name: String?

    @Option(help: "Port for the extra server.")
    var port: Int?

    /** Declaration order is load-bearing for `--help`: `.postTerminator` must
        come last so options render before `-- <command...>`. */
    @Argument(
        parsing: .postTerminator,
        help: "Command argv after `--` for an extra server; requires --name.")
    var command: [String] = []

    /** Resolves an optional extra server spec from `--name`, `--port`, `--cmd`,
        and trailing `-- <command...>`, or returns a `.usage` refusal. */
    static func resolveExtraSpec(
        cmd: [String],
        command: [String],
        name: String?,
        port: Int?
    ) -> Result<ServerSpec?, WireError> {
        if !cmd.isEmpty, !command.isEmpty {
            let hintTarget = name.map { "--name \(ShellWord.argument($0)) " } ?? "--name <name> "
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa config init \(hintTarget)-- <command>",
                    message: "pass --cmd or -- <command>, not both"))
        }
        let argv = cmd.isEmpty ? command : cmd
        if name == nil, !argv.isEmpty {
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa config init --name <name> -- <command>",
                    message:
                        cmd.isEmpty
                        ? "a command after `--` needs a --name to attach it to"
                        : "--cmd needs a --name to attach the command to"))
        }
        guard let name else { return .success(nil) }
        guard !argv.isEmpty else {
            return .failure(
                WireError(
                    code: .usage,
                    hint: "run: directa config init --name \(ShellWord.argument(name)) -- <command>",
                    message: "--name needs a command (pass -- <command> or repeat --cmd <word>)"))
        }
        return .success(ServerSpec(command: argv, name: name, port: port))
    }

    func run() async throws {
        let extra: ServerSpec?
        switch Self.resolveExtraSpec(cmd: cmd, command: command, name: name, port: port) {
        case .success(let resolved):
            extra = resolved
        case .failure(let error):
            CLIRunner.fail(error, json: global.json)
        }
        let params = InitConfigParams(
            dryRun: dryRun, force: force, fromDaemon: true, host: host,
            mode: force ? .replace : .create, project: global.resolvedProject(),
            servers: extra.map { [$0] })
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(
                .projectInitConfig, params: params, expecting: InitConfigResult.self)
        }
        CLIRunner.emit(result, json: global.json) { r in
            guard r.written else { return r.content }
            var lines = ["wrote \(r.path) (servers: \(r.check.servers.joined(separator: ", ")))"]
            if let host = r.check.host { lines.append("host: \(host)") }
            lines.append(contentsOf: r.check.warnings.map { "warning: \($0)" })
            if let missing = r.notRecovered, !missing.isEmpty {
                lines.append(
                    "note: \(missing.joined(separator: ", ")) cannot be recovered from daemon state; re-add by hand")
            }
            return lines.joined(separator: "\n")
        }
    }
}

struct ConfigCheck: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "check", abstract: "Validate devservers.json with the daemon's own validator.")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let params = ProjectOnlyParams(project: global.resolvedProject())
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.projectCheck, params: params, expecting: CheckResult.self)
        }
        CLIRunner.emit(result, json: global.json) { r in
            var lines: [String] = []
            if let worktree = r.worktree {
                lines.append(
                    "worktree: \(worktree) (linked git worktree; the declared host is used unchanged, so origin-pinned app config keeps working)")
            }
            if let host = r.host { lines.append("host: \(host)") }
            if let effective = r.effectiveHost, let declared = r.host {
                lines.append(
                    "effective host: \(effective) (\(Self.explain(r.effectiveHostReason)); the file declares \(declared))")
            }
            for server in r.serverHosts ?? [] where server.differs {
                lines.append(
                    "  \(server.server ?? "?"): \(server.effective) (\(Self.explain(server.reason)))")
            }
            if !r.servers.isEmpty { lines.append("servers: \(r.servers.joined(separator: ", "))") }
            lines.append(contentsOf: r.errors.map { "error: \($0)" })
            lines.append(contentsOf: r.warnings.map { "warning: \($0)" })
            if r.errors.isEmpty && r.warnings.isEmpty { lines.append("config ok") }
            return lines.joined(separator: "\n")
        }
        if !result.errors.isEmpty {
            Foundation.exit(1)
        }
    }

    /** Exhaustive so a new reason has to be given a sentence a reader can act
        on, rather than printing a raw enum token. `linkedWorktree` and
        `serverOverride` are no longer produced by the current daemon; the
        sentences cover an older daemon on the socket so the pairing still
        reads sensibly. */
    static func explain(_ reason: EffectiveHostReason?) -> String {
        guard let reason else { return "differs from the declared host" }
        switch reason {
        case .linkedWorktree:
            return "the daemon is older than this CLI and still prepends a worktree label"
        case .localOverlay:
            return "directa.local.json overrides the host for this checkout"
        case .serverOverride:
            return "this server declares its own host"
        }
    }
}

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Health report: daemon, launchd, PATH staleness, signatures, stale registrations.")

    /** Lookback for the jetsam finding's restart-burst count. */
    private static let restartBurstWindowSeconds: TimeInterval = 24 * 60 * 60

    @Flag(
        help:
            "Prune registry entries whose project directories no longer exist, then remove leftover log directories no project claims."
    )
    var fix = false

    @OptionGroup var global: GlobalOptions

    /** One line of the report. `kind` and `severity` encode as their raw
        values, which are the `--json` contract. */
    struct Finding: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable {
            case daemon
            case harnessHook = "harness-hook"
            case installShadow = "install-shadow"
            case jetsam
            case jetsamCoalition = "jetsam-coalition"
            case launchd
            case leftoverJob = "leftover-job"
            case orphanLogDir = "orphan-log-dir"
            case pathStaleness = "path-staleness"
            case portCollision = "port-collision"
            case portSquatter = "port-squatter"
            case signature
            case signatureConflict = "signature-conflict"
            case staleProject = "stale-project"
            case update
        }

        enum Severity: String, Codable, Sendable {
            case error
            case fixed
            case info
            case ok
            case warning
        }

        var detail: String
        var kind: Kind
        var severity: Severity
    }

    /** A failure's text for a finding: a daemon error's own message, anything
        else as the system describes it. */
    static func describe(_ error: any Error) -> String {
        (error as? WireError)?.message ?? error.localizedDescription
    }

    /** Turns one `project.forget` outcome into the `stale-project` finding
        `doctor --fix` reports. Pure so the plural grammar and the old-daemon
        rewrite are asserted without a live socket. A daemon built before
        `project.forget` existed refuses it as an unknown method
        (`WireError.isUnknownMethod`); that refusal is rewritten into a restart
        hint instead of the raw wire error, since "unknown method" means
        nothing to whoever reads the report. */
    static func staleProjectFixFinding(
        project: String, outcome: Result<ProjectForgetResult, any Error>
    ) -> Finding {
        switch outcome {
        case .success(let result):
            let count = result.servers.count
            return Finding(
                detail: "forgot \(project) (\(count) server\(count == 1 ? "" : "s"))",
                kind: .staleProject, severity: .fixed)
        case .failure(let error as WireError) where error.isUnknownMethod(.projectForget):
            return Finding(
                detail:
                    "could not forget \(project): the running daemon predates project.forget; run: directa daemon restart",
                kind: .staleProject, severity: .error)
        case .failure(let error):
            return Finding(
                detail: "could not forget \(project): \(describe(error))",
                kind: .staleProject, severity: .error)
        }
    }

    /** Turns one `logs.removeOrphan` answer into the `orphan-log-dir` finding
        `doctor --fix` reports. Pure so each wording is asserted without
        touching disk. */
    static func orphanLogDirFixFinding(_ result: LogsRemoveOrphanResult) -> Finding {
        switch result.outcome {
        case .removed:
            return Finding(
                detail: "removed \(result.path), which matched no registered project",
                kind: .orphanLogDir, severity: .fixed)
        case .refused(let reason, let remedy):
            return Finding(
                detail: "left \(result.path) in place: \(reason)\(remedy.map { "; \($0)" } ?? "")",
                kind: .orphanLogDir, severity: .error)
        case .failed(let reason):
            return orphanLogDirFailureFinding(path: result.path, reason: reason)
        }
    }

    private static func orphanLogDirFailureFinding(path: String, reason: String) -> Finding {
        Finding(detail: "could not remove \(path): \(reason)", kind: .orphanLogDir, severity: .error)
    }

    /** True when `info` pairs this machine's default logs directory with a
        non-default data directory or socket: that daemon's claim set does not
        cover the real agent's projects, so its orphan removal would delete
        another daemon's live log directories. */
    static func sharesDefaultLogsWithNonDefaultDaemon(
        info: DaemonInfo,
        defaultPaths: DirectaPaths = DirectaPaths.fromEnvironment([:])
    ) -> Bool {
        guard canonicalProjectPath(info.logsDir) == canonicalProjectPath(defaultPaths.logsDir.path) else {
            return false
        }
        return canonicalProjectPath(info.dataDir) != canonicalProjectPath(defaultPaths.dataDir.path)
            || canonicalProjectPath(info.socketPath) != canonicalProjectPath(defaultPaths.socketPath)
    }

    /** Whether the target of this `doctor` run is the machine's LaunchAgent.
        False when the CLI environment overrides the layout, when the answering
        daemon reports a non-default data dir or socket, or when a daemon
        answered whose pid does not match the running LaunchAgent job (e.g. a
        `--foreground` daemon). True when no daemon answered on the default
        layout so launchd and jetsam findings still explain why the agent is
        down. */
    static func answeringDaemonIsLaunchAgent(
        agentPid: pid_t?,
        defaultPaths: DirectaPaths = DirectaPaths.fromEnvironment([:]),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        info: DaemonInfo?
    ) -> Bool {
        guard !DirectaPaths.hasEnvironmentOverride(environment) else { return false }
        guard let info else { return true }
        guard
            canonicalProjectPath(info.dataDir) == canonicalProjectPath(defaultPaths.dataDir.path),
            canonicalProjectPath(info.socketPath) == canonicalProjectPath(defaultPaths.socketPath)
        else { return false }
        guard let agentPid, let daemonPid = pid_t(exactly: info.pid) else { return false }
        return agentPid == daemonPid
    }

    /** The `orphan-log-dir` findings for one doctor run, against `info`, the
        `daemon.info` fetched when doctor began. Report-only sizes each
        unclaimed directory. `fix` lists them and asks the daemon to remove
        each by name (`removeOrphan`, which sends `logs.removeOrphan`); the
        daemon decides against the claim set it holds at that moment, so a
        project started while doctor ran keeps its directory, and this client
        never deletes anything itself. Refuses `--fix` removal when the daemon
        shares the default logs dir while running on a non-default data dir or
        socket. A daemon that predates the method gets the report-only findings
        plus one `error` finding naming the restart. */
    static func orphanLogDirFindings(
        fix: Bool,
        info: DaemonInfo,
        defaultPaths: DirectaPaths = DirectaPaths.fromEnvironment([:]),
        removeOrphan: (String) async throws -> LogsRemoveOrphanResult
    ) async -> [Finding] {
        let paths = DirectaPaths(daemon: info)
        let claimedSlugDirs = DirectaPaths.projectLogDirNames(projects: info.claimedProjects ?? [])
        func reportOnly() -> [Finding] {
            OrphanProjectLogs.scan(paths: paths, claimedSlugDirs: claimedSlugDirs).map { orphan in
                Finding(
                    detail: "\(orphan.detail) (run: \(OrphanProjectLogs.remedy))",
                    kind: .orphanLogDir, severity: .warning)
            }
        }
        guard fix else { return reportOnly() }
        if sharesDefaultLogsWithNonDefaultDaemon(info: info, defaultPaths: defaultPaths) {
            return [
                Finding(
                    detail:
                        "refused to remove leftover log directories from \(info.logsDir): this daemon shares the default logs directory while running with a non-default data directory or socket, so its claim set may miss another daemon's live projects",
                    kind: .orphanLogDir, severity: .error)
            ]
        }
        var findings: [Finding] = []
        for directory in OrphanProjectLogs.unclaimedDirectories(
            paths: paths, claimedSlugDirs: claimedSlugDirs)
        {
            do {
                findings.append(orphanLogDirFixFinding(try await removeOrphan(directory.lastPathComponent)))
            } catch let error as WireError where error.isUnknownMethod(.logsRemoveOrphan) {
                return findings + reportOnly() + [
                    Finding(
                        detail:
                            "removed no leftover log directories: the running daemon is too old to remove them safely; run: directa daemon restart, then directa doctor --fix",
                        kind: .orphanLogDir, severity: .error)
                ]
            } catch {
                findings.append(orphanLogDirFailureFinding(path: directory.path, reason: describe(error)))
            }
        }
        return findings
    }

    /** `port-squatter` findings: a server that is down while something listens
        on its declared port. Only a listener no managed server accounts for is
        a squatter: when another supervised server holds that port (a live
        port-failed run included), calling it unmanaged is wrong, and the
        port-collision finding already names both sides. Status carries no
        claim, so a held span member no status field names is not seen here.
        `isListening` is the loopback probe, injected so the decision is tested
        without binding ports. A server whose checkout is gone is never a
        candidate (the stale-project finding covers it), though a live run of
        one still counts as a managed owner. */
    static func portSquatterFindings(
        servers: [ServerStatus], isListening: (Int) -> Bool, projectExists: (String) -> Bool
    ) -> [Finding] {
        servers.compactMap { server in
            guard let port = server.declaredPort, !server.hasLiveRun, projectExists(server.project)
            else { return nil }
            let managedOwner = servers.first { other in
                !(other.project == server.project && other.server == server.server)
                    && other.heldPorts(claim: nil).contains(port)
            }
            guard managedOwner == nil, isListening(port) else { return nil }
            return Finding(
                detail: "port \(port) has an unmanaged listener while \(server.server) is down",
                kind: .portSquatter, severity: .warning)
        }
    }

    /** Daemon identity and login-shell PATH staleness findings. */
    static func daemonAndPathFindings(
        info: DaemonInfo?,
        livePath: String,
        storedPath: String?
    ) -> [Finding] {
        guard let info else {
            return [
                Finding(detail: "daemon not responding (run: directa daemon status)", kind: .daemon, severity: .error)
            ]
        }
        var findings = [
            Finding(detail: "v\(info.daemonVersion) pid \(info.pid) on \(info.socketPath)", kind: .daemon, severity: .ok)
        ]
        if let daemonPath = info.searchPath, daemonPath != livePath {
            findings.append(
                Finding(
                    detail: "daemon PATH differs from the current login shell (captured at install; run: directa daemon install)",
                    kind: .pathStaleness, severity: .warning))
        }
        if let storedPath, storedPath != livePath {
            findings.append(
                Finding(
                    detail: "agent.path differs from the current login shell (run: directa daemon install)",
                    kind: .pathStaleness, severity: .warning))
        }
        return findings
    }

    /** LaunchAgent registration state and jetsam-exit findings. */
    static func launchdFindings(
        printed: (status: Int32, output: String),
        restartBurstCount: Int?
    ) -> [Finding] {
        var findings = [
            Finding(detail: LaunchdAdmin.launchdState(from: printed), kind: .launchd, severity: .info)
        ]
        if printed.status == 0 {
            let agent = LaunchdJobs.parseJobPrint(printed.output)
            if agent.jetsammed {
                let runs = agent.runs.map { " (\($0) runs)" } ?? ""
                let burstDetail = restartBurstCount.map {
                    ", \($0) daemon restart\($0 == 1 ? "" : "s") in the last 24h"
                } ?? ""
                findings.append(
                    Finding(
                        detail:
                            "the daemon last exited \(agent.lastExitReason ?? "OS_REASON_JETSAM")\(runs)\(burstDetail); memory pressure killed it, not a crash dump. Check: launchctl print \(LaunchdJobs.guiDomain)/\(LaunchdAdmin.label)",
                        kind: .jetsam, severity: .warning))
            }
        }
        return findings
    }

    /** Declared-port collisions across non-stale projects. */
    static func portCollisionFindings(servers: [ServerStatus], staleProjects: Set<String>) -> [Finding] {
        /** Host-keyed signatures miss a real collision: two projects on one
            port under different *.localhost names are different signatures
            and the same bind. Reported from declared ports, so it lands
            before anyone tries to start either one. */
        PortCollision.detect(servers.filter { !staleProjects.contains($0.project) }).map {
            Finding(detail: $0.detail, kind: .portCollision, severity: .warning)
        }
    }

    /** Launchd child jobs whose pid no live supervised server claims. */
    static func leftoverJobFindings(jobs: [LaunchdJobs.ChildJob], servers: [ServerStatus]) -> [Finding] {
        let livePids = Set(
            servers.compactMap { server -> pid_t? in
                guard let raw = server.pid, let pid = pid_t(exactly: raw), pid > 0 else {
                    return nil
                }
                return pid
            })
        let leftover = LaunchdJobs.stale(jobs, keepingPids: livePids).sorted { $0.label < $1.label }
        guard !leftover.isEmpty else { return [] }
        let example = leftover[0].label
        return [
            Finding(
                detail:
                    "\(leftover.count) leftover directa child job\(leftover.count == 1 ? "" : "s") with no live server (a jetsammed daemon never boots them out). Daemon recovery reaps them; to clear one now: launchctl bootout \(LaunchdJobs.guiDomain)/\(example)",
                kind: .leftoverJob, severity: .warning)
        ]
    }

    /** Servers sharing the daemon's jetsam coalition. */
    static func jetsamCoalitionFindings(
        daemonPid: pid_t?,
        servers: [ServerStatus],
        jetsamID: (pid_t) -> UInt64? = { CoalitionIDs.read(of: $0)?.jetsam }
    ) -> [Finding] {
        guard let daemonPid, let daemonJetsam = jetsamID(daemonPid) else { return [] }
        return servers.compactMap { server in
            guard let rawPid = server.pid, let childPid = pid_t(exactly: rawPid),
                let childJetsam = jetsamID(childPid), childJetsam == daemonJetsam
            else { return nil }
            return Finding(
                detail:
                    "\(server.server) in \(server.project) shares the daemon's jetsam coalition (pid \(childPid)); under memory pressure macOS may kill the daemon instead of this server",
                kind: .jetsamCoalition, severity: .warning)
        }
    }

    /** Host:port signature claims and conflicts across non-stale projects. */
    static func signatureFindings(servers: [ServerStatus], staleProjects: Set<String>) -> [Finding] {
        var signatureHolders: [String: String] = [:]
        var findings: [Finding] = []
        for server in servers where !staleProjects.contains(server.project) {
            guard let port = server.declaredPort else { continue }
            let host = server.url.flatMap { URL(string: $0)?.host } ?? "localhost"
            let signature = "\(host):\(port)"
            let holder = "\(server.server) (\(server.project))"
            if let existing = signatureHolders[signature] {
                findings.append(
                    Finding(
                        detail: "signature \(signature) claimed by both \(existing) and \(holder)",
                        kind: .signatureConflict, severity: .warning))
            } else {
                signatureHolders[signature] = holder
                findings.append(
                    Finding(
                        detail: "\(signature) -> \(holder) [\(server.phase.rawValue)]",
                        kind: .signature, severity: .info))
            }
        }
        return findings
    }

    /** Stale project findings: report-only warnings, or `project.forget` under `--fix`. */
    static func staleProjectFindings(
        fix: Bool,
        staleProjects: Set<String>,
        forget: (String) async throws -> ProjectForgetResult
    ) async -> [Finding] {
        var findings: [Finding] = []
        for project in staleProjects.sorted() {
            if fix {
                /** `project.forget` runs the same daemon-side teardown the
                    automatic missing-project sweep uses (stop supervisors,
                    drop locks/state/registry row/trust, remove the log
                    directory), bypassing that sweep's elapsed-interval
                    debounce since the caller asked explicitly for this one
                    project. No `try?`: a failure here (the project still
                    exists, or the daemon refused for another reason) is a
                    real finding, not a silent no-op. */
                let outcome: Result<ProjectForgetResult, any Error>
                do {
                    outcome = .success(try await forget(project))
                } catch {
                    outcome = .failure(error)
                }
                findings.append(staleProjectFixFinding(project: project, outcome: outcome))
            } else {
                findings.append(
                    Finding(
                        detail:
                            "\(project) no longer exists on disk (daemon auto-prunes missing projects; doctor --fix forces leftovers)",
                        kind: .staleProject, severity: .warning))
            }
        }
        return findings
    }

    /** Release update availability finding from cached/refreshed check. */
    static func updateFindings(update: UpdateStatus?) -> [Finding] {
        guard let update, update.updateAvailable else { return [] }
        return [
            Finding(
                detail:
                    "directa \(update.latestVersion) is available (you have \(update.currentVersion)); upgrade with `brew upgrade --cask \(DirectaDistribution.homebrewCaskToken)` or download from \(DirectaDistribution.releasesLatestURL)",
                kind: .update, severity: .info)
        ]
    }

    /** Agent-harness hook findings: report only, never repair. */
    static func harnessHookFindings(adapters: [any HarnessAdapter]) -> [Finding] {
        var findings: [Finding] = []
        for adapter in adapters {
            switch adapter.hookState() {
            case .harnessAbsent:
                break
            case .installed(let path, pathExists: true):
                findings.append(
                    Finding(
                        detail: "\(adapter.name) session hook installed (\(path))",
                        kind: .harnessHook, severity: .ok))
            case .installed(let path, pathExists: false):
                findings.append(
                    Finding(
                        detail:
                            "\(adapter.name) session hook points at \(path), which no longer exists (run: directa hook install --harness \(adapter.name), or directa hook uninstall --harness \(adapter.name))",
                        kind: .harnessHook, severity: .warning))
            case .notInstalled:
                findings.append(
                    Finding(
                        detail:
                            "\(adapter.name) detected without a directa session hook (run: directa hook install --harness \(adapter.name))",
                        kind: .harnessHook, severity: .info))
            }
        }
        return findings
    }

    /** Shadowed-install findings: report only, with exact cleanup commands. */
    static func installShadowFindings(shadows: [InstallShadow.Finding]) -> [Finding] {
        shadows.map { shadow in
            Finding(
                detail: "\(shadow.detail) (run: \(shadow.remedy))",
                kind: .installShadow, severity: .warning)
        }
    }

    func run() async throws {
        let client = CLIRunner.client()
        let environment = ProcessInfo.processInfo.environment
        let defaultPaths = DirectaPaths.fromEnvironment([:])
        let info = try? await client.request(.daemonInfo, params: WireEmpty(), expecting: DaemonInfo.self)
        let paths = info.map(DirectaPaths.init(daemon:)) ?? DirectaPaths.fromEnvironment(environment)
        let couldBeLaunchAgent =
            !DirectaPaths.hasEnvironmentOverride(environment)
            && (info.map {
                canonicalProjectPath($0.dataDir) == canonicalProjectPath(defaultPaths.dataDir.path)
                    && canonicalProjectPath($0.socketPath) == canonicalProjectPath(defaultPaths.socketPath)
            } ?? true)

        /** Run independent slow checks concurrently: login-shell PATH capture
            (shared by path-staleness and install-shadow), launchctl print,
            machine-wide status, update cache check, and harness hook scan. */
        async let livePathTask: String = BlockingLane.system.run { LaunchdAdmin.capturedPath() }
        async let printedTask: (status: Int32, output: String)? =
            couldBeLaunchAgent
            ? await LaunchdAdmin.shell(
                "/bin/launchctl", ["print", "\(LaunchdJobs.guiDomain)/\(LaunchdAdmin.label)"])
            : nil
        async let allServersTask: ServerListResult? =
            try? await client.request(
                .serverStatus, params: ProjectParams(project: ""), expecting: ServerListResult.self)
        async let updateTask: UpdateStatus? = UpdateCheck.refreshIfStale(paths: paths)
        async let harnessFindingsTask: [Finding] = BlockingLane.system.run {
            Self.harnessHookFindings(adapters: harnessAdapters())
        }

        let livePath = await livePathTask
        let printed = await printedTask
        let allServers = await allServersTask

        let agentPid = printed.flatMap { $0.status == 0 ? LaunchdJobs.parseJobPrint($0.output).pid : nil }
        let isLaunchAgent = Self.answeringDaemonIsLaunchAgent(
            agentPid: agentPid, defaultPaths: defaultPaths, environment: environment, info: info)

        var findings = Self.daemonAndPathFindings(
            info: info, livePath: livePath, storedPath: LaunchdAdmin.readAgentPath(paths: paths))

        if isLaunchAgent, let printed {
            let burstCount: Int?
            if printed.status == 0, LaunchdJobs.parseJobPrint(printed.output).jetsammed {
                burstCount = await Self.recentRestartBurstCount(client: client)
            } else {
                burstCount = nil
            }
            findings += Self.launchdFindings(printed: printed, restartBurstCount: burstCount)
        }

        if let all = allServers {
            let staleProjects = Set(all.servers.map(\.project)).filter {
                !FileManager.default.fileExists(atPath: $0)
            }
            findings += Self.portCollisionFindings(servers: all.servers, staleProjects: staleProjects)
            if isLaunchAgent {
                let childJobs = await BlockingLane.system.run { LaunchdJobs.loadChildJobs() }
                findings += Self.leftoverJobFindings(jobs: childJobs, servers: all.servers)
            }
            findings += Self.jetsamCoalitionFindings(
                daemonPid: info.flatMap { pid_t(exactly: $0.pid) }, servers: all.servers)
            findings += Self.signatureFindings(servers: all.servers, staleProjects: staleProjects)
            let servers = all.servers
            findings += await BlockingLane.system.run {
                Self.portSquatterFindings(
                    servers: servers, isListening: { LoopbackProbe.isListening(port: $0) },
                    projectExists: { !staleProjects.contains($0) })
            }
            findings += await Self.staleProjectFindings(fix: fix, staleProjects: staleProjects) { project in
                try await client.request(
                    .projectForget, params: ProjectOnlyParams(project: project),
                    expecting: ProjectForgetResult.self)
            }
        }

        findings += Self.updateFindings(update: await updateTask)
        findings += await harnessFindingsTask
        findings += await BlockingLane.system.run {
            Self.installShadowFindings(shadows: InstallShadow.scan(pathEnv: livePath))
        }

        /** Log directories a project no longer claims. Runs after the
            stale-project pass so the scan sees the log directories
            `project.forget` already removed. */
        if let info, info.claimedProjects != nil {
            findings += await Self.orphanLogDirFindings(
                fix: fix, info: info, defaultPaths: defaultPaths
            ) { name in
                try await client.request(
                    .logsRemoveOrphan, params: LogsRemoveOrphanParams(directory: name),
                    expecting: LogsRemoveOrphanResult.self)
            }
        }
        if global.json {
            struct Report: Codable {
                var findings: [Finding]
            }
            CLIRunner.emit(Report(findings: findings), json: true) { _ in "" }
        } else {
            for finding in findings {
                print("[\(finding.severity.rawValue)] \(finding.kind.rawValue): \(finding.detail)")
            }
        }
        if findings.contains(where: { $0.severity == .error }) {
            Foundation.exit(1)
        }
    }

    /** Nil when events.query itself fails (daemon unreachable, though `launchctl
        print` on the agent registration can still succeed then); the caller
        renders the jetsam finding's original text unchanged in that case. An
        empty or missing events.log still answers 0, which is a real count, not
        a failure. */
    private static func recentRestartBurstCount(client: DaemonClient) async -> Int? {
        let now = Date()
        guard
            let result = try? await client.request(
                .eventsQuery,
                params: EventsQueryParams(since: now.addingTimeInterval(-restartBurstWindowSeconds)),
                expecting: EventsQueryResult.self)
        else { return nil }
        return DaemonRestartBurstCounter.count(
            events: result.events, window: restartBurstWindowSeconds, now: now)
    }
}

/** The one uninstall verb. Stops nothing that is running: the daemon shuts down
    and its children survive it. Removes the background agent and Start at Login,
    then agent hooks, then the CLI/daemon binaries directa itself installed, and
    a non-Homebrew `/Applications/directa.app`. Data is kept unless `--purge`.
    `--agent-only` stops after the agent, which is what the Homebrew cask calls
    on every upgrade, so it must never touch hooks, login, or user data. */
struct Uninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract:
            "Remove directa: unregister the agent and Start at Login, remove hooks and the CLI (running servers keep going; data kept unless --purge).")

    @Flag(help: "Only unregister the background agent; leave hooks, CLI, and data in place.")
    var agentOnly = false

    @OptionGroup var global: GlobalOptions

    @Flag(help: "Also delete directa's data and logs.")
    var purge = false

    @Flag(help: "Hand off running servers instead of draining them (for upgrades that relaunch the agent).")
    var upgrade = false

    struct UninstallResult: Codable {
        var actions: [String]
        var agentOnly: Bool
        var purged: Bool
    }

    /** `--upgrade` requires `--agent-only`: a full uninstall removes directa
        and will not relaunch a replacement agent to adopt handed-off servers. */
    static func usageError(agentOnly: Bool, upgrade: Bool) -> WireError? {
        guard upgrade, !agentOnly else { return nil }
        return WireError(
            code: .usage,
            hint: "run: directa uninstall --agent-only --upgrade",
            message:
                "--upgrade is only valid with --agent-only (a full uninstall removes the agent instead of handing off to a replacement)"
        )
    }

    /** Hands off running servers first when `upgrade` is true, then unregisters
        the background agent (and Start at Login on full uninstall), and writes
        the rebind marker after an upgrade uninstall when the daemon was not
        already stopped on purpose. Pure over its injected effects so the
        ordering is asserted without touching launchd. */
    static func uninstallAgent(
        agentOnly: Bool,
        upgrade: Bool,
        wasStopped: Bool = false,
        handOff: () async -> DaemonHandoffOutcome,
        uninstall: (_ loginItem: Bool, _ upgrade: Bool) async -> Void,
        markRebindNeeded: () -> Void = {}
    ) async -> [String] {
        var actions: [String] = []
        if upgrade {
            if await handOff() == .handedOff {
                actions.append("handed off running servers to the next daemon")
            }
        }
        await uninstall(!agentOnly, upgrade)
        if upgrade && !wasStopped {
            markRebindNeeded()
        }
        actions.append("unregistered the background agent")
        if !agentOnly { actions.append("unregistered Start at Login") }
        return actions
    }

    func run() async throws {
        if let usage = Self.usageError(agentOnly: agentOnly, upgrade: upgrade) {
            CLIRunner.fail(usage, json: global.json)
        }
        AgentLifecycle.requireDefaultLayout(command: "uninstall", json: global.json)
        let paths = DirectaPaths.fromEnvironment()
        let wasStopped = LaunchdAdmin.deliberatelyStopped(paths: paths)

        /** Agent + launchd job (and any legacy home plist) first. On `--upgrade`,
            hand off running servers before unregistering so the daemon exits
            without draining them and the upgraded app's daemon adopts them.
            Full uninstall also drops Start at Login. Data purge is last so a
            failed earlier step cannot leave launch items behind while erasing
            state. */
        var actions = await Self.uninstallAgent(
            agentOnly: agentOnly,
            upgrade: upgrade,
            wasStopped: wasStopped,
            handOff: { await LaunchdAdmin.handOffRunningDaemon(paths: paths) },
            uninstall: { loginItem, upgrade in
                await LaunchdAdmin.uninstall(
                    loginItem: loginItem, paths: paths, purge: false, upgrade: upgrade)
            },
            markRebindNeeded: {
                do {
                    try LaunchdAdmin.markAgentRebindNeeded(paths: paths)
                } catch {
                    CLIRunner.notice(
                        "could not write agent rebind marker: \(error.localizedDescription)")
                }
            })

        if !agentOnly {
            for adapter in harnessAdapters() {
                if let summary = try? adapter.uninstall() { actions.append(summary) }
            }
            /** Only the copies directa installed, at `~/.local/bin`. A Homebrew
                install keeps its CLI in brew's bin under brew's ownership, so
                these paths simply do not exist there and this is a no-op; the
                cask's own uninstall removes brew's symlink. */
            for url in [SetupPlanner.installedCLIURL(), SetupPlanner.installedDaemonSiblingURL()]
            where FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.removeItem(at: url)
                actions.append("removed \(url.path)")
            }
            /** Homebrew owns `/Applications/directa.app`; a DMG/source install
                does not, and leaving the bundle keeps Launch Services and BTM
                pointing at a still-installed app. */
            if let owner = SetupPlanner.applicationsAppOwner(), !owner.isHomebrew {
                let app = LaunchdAdmin.applicationsAppURL
                try? FileManager.default.trashItem(at: app, resultingItemURL: nil)
                if !FileManager.default.fileExists(atPath: app.path) {
                    actions.append("moved \(SetupPlanner.applicationsAppPath) to the Trash")
                }
            }
        }

        if purge && !agentOnly {
            if let refusal = Self.purgeData(
                environment: ProcessInfo.processInfo.environment, paths: paths,
                home: FileManager.default.homeDirectoryForCurrentUser)
            {
                CLIRunner.fail(refusal, json: global.json)
            }
            actions.append("removed data, logs, preferences, and caches")
        }

        let result = UninstallResult(actions: actions, agentOnly: agentOnly, purged: purge && !agentOnly)
        CLIRunner.emit(result, json: global.json) { r in r.actions.joined(separator: "\n") }
    }

    /** Deletes the default layout's data and logs folders (`paths`) and the
        residue under `home`, or deletes nothing and answers the refusal when
        `environment` overrides the layout. Checked here as well as at the top
        of `run`, since this is the one step that cannot be undone. */
    static func purgeData(environment: [String: String], paths: DirectaPaths, home: URL) -> WireError? {
        if let refusal = AgentLifecycle.overrideRefusal(command: "uninstall", environment: environment) {
            return refusal
        }
        for url in [paths.dataDir, paths.logsDir] + DirectaPaths.userLibraryResidue(home: home) {
            try? FileManager.default.removeItem(at: url)
        }
        return nil
    }
}

/** The commands that manage the background agent (`daemon
    install|start|restart|uninstall` and `uninstall`). The agent runs only the
    default data, logs, and socket locations, so under a layout override
    (`DirectaPaths.hasEnvironmentOverride`) these refuse rather than act on
    the real agent and its folders for a CLI pointed somewhere else. */
enum AgentLifecycle {
    static let overrideKeys = [
        DirectaPaths.dataDirEnvironmentKey, DirectaPaths.logsDirEnvironmentKey, DirectaPaths.socketEnvironmentKey,
    ]

    static func overrideRefusal(command: String, environment: [String: String]) -> WireError? {
        guard DirectaPaths.hasEnvironmentOverride(environment) else { return nil }
        let set = overrideKeys.filter { environment[$0]?.isEmpty == false }
        let listed =
            set.count <= 2
            ? set.joined(separator: " and ")
            : set.dropLast().joined(separator: ", ") + ", and " + (set.last ?? "")
        let named =
            set.count == 1
            ? "\(listed) points this CLI at another layout; unset it"
            : "\(listed) point this CLI at another layout; unset them"
        return WireError(
            code: .usage,
            hint: "run: env \(overrideKeys.map { "-u \($0)" }.joined(separator: " ")) directa \(command)",
            message:
                "\(command) manages the background agent, which runs only the default data, logs, and socket locations, but \(named) to manage the agent (a daemon started by hand with --socket, --data-dir, or --logs-dir stops with directa daemon stop)"
        )
    }

    /** Ends the command with the refusal when the layout is overridden. */
    static func requireDefaultLayout(command: String, json: Bool) {
        if let refusal = overrideRefusal(command: command, environment: ProcessInfo.processInfo.environment) {
            CLIRunner.fail(refusal, json: json)
        }
    }
}

struct DaemonCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "daemon",
        abstract: "Daemon management.",
        subcommands: [
            DaemonInfoCommand.self, DaemonInstall.self, DaemonRestart.self, DaemonStart.self,
            DaemonStatusCommand.self, DaemonStop.self, DaemonUninstall.self,
        ]
    )
}

struct DaemonInstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "install", abstract: "Install (or upgrade) the launchd agent and start the daemon.")

    @Option(help: "Path to the ddirecta binary; defaults to the one alongside this directa.")
    var ddirecta: String?

    @Flag(
        help:
            "Force the home LaunchAgent path even when /Applications/directa.app is present (CLI-only / smoke)."
    )
    var legacy = false

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        AgentLifecycle.requireDefaultLayout(command: "daemon install", json: global.json)
        let binary = ddirecta.map { URL(fileURLWithPath: $0) }
            ?? LaunchdAdmin.resolveDaemonBinary(extraCandidates: [CLISelf.daemonSibling])
        guard let binary else {
            CLIRunner.fail(
                WireError(
                    code: .usage,
                    hint: "run: directa daemon install --ddirecta /path/to/ddirecta",
                    message: "cannot find a ddirecta binary next to directa"),
                json: global.json)
        }
        let restored: [(project: String, name: String)]
        do {
            restored = try await LaunchdAdmin.install(
                daemonBinary: binary, paths: DirectaPaths.fromEnvironment(), forceLegacy: legacy)
        } catch {
            CLIRunner.fail(CLIRunner.wireError(from: error), json: global.json)
        }
        let viaApp = !legacy && LaunchdAdmin.applicationsAppPresent()
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in
            if restored.isEmpty {
                viaApp
                    ? "the daemon is ensured via \(SetupPlanner.applicationsAppPath) (Login Items)"
                    : "the daemon is installed and running (\(LaunchdAdmin.label))"
            } else {
                "the daemon is installed; re-ensured \(restored.map(\.name).joined(separator: ", "))"
            }
        }
    }
}

/** Deprecated alias for `directa uninstall --agent-only` (plus `--purge` for data).
    Kept working because the CLI JSON contract is a public surface; the notice
    goes to stderr so `--json` stdout stays clean for agents parsing it. */
struct DaemonUninstall: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "uninstall", abstract: "Deprecated: use `directa uninstall`.")

    @OptionGroup var global: GlobalOptions

    @Flag(help: "Also delete all directa data and logs.")
    var purge = false

    func run() async throws {
        CLIRunner.notice(CLINotice.daemonUninstallDeprecated)
        AgentLifecycle.requireDefaultLayout(command: "daemon uninstall", json: global.json)
        await LaunchdAdmin.uninstall(paths: DirectaPaths.fromEnvironment(), purge: purge)
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in
            purge ? "the daemon is uninstalled; data and logs removed" : "the daemon is uninstalled"
        }
    }
}

struct DaemonStart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "start", abstract: "Start a stopped daemon (clears the deliberate-stop marker).")

    @Flag(
        help:
            "Force the home LaunchAgent path even when /Applications/directa.app is present."
    )
    var legacy = false

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        AgentLifecycle.requireDefaultLayout(command: "daemon start", json: global.json)
        do {
            try await LaunchdAdmin.startOrInstall(
                paths: DirectaPaths.fromEnvironment(),
                extraDaemonCandidates: [CLISelf.daemonSibling],
                forceLegacy: legacy)
        } catch {
            CLIRunner.fail(CLIRunner.wireError(from: error), json: global.json)
        }
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in "the daemon is running" }
    }
}

struct DaemonStop: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "stop", abstract: "Drain all servers and stop the daemon until asked to start.")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let client = CLIRunner.client()
        do {
            _ = try await client.request(.daemonShutdown, params: ShutdownParams(), expecting: WireEmpty.self)
        } catch {
            CLIRunner.fail(CLIRunner.wireError(from: error), json: global.json)
        }
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in
            "the daemon is stopping (servers drained; directa daemon start to bring it back)"
        }
    }
}

struct DaemonRestart: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "restart",
        abstract: "Relaunch the daemon; running servers keep running, and any it cannot pick back up are started again.")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        AgentLifecycle.requireDefaultLayout(command: "daemon restart", json: global.json)
        let bounced: [(project: String, name: String)]
        do {
            bounced = try await LaunchdAdmin.restart(paths: DirectaPaths.fromEnvironment())
        } catch {
            CLIRunner.fail(CLIRunner.wireError(from: error), json: global.json)
        }
        CLIRunner.emit(WireEmpty(), json: global.json) { _ in
            bounced.isEmpty
                ? "the daemon restarted (no servers were running)"
                : "the daemon restarted; re-ensured \(bounced.map(\.name).joined(separator: ", "))"
        }
    }
}

struct DaemonStatusCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "status", abstract: "launchd state plus live daemon identity.")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let launchdLine = LaunchdAdmin.launchdState()
        let client = CLIRunner.client()
        let info = try? await client.request(.daemonInfo, params: WireEmpty(), expecting: DaemonInfo.self)
        if global.json {
            struct StatusPayload: Codable {
                var daemon: DaemonInfo?
                var launchd: String
                /** Stated outright because every other command's hint sends the
                    reader here, and the answer has to be readable by a machine.
                    Without it the only signal is an absent `daemon` key next to
                    a reassuring launchd line, which reads as healthy: launchd
                    reporting `running` says a job is loaded, not that anything
                    is accepting on the socket. */
                var reachable: Bool
            }
            CLIRunner.emit(
                StatusPayload(daemon: info, launchd: launchdLine, reachable: info != nil),
                json: true
            ) { _ in "" }
        } else if let info {
            /** Called out rather than folded into the version line, because the
                whole reason to ask is to tell a daemon that is coming back from
                one that is gone, and the two used to be one answer. */
            let phase = info.restoring == true ? " (restoring supervised servers)" : ""
            print(
                "launchd: \(launchdLine)\ndaemon: v\(info.daemonVersion) pid \(info.pid) on \(info.socketPath)\(phase)")
        } else {
            print("launchd: \(launchdLine)\ndaemon: not responding")
        }
    }
}

struct DaemonInfoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "info", abstract: "Daemon identity and paths.")

    @OptionGroup var global: GlobalOptions

    func run() async throws {
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(.daemonInfo, params: WireEmpty(), expecting: DaemonInfo.self)
        }
        CLIRunner.emit(result, json: global.json) { info in
            "daemon v\(info.daemonVersion) (proto \(info.proto)) pid \(info.pid)\nsocket \(info.socketPath)\ndata \(info.dataDir)\nlogs \(info.logsDir)"
        }
    }
}

/** Branch switching with the project's own lifecycle playbook: stop the
    servers, move the checkout, run the configured commands (install, seed,
    codegen), bring everything back healthy. The tree must be clean: directa
    never stashes or discards work. */
struct Switch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Switch the project to a branch, run its lifecycle commands, and bring servers back up.")

    @Argument(help: "Branch name (created from the matching remote branch when needed).")
    var branch: String

    @OptionGroup var global: GlobalOptions

    @Flag(help: "Skip the git fetch before switching.")
    var noFetch = false

    @Option(parsing: .unconditional, help: "Per-server seconds to wait for health when coming back up.")
    var timeout = TimeoutOption(seconds: 120)

    func run() async throws {
        let timeout = global.seconds(timeout)
        let project = global.resolvedProject()
        let dirty = Self.git(["status", "--porcelain"], in: project)
        guard dirty.status == 0 else {
            CLIRunner.fail(
                WireError(code: .internalError, message: "git status failed: \(dirty.output)"),
                json: global.json)
        }
        guard dirty.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            CLIRunner.fail(Self.dirtyTreeError(project: project), json: global.json)
        }
        if !noFetch {
            Self.progress("fetching…", json: global.json)
            _ = Self.git(["fetch", "origin", "--prune"], in: project)
        }
        Self.progress("stopping servers…", json: global.json)
        _ = try? await CLIRunner.client().request(
            .groupDown, params: GroupParams(project: project), expecting: GroupResult.self,
            operationTimeoutSeconds: CLIRunner.stopOperationTimeoutSeconds)
        var switched = Self.git(["switch", branch], in: project)
        if switched.status != 0 {
            /** A remote-only branch needs a tracking checkout. */
            switched = Self.git(["switch", "--track", "origin/\(branch)"], in: project)
        }
        guard switched.status == 0 else {
            CLIRunner.fail(
                WireError(
                    code: .internalError,
                    hint: "run: git -C \(project) switch \(branch)",
                    message: "git switch failed: \(switched.output.trimmingCharacters(in: .whitespacesAndNewlines))"),
                json: global.json)
        }
        Self.progress("on \(branch)", json: global.json)
        /** The lifecycle commands about to run come from the NEW branch's
            devservers.json, so validate that file after the checkout, not before.
            A config the daemon would refuse to load must not have its committed
            argv executed. */
        let validated: ProjectConfigView?
        do {
            validated = try ProjectConfigLoader.load(project: project)
        } catch {
            CLIRunner.fail(CLIRunner.wireError(from: error), json: global.json)
        }
        if let view = validated, !view.errors.isEmpty {
            CLIRunner.fail(
                WireError(
                    code: .configInvalid,
                    hint: "run: directa config check",
                    message: "the branch's devservers.json is invalid, so its lifecycle was not run: \(view.errors.joined(separator: "; "))"),
                json: global.json)
        }
        /** The explicit invocation is the approval, the same bargain an explicit
            ensure makes. Recording it before the lifecycle runs keeps the state
            coherent from the moment the branch's committed argv executes, so a
            crash mid-switch still leaves the project approved for a later
            autonomous boot restore rather than half-trusted.

            A failed write is deliberately non-fatal, the same bargain
            `prepareSpawn` makes for an explicit ensure/start whose own
            `setTrusted` write fails: this invocation already is the approval,
            and refusing to run the branch's lifecycle here would not undo the
            git switch or the drained servers that already happened above, it
            would just leave both half-done. `WireEmpty` carries no payload, so
            the success result itself has nothing worth reading; only the
            thrown error on failure does. */
        do {
            _ = try await CLIRunner.client().request(
                .projectTrust, params: ProjectOnlyParams(project: project),
                expecting: WireEmpty.self)
        } catch {
            CLIRunner.note(Self.trustRecordingFailedWarning(error))
        }
        let playbook = validated?.lifecycle["switch"] ?? []
        for argv in playbook {
            guard let executable = argv.first else { continue }
            Self.progress("lifecycle: \(argv.joined(separator: " "))", json: global.json)
            let process = Self.makeLifecycleProcess(argv: argv, project: project, json: global.json)
            do {
                try process.run()
            } catch {
                CLIRunner.fail(
                    WireError(
                        code: .spawnFailed,
                        message: "cannot run lifecycle command '\(executable)': \(error)"),
                    json: global.json)
            }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                CLIRunner.fail(
                    Self.lifecycleFailureError(status: process.terminationStatus, argv: argv),
                    json: global.json)
            }
        }
        Self.progress("bringing servers up…", json: global.json)
        let result = await CLIRunner.run(json: global.json, bootstrap: !global.noBootstrap) { client in
            try await client.request(
                .groupUp,
                params: GroupParams(project: project, timeoutSeconds: timeout),
                expecting: GroupResult.self,
                operationTimeoutSeconds: timeout)
        }
        CLIRunner.emit(result, json: global.json) { r in
            r.results.isEmpty
                ? "switched to \(branch) (no servers registered)"
                : CLIRunner.describeGroup(r.results)
        }
        if let status = CLIRunner.shortfallExitStatus(for: result.results) {
            Foundation.exit(status)
        }
    }

    static func makeLifecycleProcess(argv: [String], project: String, json: Bool) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = argv
        process.currentDirectoryURL = URL(fileURLWithPath: project)
        if json {
            process.standardOutput = FileHandle.standardError
        }
        return process
    }

    /** Refuses a dirty tree. The hint shows what is dirty; the message says
        what to do about it, since no single command commits the right work. */
    static func dirtyTreeError(project: String) -> WireError {
        WireError(
            code: .usage,
            hint: "run: git -C \(ShellWord.singleQuoted(project)) status",
            message:
                "the working tree has uncommitted changes; commit your work first (directa never stashes or discards changes)"
        )
    }

    /** A lifecycle command failed: the playbook stops, and `directa up` is the
        resume once the cause is fixed. */
    static func lifecycleFailureError(status: Int32, argv: [String]) -> WireError {
        WireError(
            code: .internalError,
            hint: "run: directa up",
            message:
                "lifecycle command failed (\(status)): \(argv.joined(separator: " ")); fix the failure, then bring the servers up"
        )
    }

    static func git(_ arguments: [String], in project: String) -> (status: Int32, output: String) {
        LaunchdAdmin.shell("/usr/bin/git", ["-C", project] + arguments)
    }

    static func progress(_ text: String, json: Bool, write: (String) -> Void = CLIRunner.note) {
        guard !json else { return }
        write(text)
    }

    /** Printed when the daemon could not durably record trust for this
        project; names the exact remediation so a later refusal (an
        autonomous boot restore or watch sweep declining an unapproved
        project) has somewhere to point back to. */
    static func trustRecordingFailedWarning(_ error: Error) -> String {
        "warning: trust was not recorded for this project (\(error)); run: directa trust"
    }
}

/** The acquire wait as a decision rather than a loop condition, so a zero budget
    still makes one attempt. `while Date() < deadline` never entered its body at
    budget 0, which produced a generic failure naming no holder. */
struct LockAcquireSchedule: Equatable, Sendable {
    static let announceIntervalSeconds: Double = 15
    static let retryIntervalSeconds: Double = 1
    var budgetSeconds: Double

    func shouldRetry(afterElapsed elapsed: Double) -> Bool {
        elapsed < budgetSeconds
    }

    /** Whether a `resource-locked` answer is worth waiting out, given the
        holder lookup made right after it. No answer (an older daemon without
        lock.status, or no lookup made) keeps waiting. An answer naming nobody
        means the holder just released or the daemon refused for another reason
        (a `--pause` whose declarer would not stop completely), which no wait
        clears. */
    static func refusalIsContention(lookup: LockStatusResult?) -> Bool {
        guard let lookup else { return true }
        return lookup.holder != nil
    }

    func shouldAnnounceStillWaiting(atElapsed elapsed: Double, lastAnnouncedElapsed: Double?)
        -> Bool
    {
        guard let last = lastAnnouncedElapsed else { return false }
        return elapsed - last >= Self.announceIntervalSeconds
    }
}

/** The daemon calls `directa lock` makes while it waits for a resource, behind
    a protocol so a fake can script a holder that releases between them. */
protocol LockRequesting: Sendable {
    func acquire() async throws -> LockResult
    /** Nil when the daemon cannot answer (an older daemon without lock.status). */
    func status() async -> LockStatusResult?
}

protocol LockClock: Sendable {
    func now() async -> Date
    func sleep(seconds: Double) async
}

struct SystemLockClock: LockClock {
    func now() async -> Date { Date() }

    func sleep(seconds: Double) async {
        /** A cancelled sleep only shortens one retry step; the budget still
            ends the loop. */
        try? await Task.sleep(for: .seconds(seconds))
    }
}

struct DaemonClientLockRequester: LockRequesting {
    let client: DaemonClient
    let holderPid: Int
    let pause: Bool
    let project: String
    let resource: String
    let resumeTimeoutSeconds: Double

    func acquire() async throws -> LockResult {
        try await client.request(
            .lockAcquire,
            params: LockParams(
                holderPid: holderPid, pause: pause, project: project, resource: resource,
                resumeTimeoutSeconds: resumeTimeoutSeconds),
            expecting: LockResult.self)
    }

    func status() async -> LockStatusResult? {
        try? await client.request(
            .lockStatus,
            params: LockStatusParams(project: project, resource: resource),
            expecting: LockStatusResult.self)
    }
}

/** The acquire wait: retry a `resource-locked` refusal until the budget runs
    out, saying who holds the resource while it waits. */
struct LockAcquirer: Sendable {
    let budgetSeconds: Double
    let clock: any LockClock
    let notice: @Sendable (String) -> Void
    let requester: any LockRequesting
    let resource: String

    /** Throws the last `resource-locked` refusal when the budget runs out. Any
        other failure propagates at once. */
    func acquire() async throws -> LockResult {
        let schedule = LockAcquireSchedule(budgetSeconds: budgetSeconds)
        let started = await clock.now()
        var announcedAt: Double?
        /** Set after a refusal that found no holder: the holder may have
            released between the refused acquire and the lookup, so the next
            acquire goes out at once, and a second holderless refusal ends it. */
        var retriedHolderless = false
        while true {
            do {
                return try await requester.acquire()
            } catch let error as WireError where error.code == .resourceLocked {
                let now = await clock.now()
                let elapsed = now.timeIntervalSince(started)
                let first = announcedAt == nil
                let due =
                    first
                    || schedule.shouldAnnounceStillWaiting(
                        atElapsed: elapsed, lastAnnouncedElapsed: announcedAt)
                /** The holder is looked up only when a notice is due or to
                    judge the retry above, not on every one-second retry. An
                    older daemon without lock.status answers nil, which keeps
                    the wait going in silence. */
                var lookup: LockStatusResult?
                if due || retriedHolderless { lookup = await requester.status() }
                if !LockAcquireSchedule.refusalIsContention(lookup: lookup) {
                    /** Nobody holds it, so this is no contention: either the
                        holder just released, or it is a `--pause` whose declarer
                        would not stop completely, which no wait clears. */
                    guard !retriedHolderless else { throw error }
                    retriedHolderless = true
                    continue
                }
                retriedHolderless = false
                if due, let holder = lookup?.holder {
                    notice(
                        first
                            ? LockNotice.contended(
                                budgetSeconds: budgetSeconds, holder: holder, now: now, resource: resource)
                            : LockNotice.stillWaiting(
                                elapsedSeconds: elapsed, holder: holder,
                                remainingSeconds: max(budgetSeconds - elapsed, 0), resource: resource))
                    announcedAt = elapsed
                }
                guard schedule.shouldRetry(afterElapsed: elapsed) else { throw error }
                await clock.sleep(seconds: LockAcquireSchedule.retryIntervalSeconds)
                let resumed = await clock.now()
                guard schedule.shouldRetry(afterElapsed: resumed.timeIntervalSince(started)) else {
                    throw error
                }
            }
        }
    }
}

/** Everything a contended acquire says, pure so the exact wording is asserted.
    Silence here is what made a waiting run look hung, and the reflex that
    invites is killing whichever run holds the lock, which is the one making
    progress. Every line goes to stderr: stdout belongs to the guarded command. */
enum LockNotice {
    static func contended(
        budgetSeconds: Double, holder: LockHolder, now: Date, resource: String
    ) -> String {
        let age = DurationText.brief(seconds: now.timeIntervalSince(holder.since))
        var lines = [
            "directa lock: '\(resource)' is held by pid \(holder.pid), running for \(age)\(pauseClause(holder))."
        ]
        lines.append(
            "directa lock: waiting up to \(DurationText.brief(seconds: budgetSeconds)) for that run to finish. It is the one making progress, so check it with `ps -p \(holder.pid)` before killing anything."
        )
        return lines.joined(separator: "\n")
    }

    static func stillWaiting(
        elapsedSeconds: Double, holder: LockHolder, remainingSeconds: Double, resource: String
    ) -> String {
        "directa lock: still waiting on '\(resource)' (pid \(holder.pid)), \(DurationText.brief(seconds: elapsedSeconds)) elapsed, \(DurationText.brief(seconds: remainingSeconds)) left."
    }

    /** A default hold leaves declarers running, and the fingerprint guard is the
        substitute for the pause that used to stop them. That guard needs a
        declared state `path`; a bare-named lock has none, so a change made while
        a live server holds the state open cannot be detected. Say the guard is
        off rather than leave the exposure silent. Nil when there is nothing to
        protect: no live declarer, or a path to fingerprint (`--pause` empties
        `live`, so the safe path never nags). */
    static func unguarded(resource: String, live: [String], statePath: String?) -> String? {
        guard statePath == nil, !live.isEmpty else { return nil }
        let servers = live.sorted()
        /** Named rather than "the lock declaration": any of the live servers
            works, since they all declare `resource`, but the fix is one JSON
            edit and needs one name to attach it to. */
        let example = servers[0]
        return [
            "directa lock: note: '\(resource)' declares no state path, so a change made while \(servers.joined(separator: ", ")) \(servers.count == 1 ? "stays" : "stay") running cannot be detected.",
            "directa lock: give \(example)'s '\(resource)' entry in devservers.json a path, e.g. {\"name\": \"\(resource)\", \"path\": \"<path to \(resource)'s state>\"}, or run with --pause.",
        ].joined(separator: "\n")
    }

    private static func pauseClause(_ holder: LockHolder) -> String {
        if holder.pause == false {
            guard let live = holder.live, !live.isEmpty else {
                /** The default hold with nothing running is not "it left servers up". */
                return " (nothing was running to leave up)"
            }
            return " (it left \(live.joined(separator: ", ")) running)"
        }
        guard !holder.paused.isEmpty else { return " (nothing was running to pause)" }
        return " (it paused \(holder.paused.joined(separator: ", ")))"
    }
}

/** What the identity check concluded about the locked state.

    What it cannot catch, stated so nobody over-reads it: it flags the risk
    window, not the damage, because the incident's corruption landed when the
    still-running server flushed its cached pages after the command had already
    finished. It cannot see state outside the declared path (a sibling `-wal`
    file when `path` names only the `.sqlite`), divergence that never reaches
    disk, or a change that reverts to byte-identical state inside the window. A
    directory stops hashing contents past a byte budget, so a change confined to
    a file beyond it is missed; a single file is hashed whole at any size. It
    never names which process wrote. */
enum LockIdentityVerdict: Equatable {
    case note(String)
    case silent

    /** A declarer left running (the default) holds the state open, so any
        change to the locked state during the hold is warned on stderr without
        overriding the command's exit status. Under `--pause`, with the
        declarers stopped, the same change is the entire point, so it is a
        plain note. */
    static func of(
        after: ResourceIdentity, before: ResourceIdentity, live: [String], resource: String,
        statePath: String
    ) -> LockIdentityVerdict {
        let change = ResourceFingerprint.compare(after: after, before: before)
        guard change != .unchanged else {
            /** "Unchanged" from a partial fingerprint is "nothing I could see
                changed", which is a different answer and the one worth saying.
                An unreadable file digests to the same empty string on both
                captures, and a directory past its byte budget hashes only names
                and sizes, so silence here would report a clean bill of health
                the check never actually established. */
            guard after.exact, before.exact else {
                return .note(
                    "directa lock: note: '\(resource)' state at \(statePath) could not be fingerprinted in full, so a change confined to the unread part would not have been reported."
                )
            }
            return .silent
        }
        let described = describe(change)
        guard !live.isEmpty else {
            return .note(
                "directa lock: note: '\(resource)' state at \(statePath) changed during this hold (\(described)). Nothing was running against it."
            )
        }
        let servers = live.sorted()
        let subject = servers.count == 1 ? "That server holds" : "Those servers hold"
        return .note(
            "directa lock: warning: '\(resource)' state at \(statePath) changed (\(described)) while \(servers.joined(separator: ", ")) stayed running. \(subject) the state open; if this command wrote to it, rerun with --pause (directa lock \(ShellWord.argument(resource)) --pause -- <command>)."
        )
    }

    private static func describe(_ change: ResourceChange) -> String {
        switch change {
        case .appeared:
            return "it was created"
        case .changed(.content):
            return "its contents differ"
        case .changed(.inode):
            return "it was replaced"
        case .changed(.kind):
            return "it changed kind"
        case .changed(.size):
            return "its size changed"
        case .disappeared:
            return "it was removed"
        case .unchanged:
            return "unchanged"
        }
    }
}

/** Compact human durations. Nothing else in the CLI formats one. */
enum DurationText {
    static func brief(seconds: Double) -> String {
        let total = Int(seconds.rounded())
        guard total >= 60 else { return "\(max(total, 0))s" }
        let minutes = total / 60
        guard minutes >= 60 else { return String(format: "%dm %02ds", minutes, total % 60) }
        return String(format: "%dh %02dm", minutes / 60, minutes % 60)
    }
}

/** Runs a command while holding a named resource exclusively. By default the
    servers that declare the resource keep running: the mutex serializes access
    against other holders and a fingerprint guard flags a live server corrupting
    the state. `--pause` stops those declarers for the command and re-ensures
    them on release, for state a running server holds open (a local database). */
struct Lock: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a command holding a project resource exclusively; declaring servers stay up unless --pause.")

    @OptionGroup var global: GlobalOptions

    /** Declaration order is load-bearing for the help synopsis only: the
        repeating positional has to come last, and the options render in
        declaration order, which is what makes `--help` match the contract. It has
        no bearing on parsing, since `.postTerminator` lifts everything after `--`
        before any positional is filled. */
    @Argument(help: "Resource name (matches servers' `locks` in devservers.json).")
    var resource: String

    @Option(parsing: .unconditional, help: "Seconds to wait for the resource if another holder has it.")
    var acquireTimeout = TimeoutOption(seconds: 300)

    /** Explicit opt-in to stopping declarers; the default leaves them running.
        A bare `@Flag` (default false), not an inversion pair, so there is exactly
        one spelling and no `--no-pause` that does nothing. */
    @Flag(name: .customLong("pause"), help: "Stop servers that declare the resource for the command, then resume them.")
    var pause = false

    @Option(parsing: .unconditional, help: "Per-server seconds to wait for health when servers return.")
    var timeout = TimeoutOption(seconds: 120)

    /** `.postTerminator`, not `.captureForPassthrough`: the latter ends option
        parsing at the first positional value, so the resource itself stopped it
        and `--timeout 300` joined the guarded command, which then ran as
        `env --timeout 300 -- cmd`. This strategy lifts everything after `--`
        verbatim (a nested `--`, a dash option, an empty string all survive) and
        leaves the options to parse normally. The default makes a missing command
        reach the typed usage error below rather than the parser's own printer. */
    @Argument(
        parsing: .postTerminator,
        help:
            "Command to run while holding the resource, in the caller's own working directory; everything after `--`."
    )
    var command: [String] = []

    /** Pure so the exact message is asserted without spawning the CLI. */
    static func usageError(command: [String], resource: String) -> WireError? {
        if let refused = LockResource.nameError(resource) { return refused }
        guard command.isEmpty else { return nil }
        return WireError(
            code: .usage,
            hint: "run: directa lock \(ShellWord.argument(resource)) -- <command>",
            message: "directa lock needs a command after `--`; its own options go before it (directa lock \(resource) [--pause] [--acquire-timeout <seconds>] [--timeout <seconds>] -- <command…>)")
    }

    func run() async throws {
        let command = command
        let pause = pause
        if let usage = Self.usageError(command: command, resource: resource) {
            CLIRunner.fail(usage, json: global.json)
        }
        let acquireTimeout = global.seconds(acquireTimeout, flag: "--acquire-timeout")
        let timeout = global.seconds(timeout)
        /** Captured before anything below resolves `--project` or touches the
            filesystem, so the guarded command runs where the caller actually
            stood, which the resolved project can differ from (a monorepo
            subpackage below the project root, or an explicit `--project`
            pointing elsewhere): a relative file argument, or a tool that finds
            its own config by walking up from cwd, must see the same directory
            it would running unwrapped. */
        let callerCwd = FileManager.default.currentDirectoryPath
        /** The guarded command has nowhere to run from a gone directory, even
            with an explicit `--project`; refused before the resource is taken. */
        guard callerCwd.hasPrefix("/") else {
            CLIRunner.fail(GlobalOptions.goneWorkingDirectory, json: global.json)
        }
        let project = global.resolvedProject()
        let inheritedEnvironment = ProcessInfo.processInfo.environment
        /** Already inside this lock's hold (a guarded script locking the same
            resource again): the parent holds it, so the command runs at once
            and no second acquire waits on the parent. */
        if Self.isReentrant(inherited: inheritedEnvironment, project: project, resource: resource) {
            Foundation.exit(
                Self.runGuardedCommand(
                    command, run: GuardedRun(cwd: callerCwd, environment: inheritedEnvironment)))
        }
        let holderPid = Int(getpid())
        let client = CLIRunner.client()
        /** Acquire with patience: another harness may hold it. The daemon owns
            pause/resume of declaring servers; this CLI just runs the command. */
        let acquirer = LockAcquirer(
            budgetSeconds: acquireTimeout, clock: SystemLockClock(),
            notice: { CLIRunner.note($0) },
            requester: DaemonClientLockRequester(
                client: client, holderPid: holderPid, pause: pause, project: project,
                resource: resource, resumeTimeoutSeconds: timeout),
            resource: resource)
        let acquired: LockResult
        do {
            acquired = try await acquirer.acquire()
        } catch let error as WireError where error.code == .resourceLocked {
            CLIRunner.fail(error, json: global.json)
        }
        /** Progress chatter is stderr: stdout belongs to the guarded command, and
            --json governs stdout schemas. */
        for name in acquired.paused {
            CLIRunner.note("directa lock: paused \(name) (holds \(resource))")
        }
        if let warning = LockNotice.unguarded(
            resource: resource, live: acquired.live ?? [], statePath: acquired.statePath)
        {
            CLIRunner.note(warning)
        }
        /** Identity is taken before the command and again before release, so a
            resumed server's first writes are never blamed on the command. */
        let before = acquired.statePath.map(ResourceFingerprint.capture(path:))
        let commandStatus = Self.runGuardedCommand(
            command,
            run: GuardedRun(
                cwd: callerCwd,
                environment: Self.guardedEnvironment(
                    inherited: inheritedEnvironment, project: project,
                    resource: resource)))
        var verdict = LockIdentityVerdict.silent
        if let statePath = acquired.statePath, let before {
            verdict = LockIdentityVerdict.of(
                after: ResourceFingerprint.capture(path: statePath), before: before,
                live: acquired.live ?? [], resource: resource, statePath: statePath)
        }
        /** Release resumes whoever was paused, even if the command failed. */
        let released = (try? await client.request(
            .lockRelease,
            params: LockParams(
                holderPid: holderPid, project: project, resource: resource,
                resumeTimeoutSeconds: timeout),
            expecting: LockResult.self)) ?? LockResult()
        for name in released.paused {
            CLIRunner.note("directa lock: resuming \(name)…")
        }
        switch verdict {
        case .note(let text):
            CLIRunner.note(text)
        case .silent:
            break
        }
        Foundation.exit(commandStatus)
    }

    /** Whether the environment this run inherited already lists the lock it
        asks for: it sits inside its own parent's hold, and acquiring again
        would wait on that parent. */
    static func isReentrant(inherited: [String: String], project: String, resource: String) -> Bool {
        LockResource.isHeld(
            inherited: inherited[LockResource.environmentKey],
            key: LockResource.key(project: project, resource: resource))
    }

    /** Where and with what environment the guarded command runs. */
    struct GuardedRun {
        let cwd: String
        let environment: [String: String]
    }

    /** The caller's environment plus `DIRECTA_LOCKS`: this lock's key appended
        to any value already inherited, so a tool with a lock of its own for the
        same resource can tell it is already serialized. A key the inherited
        value already lists stays listed once. */
    static func guardedEnvironment(
        inherited: [String: String], project: String, resource: String
    ) -> [String: String] {
        guard !isReentrant(inherited: inherited, project: project, resource: resource) else {
            return inherited
        }
        var environment = inherited
        environment[LockResource.environmentKey] = LockResource.exportedValue(
            inherited: inherited[LockResource.environmentKey],
            held: LockResource.key(project: project, resource: resource))
        return environment
    }

    /** Spawns the guarded command with inherited stdio in `run.cwd` and
        `run.environment`, so a test can assert what a real child process
        observes without acquiring a resource or a live daemon. */
    static func runGuardedCommand(_ command: [String], run: GuardedRun) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = command
        process.currentDirectoryURL = URL(fileURLWithPath: run.cwd)
        process.environment = run.environment
        do {
            try process.run()
        } catch {
            CLIRunner.note("directa lock: cannot run command: \(error)")
            return 1
        }
        process.waitUntilExit()
        return process.terminationStatus
    }
}
