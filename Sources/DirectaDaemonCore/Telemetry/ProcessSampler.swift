import Darwin
import DirectaKit
import Foundation

/** Reads the daemon's own threads, memory, and descriptors from the kernel.
    Confined to the sampler thread (it reuses buffers between samples), so it
    is deliberately not Sendable. Every read that the kernel refuses comes back
    nil rather than zero. */
final class ProcessSampler {
    private var descriptorBuffer: [proc_fdinfo] = []

    private static let timebase = readTimebase()

    init() {}

    struct Threads {
        /** One entry per thread, from the same sweep as `sample`; the caller
            keeps it only for a threshold snapshot. */
        var detail: [ThreadDetail]
        var sample: ThreadSample
    }

    /** Every thread of this task, from one `task_threads` sweep with one
        `THREAD_EXTENDED_INFO` read per thread. */
    func threads(limit: Int?) -> Threads? {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return nil }
        defer {
            for index in 0..<Int(count) {
                mach_port_deallocate(mach_task_self_, list[index])
            }
            vm_deallocate(
                mach_task_self_, vm_address_t(UInt(bitPattern: list)),
                vm_size_t(Int(count) * MemoryLayout<thread_t>.stride))
        }
        var byName: [String: Int] = [:]
        var byState: [ThreadRunState: Int] = [:]
        var detail: [ThreadDetail] = []
        detail.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let thread = list[index]
            let info = Self.extendedInfo(thread)
            let state = info.map { ThreadRunState(machState: $0.pth_run_state) } ?? .unknown
            let name = Self.threadName(info: info)
            byName[name, default: 0] += 1
            byState[state, default: 0] += 1
            detail.append(
                ThreadDetail(
                    cpuPercent: info.map { Double($0.pth_cpu_usage) / Double(TH_USAGE_SCALE) * 100 },
                    name: name, state: state,
                    systemSeconds: info.map { Duration.nanoseconds($0.pth_system_time).roundedSeconds },
                    userSeconds: info.map { Duration.nanoseconds($0.pth_user_time).roundedSeconds }))
        }
        return Threads(
            detail: detail,
            sample: ThreadSample(
                byName: byName, byState: byState, limit: limit, total: Int(count), workqueue: workqueue()))
    }

    struct Resources {
        var cpu: CPUSample?
        var memory: MemorySample?
    }

    /** `ri_user_time` and `ri_system_time` are mach absolute time ticks on
        Apple silicon (timebase 125/3, measured against `getrusage`), not
        nanoseconds, so they go through `mach_timebase_info`. */
    private static func cpuSeconds(ticks: UInt64, timebase: mach_timebase_info_data_t) -> Double {
        Duration.seconds(Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1e9).roundedSeconds
    }

    /** Nil when the kernel refuses the timebase, which then omits `cpu`. */
    private static func readTimebase() -> mach_timebase_info_data_t? {
        var timebase = mach_timebase_info_data_t()
        guard mach_timebase_info(&timebase) == KERN_SUCCESS, timebase.denom != 0 else { return nil }
        return timebase
    }

    /** CPU from `proc_pid_rusage`; memory from it plus `TASK_VM_INFO`. Each is
        nil on its own failure, and both are nil when the rusage read fails. */
    func resources() -> Resources {
        var usage = rusage_info_v6()
        let usageResult = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
            }
        }
        guard usageResult == 0 else { return Resources() }
        let cpu = Self.timebase.map {
            CPUSample(
                systemSeconds: Self.cpuSeconds(ticks: usage.ri_system_time, timebase: $0),
                userSeconds: Self.cpuSeconds(ticks: usage.ri_user_time, timebase: $0))
        }
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        let memory =
            vmResult == KERN_SUCCESS
            ? MemorySample(
                compressed: vm.compressed, compressedLifetime: vm.compressed_lifetime,
                compressedPeak: vm.compressed_peak, footprint: usage.ri_phys_footprint,
                footprintLifetimePeak: usage.ri_lifetime_max_phys_footprint, internal: vm.internal,
                internalPeak: vm.internal_peak, resident: usage.ri_resident_size)
            : nil
        return Resources(cpu: cpu, memory: memory)
    }

    /** Open descriptors. The size-only call over-reports (it returns a
        padded buffer size), so the count comes from a real fill, into a
        buffer kept between samples and grown only when the table grows. */
    func fileDescriptors() -> Int? {
        let pid = getpid()
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return nil }
        let slots = Int(needed) / MemoryLayout<proc_fdinfo>.stride + 16
        if descriptorBuffer.count < slots {
            descriptorBuffer = [proc_fdinfo](repeating: proc_fdinfo(), count: slots * 2)
        }
        let filled = descriptorBuffer.withUnsafeMutableBytes {
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count))
        }
        guard filled >= 0 else { return nil }
        return Int(filled) / MemoryLayout<proc_fdinfo>.stride
    }

    func system() -> SystemSample {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let pressure =
            sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0
            ? SystemSample.pressureName(level: level) : "unreadable"
        var loads = [Double](repeating: 0, count: 3)
        let read = getloadavg(&loads, 3)
        return SystemSample(
            loadAverage: read == 3 ? loads.map { ($0 * 100).rounded() / 100 } : [],
            memoryPressure: pressure)
    }

    private func workqueue() -> WorkqueueSample? {
        var info = proc_workqueueinfo()
        let size = Int32(MemoryLayout<proc_workqueueinfo>.size)
        guard proc_pidinfo(getpid(), PROC_PIDWORKQUEUEINFO, 0, &info, size) == size else { return nil }
        return WorkqueueSample(
            blocked: Int(info.pwq_blockedthreads),
            limitsExceeded: WorkqueueSample.limitNames(state: info.pwq_state),
            running: Int(info.pwq_runthreads), total: Int(info.pwq_nthreads))
    }

    /** Name, run state, CPU usage, and user and system time (nanoseconds) in
        one read. */
    private static func extendedInfo(_ thread: thread_act_t) -> thread_extended_info? {
        var info = thread_extended_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_extended_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(thread, thread_flavor_t(THREAD_EXTENDED_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info : nil
    }

    /** The pthread name from `THREAD_EXTENDED_INFO`, else `(unnamed)`. */
    private static func threadName(info: thread_extended_info?) -> String {
        if let info {
            let name = withUnsafeBytes(of: info.pth_name) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !name.isEmpty { return name }
        }
        return "(unnamed)"
    }
}
