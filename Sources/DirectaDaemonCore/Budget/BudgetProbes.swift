import Darwin
import DirectaKit
import Foundation

/** How often `BudgetCoordinator` samples the Mac and how long a sample stays
    fresh. */
public struct BudgetCadence: Equatable, Sendable {
    /** How old a sample may be before `budget.status` and an idle acquire
        take a new one. */
    public var statusReuse: Duration
    /** Between samples while only warmed leases are live. */
    public var steady: Duration
    /** Between samples while a lease warms up or a waiter is queued. */
    public var warming: Duration

    public init(
        statusReuse: Duration = .seconds(1),
        steady: Duration = .seconds(5),
        warming: Duration = .seconds(1)
    ) {
        self.statusReuse = statusReuse
        self.steady = steady
        self.warming = warming
    }
}

/** What one footprint pass saw of the processes under the roots it was asked
    about. A root with no entry in `identities` was not running. A running root
    with no entry in `megabytes` could not be measured (the process table was
    unreadable), which is not the same as measuring zero. */
public struct BudgetFootprints: Equatable, Sendable {
    public var identities: [pid_t: ProcessIdentity]
    public var megabytes: [pid_t: Int]

    public init(identities: [pid_t: ProcessIdentity] = [:], megabytes: [pid_t: Int] = [:]) {
        self.identities = identities
        self.megabytes = megabytes
    }
}

/** Cumulative virtual memory counters from one `host_statistics64` read, in
    pages of `pageBytes`. */
struct BudgetVirtualMemory: Equatable, Sendable {
    var compressorPages: UInt64
    var internalPages: UInt64
    var pageBytes: UInt64
    var purgeablePages: UInt64
    var swapins: UInt64
    var swapouts: UInt64
    var wiredPages: UInt64

    /** (wired + internal - purgeable + compressor) pages in MB. */
    var occupiedMb: Int {
        let pages = wiredPages &+ internalPages &+ compressorPages
        let occupiedPages = pages > purgeablePages ? pages - purgeablePages : 0
        return Int(occupiedPages &* pageBytes / 1_048_576)
    }

    /** Cumulative bytes swapped in and out. */
    var swapTrafficBytes: UInt64 {
        (swapins &+ swapouts) &* pageBytes
    }
}

/** Injectable platform probes for `BudgetCoordinator`. Production uses Darwin
    syscalls on `BlockingLane.system`; tests inject deterministic values. */
public struct BudgetProbes: Sendable {
    public var ancestorPids: @Sendable (pid_t) async -> [pid_t]
    public var cadence: BudgetCadence
    public var daemonPid: pid_t
    public var devServerRootPids: @Sendable () async -> [pid_t]
    public var footprints: @Sendable (_ devServerRoots: [pid_t], _ leaseRoots: [pid_t]) async -> BudgetFootprints
    public var isProcessStopped: @Sendable (pid_t) async -> Bool
    public var isRegisteredProject: @Sendable (String) async -> Bool
    public var machineSample: @Sendable () async -> BudgetMachineSample
    public var now: @Sendable () -> Date
    /** Synchronous because admission records a holder and a root inside the
        actor's scheduling pass, which must not suspend between choosing a
        lease and granting it; the live read is one `sysctl` and one
        `proc_pidinfo`. */
    public var processIdentity: @Sendable (pid_t) -> ProcessIdentity?
    public var waitLineInterval: TimeInterval

    public init(
        ancestorPids: @escaping @Sendable (pid_t) async -> [pid_t],
        cadence: BudgetCadence = BudgetCadence(),
        daemonPid: pid_t = getpid(),
        devServerRootPids: @escaping @Sendable () async -> [pid_t] = { [] },
        footprints: @escaping @Sendable (_ devServerRoots: [pid_t], _ leaseRoots: [pid_t]) async -> BudgetFootprints,
        isProcessStopped: @escaping @Sendable (pid_t) async -> Bool,
        isRegisteredProject: @escaping @Sendable (String) async -> Bool = { _ in false },
        machineSample: @escaping @Sendable () async -> BudgetMachineSample,
        now: @escaping @Sendable () -> Date = { Date() },
        processIdentity: @escaping @Sendable (pid_t) -> ProcessIdentity? = { ProcessTree.identity(of: $0) },
        waitLineInterval: TimeInterval = BudgetPolicy.waitLineIntervalSeconds
    ) {
        self.ancestorPids = ancestorPids
        self.cadence = cadence
        self.daemonPid = daemonPid
        self.devServerRootPids = devServerRootPids
        self.footprints = footprints
        self.isProcessStopped = isProcessStopped
        self.isRegisteredProject = isRegisteredProject
        self.machineSample = machineSample
        self.now = now
        self.processIdentity = processIdentity
        self.waitLineInterval = waitLineInterval
    }

    /** Live macOS probes using Darwin syscalls (`host_statistics64`,
        `host_statistics`, `statfs`, `proc_pid_rusage`) with blocking work
        dispatched onto `BlockingLane.system`. */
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
            devServerRootPids: devServerRootPids,
            footprints: { devServerRoots, leaseRoots in
                await BlockingLane.system.run {
                    readFootprints(devServerRoots: devServerRoots, leaseRoots: leaseRoots)
                }
            },
            isProcessStopped: { pid in
                await BlockingLane.system.run {
                    ProcessTree.isStopped(pid)
                }
            },
            isRegisteredProject: isRegisteredProject,
            machineSample: {
                await BlockingLane.system.run {
                    readMachineSample(at: Date(), diskPath: diskPath)
                }
            })
    }

    /** One read of the whole Mac: memory counters, CPU ticks, the pressure
        level, and free space on `diskPath`'s volume. A read that fails leaves
        its fields nil. */
    static func readMachineSample(at now: Date, diskPath: String) -> BudgetMachineSample {
        let memory = readVirtualMemory()
        return BudgetMachineSample(
            at: now,
            cpuTicks: readCpuTicks(),
            freeDiskMb: readFreeDiskMb(at: diskPath),
            occupiedMb: memory?.occupiedMb,
            physicalMb: BudgetPolicy.physicalMemoryMb(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory),
            pressureLevel: MemoryPressure.level().map(Int.init),
            swapTrafficBytes: memory?.swapTrafficBytes)
    }

    private static let hostPort = mach_host_self()

    private static let pageBytes: vm_size_t? = {
        var pageBytes: vm_size_t = 0
        guard host_page_size(hostPort, &pageBytes) == KERN_SUCCESS, pageBytes > 0 else { return nil }
        return pageBytes
    }()

    static func readVirtualMemory() -> BudgetVirtualMemory? {
        var info = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS, let pageBytes else { return nil }
        return BudgetVirtualMemory(
            compressorPages: UInt64(info.compressor_page_count),
            internalPages: UInt64(info.internal_page_count),
            pageBytes: UInt64(pageBytes),
            purgeablePages: UInt64(info.purgeable_count),
            swapins: info.swapins,
            swapouts: info.swapouts,
            wiredPages: UInt64(info.wire_count))
    }

    static func readCpuTicks() -> BudgetCpuTicks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(hostPort, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return BudgetCpuTicks(
            idle: info.cpu_ticks.2,
            nice: info.cpu_ticks.3,
            system: info.cpu_ticks.1,
            user: info.cpu_ticks.0)
    }

    /** Reads available disk space in MB for `path` via `statfs`. */
    public static func readFreeDiskMb(at path: String) -> Int? {
        var stats = statfs()
        guard statfs(path, &stats) == 0 else { return nil }
        let bytes = UInt64(stats.f_bavail) &* UInt64(stats.f_bsize)
        return Int(bytes / 1_048_576)
    }

    static func readFootprints(devServerRoots: [pid_t], leaseRoots: [pid_t]) -> BudgetFootprints {
        var identities: [pid_t: ProcessIdentity] = [:]
        for root in leaseRoots where root > 0 {
            identities[root] = ProcessTree.identity(of: root)
        }
        guard let rootByPid = ProcessTree.partitionByRoot(of: devServerRoots + leaseRoots) else {
            return BudgetFootprints(identities: identities)
        }
        return BudgetFootprints(
            identities: identities,
            megabytes: megabytes(rootByPid: rootByPid, footprintBytes: physicalFootprintBytes(of:)))
    }

    static func megabytes(
        rootByPid: [pid_t: pid_t], footprintBytes: (pid_t) -> UInt64?
    ) -> [pid_t: Int] {
        var bytesByRoot: [pid_t: UInt64] = [:]
        var unreadableRoots: Set<pid_t> = []
        for (pid, root) in rootByPid {
            if let bytes = footprintBytes(pid) {
                bytesByRoot[root, default: 0] &+= bytes
            } else if pid == root {
                unreadableRoots.insert(root)
            }
        }
        var megabytesByRoot: [pid_t: Int] = [:]
        for (root, bytes) in bytesByRoot where !unreadableRoots.contains(root) {
            megabytesByRoot[root] = Int(bytes / 1_048_576)
        }
        return megabytesByRoot
    }

    private static func physicalFootprintBytes(of pid: pid_t) -> UInt64? {
        var usage = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        return result == 0 ? usage.ri_phys_footprint : nil
    }
}
