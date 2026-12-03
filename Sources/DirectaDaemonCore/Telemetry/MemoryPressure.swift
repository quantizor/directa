import Darwin

/** The one home for reading the kernel's memory pressure level
    (`kern.memorystatus_vm_pressure_level`: 1 normal, 2 warning, 4 critical),
    shared by telemetry's `ProcessSampler` and the budget's machine sample. */
enum MemoryPressure {
    /** Nil when the sysctl read fails. */
    static func level() -> Int32? {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            return nil
        }
        return level
    }
}
