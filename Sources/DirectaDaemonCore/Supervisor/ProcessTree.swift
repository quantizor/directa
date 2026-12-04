import Darwin
import DirectaKit
import Foundation

public struct ProcessIdentity: Codable, Hashable, Sendable, Equatable {
    public let pid: pid_t
    public let startMicroseconds: suseconds_t
    public let startSeconds: time_t
    public let uniqueID: UInt64?

    public init(
        pid: pid_t, startMicroseconds: suseconds_t, startSeconds: time_t, uniqueID: UInt64?
    ) {
        self.pid = pid
        self.startMicroseconds = startMicroseconds
        self.startSeconds = startSeconds
        self.uniqueID = uniqueID
    }

    init(_ info: kinfo_proc, uniqueID: UInt64?) {
        self.pid = info.kp_proc.p_pid
        self.startMicroseconds = info.kp_proc.p_starttime.tv_usec
        self.startSeconds = info.kp_proc.p_starttime.tv_sec
        self.uniqueID = uniqueID
    }

    public var wallClockStart: Date {
        Date(timeIntervalSince1970: TimeInterval(startSeconds) + TimeInterval(startMicroseconds) / 1_000_000)
    }
}

public enum DescendantsResult: Sendable, Equatable {
    case failed(errno: Int32)
    case ok([ProcessIdentity])

    public var identities: [ProcessIdentity] {
        switch self {
        case .failed: []
        case .ok(let ids): ids
        }
    }

    public var pids: [pid_t] { identities.map(\.pid) }
}

public enum ProcessTree {
    public static func descendants(of pid: pid_t) -> DescendantsResult {
        fetchProcessTable().map { descendants(of: pid, in: $0) }
    }

    private static func descendants(of pid: pid_t, in table: [TableRow]) -> [ProcessIdentity] {
        var childrenByParent: [pid_t: [TableRow]] = [:]
        for row in table {
            childrenByParent[row.parent, default: []].append(row)
        }
        var found: [ProcessIdentity] = []
        var queue: [pid_t] = [pid]
        while let parent = queue.popLast() {
            for child in childrenByParent[parent] ?? [] where child.pid != parent {
                found.append(child.identity)
                queue.append(child.pid)
            }
        }
        return found
    }

    public static func sessionMembers(of leader: pid_t) -> DescendantsResult {
        guard sweepsSession(of: leader) else { return .ok([]) }
        return fetchProcessTable().map { sessionMembers(of: leader, in: $0) }
    }

    private static func sweepsSession(of leader: pid_t) -> Bool {
        leader > 0 && leader != getsid(getpid())
    }

    private static func sessionMembers(of leader: pid_t, in table: [TableRow]) -> [ProcessIdentity] {
        guard sweepsSession(of: leader) else { return [] }
        let mine = getpid()
        return table.filter { row in
            row.pid != leader && row.pid != mine && getsid(row.pid) == leader
        }.map(\.identity)
    }

    public struct LineageRow: Equatable, Sendable {
        public let parentUniqueID: UInt64
        public let process: ProcessIdentity

        public init(parentUniqueID: UInt64, process: ProcessIdentity) {
            self.parentUniqueID = parentUniqueID
            self.process = process
        }
    }

    public static func lineage(
        of seeds: Set<UInt64>, in rows: [LineageRow], daemon: UInt64
    ) -> [ProcessIdentity] {
        var byUniqueID: [UInt64: LineageRow] = [:]
        var childrenByParent: [UInt64: [LineageRow]] = [:]
        for row in rows {
            guard let id = row.process.uniqueID else { continue }
            byUniqueID[id] = row
            childrenByParent[row.parentUniqueID, default: []].append(row)
        }
        var refused: Set<UInt64> = [0, daemon]
        var cursor = daemon
        while let row = byUniqueID[cursor], !refused.contains(row.parentUniqueID) {
            refused.insert(row.parentUniqueID)
            cursor = row.parentUniqueID
        }
        var queue = Array(seeds.subtracting(refused))
        var seen = refused.union(queue)
        var found: [ProcessIdentity] = []
        while let parent = queue.popLast() {
            for child in childrenByParent[parent] ?? [] {
                guard let id = child.process.uniqueID, !seen.contains(id) else { continue }
                seen.insert(id)
                found.append(child.process)
                queue.append(id)
            }
        }
        return found
    }

    public static func lineageMembers(of seeds: Set<UInt64>) -> DescendantsResult {
        guard !seeds.isEmpty else { return .ok([]) }
        return fetchProcessTable().map { lineageMembers(of: seeds, in: $0) }
    }

    private static func lineageMembers(of seeds: Set<UInt64>, in table: [TableRow]) -> [ProcessIdentity] {
        guard !seeds.isEmpty, let daemon = ProcessUniqueIDs.read(of: getpid())?.process else {
            return []
        }
        let rows = table.compactMap { row -> LineageRow? in
            guard let ids = ProcessUniqueIDs.read(of: row.pid) else { return nil }
            return LineageRow(parentUniqueID: ids.parent, process: row.identity(uniqueID: ids.process))
        }
        let daemonSession = getsid(getpid())
        return lineage(of: seeds, in: rows, daemon: daemon).filter { getsid($0.pid) != daemonSession }
    }

    public static func shouldSignal(snapshotted: ProcessIdentity, live: ProcessIdentity?) -> Bool {
        guard let live else { return false }
        return snapshotted == live
    }

    public static func startTimeConsistent(
        processStart: Date, persistedStartedAt: Date?, tolerance: TimeInterval = 10
    ) -> Bool {
        guard let persistedStartedAt else { return true }
        return processStart <= persistedStartedAt.addingTimeInterval(tolerance)
    }

    public static func provenIdentity(pid: Int?, startedAt: Date?) -> ProcessIdentity? {
        guard let narrow = pid.flatMap(narrowed), let identity = identity(of: narrow),
            startTimeConsistent(processStart: identity.wallClockStart, persistedStartedAt: startedAt)
        else { return nil }
        return identity
    }

    public static func allocation(forProbedBytes probed: Int) -> (capacity: Int, byteCount: Int) {
        let stride = MemoryLayout<kinfo_proc>.stride
        guard probed > 0, stride > 0 else { return (0, 0) }
        let withHeadroom = probed + probed / 8
        let capacity = max(1, (withHeadroom + stride - 1) / stride)
        return (capacity, capacity * stride)
    }

    public static func signalTree(
        descendants: [ProcessIdentity], rootIdentity: ProcessIdentity?, signal: Int32
    ) {
        let groupLeader = rootIdentity.flatMap { root in
            shouldSignal(snapshotted: root, live: identity(of: root.pid)) ? root.pid : nil
        }
        if let groupLeader {
            kill(-groupLeader, signal)
        }
        for identity in descendants {
            guard shouldSignal(snapshotted: identity, live: self.identity(of: identity.pid)) else {
                continue
            }
            if groupLeader == nil || getpgid(identity.pid) != groupLeader {
                kill(identity.pid, signal)
            }
        }
    }

    public static func liveDescendants(
        rootPid: pid_t, rootIdentity: ProcessIdentity?, snapshot: [ProcessIdentity],
        priorCandidates: [ProcessIdentity] = []
    ) -> [ProcessIdentity] {
        var byPid: [pid_t: ProcessIdentity] = [:]
        for identity in priorCandidates { byPid[identity.pid] = identity }
        for identity in snapshot { byPid[identity.pid] = identity }
        let table: [TableRow]
        switch fetchProcessTable() {
        case .failed(let errno):
            DirectaLog.supervisor.error(
                "teardown of pid \(rootPid) could not read the process table (errno \(errno)); signaling only the descendants recorded earlier")
            return Array(byPid.values)
        case .ok(let rows):
            table = rows
        }
        let wearer = identity(of: rootPid)
        if rootIdentity == nil || wearer == nil || wearer == rootIdentity {
            for identity in descendants(of: rootPid, in: table) { byPid[identity.pid] = identity }
            for identity in sessionMembers(of: rootPid, in: table) { byPid[identity.pid] = identity }
        }
        var seeds = Set(byPid.values.compactMap(\.uniqueID))
        if let rootUniqueID = rootIdentity?.uniqueID { seeds.insert(rootUniqueID) }
        for identity in lineageMembers(of: seeds, in: table) { byPid[identity.pid] = identity }
        return Array(byPid.values)
    }

    struct TableRow: Sendable {
        let parent: pid_t
        let pid: pid_t
        let startMicroseconds: suseconds_t
        let startSeconds: time_t

        func identity(uniqueID: UInt64?) -> ProcessIdentity {
            ProcessIdentity(
                pid: pid, startMicroseconds: startMicroseconds, startSeconds: startSeconds,
                uniqueID: uniqueID)
        }

        var identity: ProcessIdentity {
            identity(uniqueID: ProcessUniqueIDs.read(of: pid)?.process)
        }
    }

    private enum TableResult {
        case failed(errno: Int32)
        case ok([TableRow])

        func map(_ sweep: ([TableRow]) -> [ProcessIdentity]) -> DescendantsResult {
            switch self {
            case .failed(let errno): .failed(errno: errno)
            case .ok(let table): .ok(sweep(table))
            }
        }
    }

    private static func fetchProcessTable() -> TableResult {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL]
        for _ in 0..<8 {
            var probed = 0
            guard sysctl(&mib, 3, nil, &probed, nil, 0) == 0, probed > 0 else {
                return .failed(errno: errno)
            }
            let plan = allocation(forProbedBytes: probed)
            var buffer = [kinfo_proc](repeating: kinfo_proc(), count: plan.capacity)
            var length = plan.byteCount
            let status = buffer.withUnsafeMutableBufferPointer { ptr -> Int32 in
                sysctl(&mib, 3, ptr.baseAddress, &length, nil, 0)
            }
            if status == 0 {
                let count = length / MemoryLayout<kinfo_proc>.stride
                let rows = buffer.prefix(count).map { info in
                    TableRow(
                        parent: info.kp_eproc.e_ppid, pid: info.kp_proc.p_pid,
                        startMicroseconds: info.kp_proc.p_starttime.tv_usec,
                        startSeconds: info.kp_proc.p_starttime.tv_sec)
                }
                return .ok(rows)
            }
            if errno == ENOMEM { continue }
            return .failed(errno: errno)
        }
        return .failed(errno: ENOMEM)
    }

    public static func narrowed(_ pid: Int) -> pid_t? {
        guard let narrow = pid_t(exactly: pid), narrow > 0 else { return nil }
        return narrow
    }

    public static func isAlive(_ pid: Int) -> Bool {
        guard let narrow = narrowed(pid) else { return false }
        return kill(narrow, 0) == 0
    }

    public static func identity(of pid: pid_t) -> ProcessIdentity? {
        guard let info = processInfo(of: pid) else { return nil }
        return ProcessIdentity(info, uniqueID: ProcessUniqueIDs.read(of: pid)?.process)
    }

    public static func isRunning(_ identity: ProcessIdentity) -> Bool {
        guard let info = processInfo(of: identity.pid), Int32(info.kp_proc.p_stat) != SZOMB else {
            return false
        }
        return ProcessIdentity(info, uniqueID: ProcessUniqueIDs.read(of: identity.pid)?.process)
            == identity
    }

    public static func awaitExit(of identities: [ProcessIdentity], within bound: Duration) async
        -> [ProcessIdentity]
    {
        let deadline = ContinuousClock.now.advanced(by: bound)
        var remaining = identities.filter(isRunning)
        while !remaining.isEmpty, ContinuousClock.now < deadline {
            try? await Task.sleep(for: awaitExitPollInterval)
            remaining = remaining.filter(isRunning)
        }
        return remaining
    }

    private static let awaitExitPollInterval = Duration.milliseconds(25)

    static func partition(
        roots: [pid_t], rows: [TableRow], sessionOf: (pid_t) -> pid_t, daemon: pid_t
    ) -> [pid_t: pid_t] {
        var rootByPid: [pid_t: pid_t] = [:]
        var queue: [pid_t] = []
        for root in roots where root > 0 && rootByPid[root] == nil {
            rootByPid[root] = root
            queue.append(root)
        }
        guard !queue.isEmpty else { return [:] }

        var childrenByParent: [pid_t: [pid_t]] = [:]
        childrenByParent.reserveCapacity(rows.count)
        for row in rows where row.pid != row.parent {
            childrenByParent[row.parent, default: []].append(row.pid)
        }
        var cursor = 0
        while cursor < queue.count {
            let parent = queue[cursor]
            cursor += 1
            guard let root = rootByPid[parent] else { continue }
            for child in childrenByParent[parent] ?? [] where rootByPid[child] == nil {
                rootByPid[child] = root
                queue.append(child)
            }
        }

        let daemonSession = sessionOf(daemon)
        let sessionRoots = Set(rootByPid.keys.filter { rootByPid[$0] == $0 && $0 != daemonSession })
        guard !sessionRoots.isEmpty else { return rootByPid }

        for row in rows where row.pid != daemon && rootByPid[row.pid] == nil {
            let session = sessionOf(row.pid)
            if sessionRoots.contains(session) {
                rootByPid[row.pid] = session
            }
        }
        return rootByPid
    }

    public static func partitionByRoot(of roots: [pid_t]) -> [pid_t: pid_t]? {
        guard case .ok(let table) = fetchProcessTable() else { return nil }
        return partition(roots: roots, rows: table, sessionOf: { getsid($0) }, daemon: getpid())
    }

    public static func ancestorPids(of pid: pid_t, maxDepth: Int = 64) -> [pid_t] {
        guard pid > 1 else { return [] }
        var chain: [pid_t] = []
        var seen: Set<pid_t> = [pid]
        var current = pid
        for _ in 0..<max(1, maxDepth) {
            guard let info = bsdInfo(of: current) else { break }
            let parent = pid_t(info.pbi_ppid)
            guard parent > 1, !seen.contains(parent) else { break }
            chain.append(parent)
            seen.insert(parent)
            current = parent
        }
        return chain
    }

    public static func isStopped(_ pid: pid_t) -> Bool {
        guard pid > 0, let info = bsdInfo(of: pid) else { return false }
        return Int32(info.pbi_status) == SSTOP
    }

    private static func bsdInfo(of pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let filled = withUnsafeMutableBytes(of: &info) { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return 0 }
            return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, base, size)
        }
        return filled == size ? info : nil
    }

    private static func processInfo(of pid: pid_t) -> kinfo_proc? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var length = MemoryLayout<kinfo_proc>.stride
        var info = kinfo_proc()
        guard sysctl(&mib, 4, &info, &length, nil, 0) == 0, length >= MemoryLayout<kinfo_proc>.stride
        else { return nil }
        return info.kp_proc.p_pid == pid ? info : nil
    }
}
