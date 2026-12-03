import Darwin
import DirectaKit
import Foundation

/** Point-in-time machine readings consumed by `BudgetCoordinator` and
    `BudgetPolicy.schedule`. */
public struct BudgetSystemSnapshot: Equatable, Sendable {
    public var cpuCount: Int
    public var devServerRssMb: Int
    public var freeDiskMb: Int?
    public var levelPercent: Int?
    public var physicalMemoryBytes: UInt64

    public init(
        cpuCount: Int,
        devServerRssMb: Int,
        freeDiskMb: Int?,
        levelPercent: Int?,
        physicalMemoryBytes: UInt64
    ) {
        self.cpuCount = cpuCount
        self.devServerRssMb = devServerRssMb
        self.freeDiskMb = freeDiskMb
        self.levelPercent = levelPercent
        self.physicalMemoryBytes = physicalMemoryBytes
    }
}

/** Injectable platform probes for `BudgetCoordinator`. Production uses Darwin
    syscalls on `BlockingLane.system`; tests inject deterministic values. */
public struct BudgetProbes: Sendable {
    public var ancestorPids: @Sendable (pid_t) async -> [pid_t]
    public var cpuCount: @Sendable () -> Int
    public var devServerFootprintMb: @Sendable () async -> Int
    public var freeDiskMb: @Sendable () async -> Int?
    public var isProcessStopped: @Sendable (pid_t) async -> Bool
    public var isRegisteredProject: @Sendable (String) async -> Bool
    public var memoryStatusLevel: @Sendable () async -> Int?
    public var now: @Sendable () -> Date
    public var physicalMemoryBytes: @Sendable () -> UInt64
    /** Synchronous because admission records a holder inside the actor's
        scheduling pass, which must not suspend between choosing a lease and
        granting it; the live read is one `sysctl` and one `proc_pidinfo`. */
    public var processIdentity: @Sendable (pid_t) -> ProcessIdentity?
    public var rssCacheTTL: Duration
    public var tickerInterval: Duration
    public var waitLineInterval: TimeInterval

    public init(
        ancestorPids: @escaping @Sendable (pid_t) async -> [pid_t],
        cpuCount: @escaping @Sendable () -> Int,
        devServerFootprintMb: @escaping @Sendable () async -> Int,
        freeDiskMb: @escaping @Sendable () async -> Int?,
        isProcessStopped: @escaping @Sendable (pid_t) async -> Bool,
        isRegisteredProject: @escaping @Sendable (String) async -> Bool = { _ in false },
        memoryStatusLevel: @escaping @Sendable () async -> Int?,
        now: @escaping @Sendable () -> Date = { Date() },
        physicalMemoryBytes: @escaping @Sendable () -> UInt64,
        processIdentity: @escaping @Sendable (pid_t) -> ProcessIdentity? = { ProcessTree.identity(of: $0) },
        rssCacheTTL: Duration = .seconds(2),
        tickerInterval: Duration = .seconds(2),
        waitLineInterval: TimeInterval = BudgetPolicy.waitLineIntervalSeconds
    ) {
        self.ancestorPids = ancestorPids
        self.cpuCount = cpuCount
        self.devServerFootprintMb = devServerFootprintMb
        self.freeDiskMb = freeDiskMb
        self.isProcessStopped = isProcessStopped
        self.isRegisteredProject = isRegisteredProject
        self.memoryStatusLevel = memoryStatusLevel
        self.now = now
        self.physicalMemoryBytes = physicalMemoryBytes
        self.processIdentity = processIdentity
        self.rssCacheTTL = rssCacheTTL
        self.tickerInterval = tickerInterval
        self.waitLineInterval = waitLineInterval
    }

    /** Live macOS probes using Darwin syscalls (`sysctlbyname`, `statfs`,
        `proc_pidinfo`, `proc_pid_rusage`) with blocking work dispatched onto
        `BlockingLane.system`. */
    public static func live(
        dataDir: URL,
        devServerRootPids: @escaping @Sendable () async -> [pid_t],
        isRegisteredProject: @escaping @Sendable (String) async -> Bool = { _ in false }
    ) -> BudgetProbes {
        let diskPath = dataDir.path
        return BudgetProbes(
            ancestorPids: { pid in
                await BlockingLane.system.run {
                    ProcessTree.ancestorPids(of: pid)
                }
            },
            cpuCount: { ProcessInfo.processInfo.activeProcessorCount },
            devServerFootprintMb: {
                let roots = await devServerRootPids()
                guard !roots.isEmpty else { return 0 }
                return await BlockingLane.system.run {
                    Self.sampleFootprintMb(roots: roots)
                }
            },
            freeDiskMb: {
                await BlockingLane.system.run {
                    Self.readFreeDiskMb(at: diskPath)
                }
            },
            isProcessStopped: { pid in
                await BlockingLane.system.run {
                    ProcessTree.isStopped(pid)
                }
            },
            isRegisteredProject: isRegisteredProject,
            memoryStatusLevel: {
                await BlockingLane.system.run {
                    Self.readMemoryStatusLevel()
                }
            },
            physicalMemoryBytes: { ProcessInfo.processInfo.physicalMemory })
    }

    /** Reads `kern.memorystatus_level` (0..100) directly via `sysctlbyname`. */
    public static func readMemoryStatusLevel() -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_level", &value, &size, nil, 0) == 0 else {
            return nil
        }
        guard value >= 0, value <= 100 else { return nil }
        return Int(value)
    }

    /** Reads available disk space in MB for `path` via `statfs`. */
    public static func readFreeDiskMb(at path: String) -> Int? {
        var stats = statfs()
        guard statfs(path, &stats) == 0 else { return nil }
        let bytes = UInt64(stats.f_bavail) &* UInt64(stats.f_bsize)
        return Int(bytes / 1_048_576)
    }

    /** Single-pass physical footprint (`ri_phys_footprint`) sum in MB across
        all live dev-server roots and their descendants/session members. */
    public static func sampleFootprintMb(roots: [pid_t]) -> Int {
        let pids = ProcessTree.descendantAndSessionPids(of: roots)
        var totalBytes: UInt64 = 0
        for pid in pids {
            var usage = rusage_info_v6()
            let rc = withUnsafeMutablePointer(to: &usage) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
                }
            }
            if rc == 0 {
                totalBytes &+= usage.ri_phys_footprint
            }
        }
        return Int(totalBytes / 1_048_576)
    }
}
