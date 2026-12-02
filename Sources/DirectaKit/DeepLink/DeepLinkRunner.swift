import Foundation

/** Side effects a resolved deep link needs but that live outside the daemon
    protocol: opening a browser, writing the pasteboard, posting a notification.
    The app supplies AppKit/UserNotifications implementations; tests supply a
    recorder. */
public protocol DeepLinkEffects: Sendable {
    func copyToPasteboard(_ text: String) async
    func notify(title: String, body: String) async
    func openBrowser(_ url: URL) async
}

/** The outcome of running a deep link: the verb that ran, the project path the
    slug resolved to, and a short human detail (the resulting phase, the opened
    URL, or the diagnosed root cause). */
public struct DeepLinkRunResult: Sendable, Equatable, Codable {
    public var detail: String?
    public var projectPath: String
    public var verb: DeepLinkVerb

    public init(verb: DeepLinkVerb, projectPath: String, detail: String? = nil) {
        self.detail = detail
        self.projectPath = projectPath
        self.verb = verb
    }
}

/** The daemon calls the runner needs, one per verb. `DaemonClient` conforms via
    its generic `request`; a test conforms a mock. Kept internal: the public
    `DeepLinkRunner.init` still takes a concrete `DaemonClient`, and the seam only
    exists so the runner's branching is testable without a live socket. */
protocol DeepLinkDaemon: Sendable {
    func ensure(_ params: EnsureParams) async throws -> EnsureResult
    /** `responseTimeoutSeconds` nil keeps the client's default deadline. */
    func statusList(project: String, name: String?, responseTimeoutSeconds: Double?) async throws
        -> ServerListResult
    func stop(_ target: ServerTargetParams) async throws -> ServerResult
    func why(_ target: ServerTargetParams) async throws -> WhyResult
}

extension DaemonClient: DeepLinkDaemon {
    func ensure(_ params: EnsureParams) async throws -> EnsureResult {
        try request(.serverEnsure, params: params, expecting: EnsureResult.self)
    }

    func statusList(project: String, name: String?, responseTimeoutSeconds: Double?) async throws
        -> ServerListResult
    {
        try request(
            .serverStatus, params: ProjectParams(name: name, project: project),
            expecting: ServerListResult.self, responseTimeoutSeconds: responseTimeoutSeconds)
    }

    func stop(_ target: ServerTargetParams) async throws -> ServerResult {
        try request(.serverStop, params: target, expecting: ServerResult.self)
    }

    func why(_ target: ServerTargetParams) async throws -> WhyResult {
        try request(.serverWhy, params: target, expecting: WhyResult.self)
    }
}

/** Resolves a `DeepLink`'s slug to a project via the daemon, dispatches the verb,
    and runs any side effect (open/copy/notify). Pure branching over the daemon
    protocol and the effects; the only shared state is the log. */
public struct DeepLinkRunner: Sendable {
    private let daemon: any DeepLinkDaemon
    private let effects: any DeepLinkEffects

    public init(client: DaemonClient, effects: any DeepLinkEffects) {
        self.daemon = client
        self.effects = effects
    }

    init(daemon: any DeepLinkDaemon, effects: any DeepLinkEffects) {
        self.daemon = daemon
        self.effects = effects
    }

    public func run(_ link: DeepLink) async throws -> DeepLinkRunResult {
        DirectaLog.deeplink.info("dispatch \(link.verb.rawValue) \(link.server)@\(link.projectSlug)")
        let project = try await resolveProjectPath(link.projectSlug)
        switch link.verb {
        case .ensure:
            let result = try await daemon.ensure(
                EnsureParams(name: link.server, project: project, timeoutSeconds: 60))
            let detail = Self.ensureDetail(result, server: link.server)
            return DeepLinkRunResult(verb: .ensure, projectPath: project, detail: detail)
        case .stop:
            let result = try await daemon.stop(
                ServerTargetParams(name: link.server, project: project))
            return DeepLinkRunResult(
                verb: .stop, projectPath: project, detail: result.server.phase.rawValue)
        case .why:
            let result = try await daemon.why(
                ServerTargetParams(name: link.server, project: project))
            await effects.copyToPasteboard(Self.whySummary(result, server: link.server))
            await effects.notify(
                title: "Why \(link.server)?",
                body: result.rootCause ?? "Diagnosis copied to the clipboard.")
            return DeepLinkRunResult(verb: .why, projectPath: project, detail: result.rootCause)
        case .open:
            let list = try await daemon.statusList(
                project: project, name: link.server, responseTimeoutSeconds: nil)
            guard let server = list.servers.first else {
                /** The lookup only sharpens the hint, so a failed one answers
                    as if no other project had the name. */
                let everywhere = try? await daemon.statusList(
                    project: "", name: link.server,
                    responseTimeoutSeconds: ProjectConfigLoader.notFoundLookupSeconds)
                throw ProjectConfigLoader.serverNotFound(
                    name: link.server, project: project, everywhere: everywhere)
            }
            let target = try resolveOpenURL(server: server, head: link.head)
            await effects.openBrowser(target)
            return DeepLinkRunResult(
                verb: .open, projectPath: project, detail: target.absoluteString)
        }
    }

    private func resolveProjectPath(_ slug: String) async throws -> String {
        let list = try await daemon.statusList(project: "", name: nil, responseTimeoutSeconds: nil)
        var paths: [String] = []
        var seen: Set<String> = []
        for status in list.servers where seen.insert(status.project).inserted {
            paths.append(status.project)
        }
        /** Telling a main checkout from a linked worktree can run `git`. */
        let candidates = paths
        let resolved = await BlockingLane.repository.run {
            DeepLink.resolveProject(slug: slug, against: candidates)
        }
        switch resolved {
        case .success(let path):
            return path
        case .failure(let error):
            DirectaLog.deeplink.error("reject \(slug): \(error.message)")
            throw error
        }
    }

    private func resolveOpenURL(server: ServerStatus, head: String?) throws -> URL {
        let raw: String
        if let head {
            guard let headURL = server.heads?[head] else {
                throw OpenFailure.headNotFound(head: head, server: server)
            }
            raw = headURL
        } else {
            guard let url = server.url else {
                throw OpenFailure.noURL(server: server, code: .notFound)
            }
            raw = url
        }
        guard let url = URL(string: raw) else {
            throw WireError(
                code: .internalError, message: "server '\(server.server)' has an unparseable URL '\(raw)'")
        }
        return url
    }

    /** What a timeout that caught the server still starting says: it is not
        failed, and the command that keeps waiting. Nil for every other
        outcome. Shared by the CLI and deep-link notifications so both carry
        the same wording. */
    public static func stillStartingNote(_ result: EnsureResult, server: String) -> String? {
        guard result.reason == .timeout, result.server.phase == .starting else { return nil }
        return "still starting, not failed; to keep waiting: directa wait \(ShellWord.argument(server)) --timeout <seconds>"
    }

    /** Detail text for an `ensure` deep link: the resulting phase on success,
        or the shortfall reason with `stillStartingNote` when a timeout caught
        the server mid-start. */
    static func ensureDetail(_ result: EnsureResult, server: String) -> String {
        guard let reason = result.reason else { return result.server.phase.rawValue }
        if let note = stillStartingNote(result, server: server) {
            return "fell short: \(reason.rawValue) (\(note))"
        }
        return "fell short: \(reason.rawValue)"
    }

    /** A copy-to-clipboard rendering of the why chain: root cause first, then each
        finding with its evidence indented. */
    static func whySummary(_ result: WhyResult, server: String) -> String {
        var lines: [String] = ["directa why \(server)"]
        if let root = result.rootCause {
            lines.append("root cause: \(root)")
        }
        for finding in result.findings {
            lines.append("\(finding.server) [\(finding.phase.rawValue)]: \(finding.summary)")
            for evidence in finding.evidence {
                lines.append("  \(evidence)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

/** The two ways opening a server's URL fails for want of something to open,
    shared by `directa open` and the `open` deep link. The hint is a literal
    command where one helps; the detail a reader needs is in the message. */
public enum OpenFailure {
    /** The server has no head by that name: `directa status <server> --json`
        lists the heads it has, and the message names them. */
    public static func headNotFound(head: String, server: ServerStatus) -> WireError {
        let known = (server.heads ?? [:]).keys.sorted().joined(separator: ", ")
        let detail = known.isEmpty ? "this server declares no heads" : "known heads: \(known)"
        return WireError(
            code: .notFound,
            hint: "run: directa status \(ShellWord.argument(server.server)) --json",
            message: "no head named '\(head)' on \(server.server); \(detail)")
    }

    /** No command adds a URL to a server, so there is no hint: the message
        names the devservers.json edit. */
    public static func noURL(server: ServerStatus, code: WireErrorCode) -> WireError {
        WireError(
            code: code,
            message:
                "\(server.server) has no URL to open (no port declared and no url configured); add a port, url, or heads to \(server.server) in devservers.json"
        )
    }
}
