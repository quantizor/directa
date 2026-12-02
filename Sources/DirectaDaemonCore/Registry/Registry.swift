import DirectaKit
import Foundation

/** Persisted registry: which projects and servers exist, and whether the project's
    committed config has been trusted. */
public struct RegistryFile: Codable, Sendable {
    public var projects: [String: RegisteredProject]

    public init(projects: [String: RegisteredProject] = [:]) {
        self.projects = projects
    }
}

public struct RegisteredProject: Codable, Sendable {
    public var servers: [String: ServerSpec]
    public var trusted: Bool

    public init(servers: [String: ServerSpec] = [:], trusted: Bool = false) {
        self.servers = servers
        self.trusted = trusted
    }
}

/** Persisted last-known runtime state per server; survives daemon restarts and
    powers crash forensics + recovery. */
public struct StateFile: Codable, Sendable {
    public var servers: [String: PersistedServerState]

    public init(servers: [String: PersistedServerState] = [:]) {
        self.servers = servers
    }
}

/** Where a tailer stopped in one spool file: the spool's identity (device and
    inode, so a replaced file is told from the one the tailer read), the byte
    offset of the first spool byte not yet in the structured log, and whether
    the framer was discarding the remainder of a cut line at pause time.
    `discarding` is optional so older state files keep parsing. */
public struct SpoolPosition: Codable, Equatable, Sendable {
    public var bytesRead: UInt64
    public var device: Int
    public var discarding: Bool?
    public var inode: UInt64

    public init(bytesRead: UInt64, device: Int, discarding: Bool? = nil, inode: UInt64) {
        self.bytesRead = bytesRead
        self.device = device
        self.discarding = discarding
        self.inode = inode
    }
}

/** The position of a run's two spool tailers, recorded when a daemon hands
    its servers to the next one. */
public struct SpoolPositions: Codable, Equatable, Sendable {
    public var err: SpoolPosition?
    public var out: SpoolPosition?

    public init(err: SpoolPosition? = nil, out: SpoolPosition? = nil) {
        self.err = err
        self.out = out
    }
}

public struct PersistedServerState: Codable, Sendable {
    /** Sibling-rebind assignment; optional so older state files keep parsing. */
    public var boundPort: Int?
    /** Error-stream tally from the last run, so a daemon restart does not erase
        the forensics an agent needs to understand why a server is down.
        Optional so state files written before this field existed keep parsing. */
    public var errorSummary: ErrorSummary?
    public var lastExit: LastExit?
    public var phase: ServerPhase
    public var pid: Int?
    /** Intent to have this server up across a machine reboot. Set on every
        start/ensure; cleared only by a deliberate user stop (directa stop/down).
        A launchd SIGTERM drain (machine shutdown) preserves it, so the next
        boot's recoverAtStartup brings the server back. Optional so state files
        written before this field existed keep parsing. */
    public var resumeOnBoot: Bool?
    public var spawnError: SpawnError?
    /** Where each spool tailer stopped when the daemon handed this run to its
        successor, so the adopting daemon ingests what the child wrote during
        the bounce. Valid for the next adoption only: the adopting daemon and
        every fresh start clear it. Optional so state files written before
        this field existed keep parsing. */
    public var spoolPositions: SpoolPositions?
    public var startedAt: Date?
    /** Consecutive self-exits shaped like an interactive-auth stall (nonzero,
        bounded lifetime, never health-verified a bind). Two or more is what
        status surfaces as `blockedOn`. Optional so state files written before
        this field existed keep parsing. */
    public var stallStreak: Int?
    /** Last terminal spool lines for `why` after ensure truncate / rehydrate. */
    public var terminalEvidence: [String]?

    public init(
        boundPort: Int? = nil,
        errorSummary: ErrorSummary? = nil,
        lastExit: LastExit? = nil,
        phase: ServerPhase = .stopped,
        pid: Int? = nil,
        resumeOnBoot: Bool? = nil,
        spawnError: SpawnError? = nil,
        spoolPositions: SpoolPositions? = nil,
        startedAt: Date? = nil,
        stallStreak: Int? = nil,
        terminalEvidence: [String]? = nil
    ) {
        self.boundPort = boundPort
        self.errorSummary = errorSummary
        self.lastExit = lastExit
        self.phase = phase
        self.pid = pid
        self.resumeOnBoot = resumeOnBoot
        self.spawnError = spawnError
        self.spoolPositions = spoolPositions
        self.startedAt = startedAt
        self.stallStreak = stallStreak
        self.terminalEvidence = terminalEvidence
    }
}

/** Owner of registry.json and state.json. Loads defensively (quarantine on parse
    failure), writes atomically (temp + fsync + rename). */
public actor Registry {
    private let paths: DirectaPaths
    private var registry: RegistryFile
    /** Per normalized server id, the writers `retireState` retired. In memory
        only: a restart starts empty, and every supervisor it creates has a new
        writer. */
    private(set) var retiredWriters: [String: Set<UUID>] = [:]
    private var state: StateFile

    public init(paths: DirectaPaths) {
        self.paths = paths
        self.registry = AtomicFile.loadDefensively(RegistryFile.self, from: paths.registryFile) ?? RegistryFile()
        self.state = AtomicFile.loadDefensively(StateFile.self, from: paths.stateFile) ?? StateFile()
    }

    public func allProjects() -> [String] {
        registry.projects.keys.sorted()
    }

    public func project(_ path: String) -> RegisteredProject? {
        registry.projects[canonicalKey(path)]
    }

    /** The canonical project key for `path`: itself when already a recorded
        key (recorded keys are canonical, and canonicalizing reads the disk, so
        a hit skips it), else canonicalized once, so a non-canonical spelling of
        a recorded project (a `/var` link of `/private/var`) resolves to the
        recorded key. */
    public func canonicalKey(_ path: String) -> String {
        registry.projects[path] != nil ? path : Self.normalize(path)
    }

    public func register(project: String, spec: ServerSpec) throws {
        let project = Self.normalize(project)
        var entry = registry.projects[project] ?? RegisteredProject()
        entry.servers[spec.name] = spec
        registry.projects[project] = entry
        try persistRegistry()
    }

    public func spec(project: String, name: String) -> ServerSpec? {
        registry.projects[canonicalKey(project)]?.servers[name]
    }

    public func specs(project: String) -> [ServerSpec] {
        (registry.projects[canonicalKey(project)]?.servers ?? [:]).values.sorted {
            $0.name < $1.name
        }
    }

    public func isTrusted(project: String) -> Bool {
        registry.projects[canonicalKey(project)]?.trusted ?? false
    }

    public func setTrusted(project: String) throws {
        let project = Self.normalize(project)
        var entry = registry.projects[project] ?? RegisteredProject()
        entry.trusted = true
        registry.projects[project] = entry
        try persistRegistry()
    }

    /** Drops one ad hoc server. A project row also carries recorded trust for
        its committed devservers.json, independent of whether any ad hoc server
        is registered there, so the row is only ever dropped once both the ad
        hoc servers and trust are gone: a project trusted through a committed
        server (`setTrusted`) must survive losing its last, or only, ad hoc
        entry. Removing a name this project never registered ad hoc (including
        one that exists solely in committed config) is a no-op; the caller is
        expected to check `spec(project:name:)` first and surface its own
        not-found error, since an ad hoc registry miss is not this type's to
        report. */
    public func unregister(project: String, name: String) throws {
        let project = Self.normalize(project)
        guard registry.projects[project]?.servers[name] != nil else { return }
        registry.projects[project]?.servers[name] = nil
        if let entry = registry.projects[project], entry.servers.isEmpty, !entry.trusted {
            registry.projects[project] = nil
        }
        try persistRegistry()
    }

    /** Drop a project entirely (trust + ad-hoc servers). Used when the checkout
        path is gone so the registry stops claiming it. */
    public func removeProject(_ path: String) throws {
        let project = Self.normalize(path)
        guard registry.projects[project] != nil else { return }
        registry.projects[project] = nil
        try persistRegistry()
    }

    public func persistedState(serverID: String) -> PersistedServerState? {
        state.servers[Self.normalizeServerID(serverID)]
    }

    public func allPersistedState() -> [String: PersistedServerState] {
        state.servers
    }

    /** Who is writing a state row. */
    public enum StateWriter: Sendable {
        /** The router's own bookkeeping, never refused. */
        case router
        /** A supervisor, by its `ServerSupervisor.writerID`. */
        case supervisor(UUID)
    }

    /** A no-op for a supervisor `retireState` retired for this id, including
        when the row is missing: a dropped supervisor's late write must not
        recreate a row its removal settled. Every other writer, a later
        supervisor for the same id included, goes through. */
    public func updateState(
        serverID: String, writer: StateWriter, _ mutate: (inout PersistedServerState) -> Void
    ) throws {
        let serverID = Self.normalizeServerID(serverID)
        if case .supervisor(let id) = writer, retiredWriters[serverID]?.contains(id) == true { return }
        var entry = state.servers[serverID] ?? PersistedServerState()
        mutate(&entry)
        state.servers[serverID] = entry
        try persistState()
    }

    /** Settles a removed server's row as `final` and retires `writer` for that
        id, in one turn on this actor. For a server whose stop never finished
        before its supervisor was dropped: that supervisor's `recordOutcome`
        can still land afterward. Both take effect in memory before the save,
        so a save that throws still refuses the late write. `removeState`
        still deletes a retired row. */
    public func retireState(serverID: String, final: PersistedServerState, writer: UUID) throws {
        let serverID = Self.normalizeServerID(serverID)
        retiredWriters[serverID, default: []].insert(writer)
        state.servers[serverID] = final
        try persistState()
    }

    /** Drop a state row whose server no longer exists in config or the registry
        (rename / delete). Keeps recoverAtStartup from re-visiting ghosts. */
    public func removeState(serverID: String) throws {
        let serverID = Self.normalizeServerID(serverID)
        guard state.servers[serverID] != nil else { return }
        state.servers[serverID] = nil
        try persistState()
    }

    /** Drop every state row whose project prefix matches (discarded checkout). */
    public func removeState(forProject path: String) throws {
        let prefix = "\(Self.normalize(path))::"
        let keys = state.servers.keys.filter { $0.hasPrefix(prefix) }
        guard !keys.isEmpty else { return }
        for key in keys {
            state.servers[key] = nil
        }
        try persistState()
    }

    private static func normalize(_ project: String) -> String {
        canonicalProjectPath(project)
    }

    private static func normalizeServerID(_ id: String) -> String {
        guard let parsed = parseServerID(id) else { return id }
        return serverID(project: canonicalProjectPath(parsed.project), name: parsed.name)
    }

    private func persistRegistry() throws {
        try AtomicFile.write(JSONCoding.encoder().encode(registry), to: paths.registryFile)
    }

    private func persistState() throws {
        try AtomicFile.write(JSONCoding.encoder().encode(state), to: paths.stateFile)
    }
}
