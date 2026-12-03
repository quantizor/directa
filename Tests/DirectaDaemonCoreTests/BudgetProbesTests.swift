import Darwin
import DirectaKit
import Foundation
import Testing

@testable import DirectaDaemonCore

@Suite struct BudgetProbesTests {
    private static let fixedNow = Date(timeIntervalSince1970: 1_752_868_000)

    private static let hostPort = mach_host_self()

    private static func hostPortReferences() throws -> mach_port_urefs_t {
        var references: mach_port_urefs_t = 0
        let result = mach_port_get_refs(mach_task_self_, hostPort, MACH_PORT_RIGHT_SEND, &references)
        try #require(result == KERN_SUCCESS)
        return references
    }

    @Test func liveProbesReadTheMachineAndTheProcessTree() throws {
        let selfPid = getpid()
        let ancestors = ProcessTree.ancestorPids(of: selfPid)
        #expect(ancestors.first == getppid())
        #expect(ProcessTree.ancestorPids(of: 1).isEmpty)
        #expect(ProcessTree.ancestorPids(of: selfPid, maxDepth: 1).count <= 1)
        #expect(BudgetProbes.readFreeDiskMb(at: "/tmp") != nil)
        #expect(BudgetProbes.readFreeDiskMb(at: "/nonexistent-directa-path-check") == nil)

        let sample = BudgetProbes.readMachineSample(at: Self.fixedNow, diskPath: "/tmp")
        let physicalMb = BudgetPolicy.physicalMemoryMb(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
        #expect(sample.at == Self.fixedNow)
        #expect(sample.physicalMb == physicalMb)
        let occupied = try #require(sample.occupiedMb)
        #expect(occupied > 0 && occupied <= physicalMb)
        let ticks = try #require(sample.cpuTicks)
        #expect(UInt64(ticks.idle) + UInt64(ticks.nice) + UInt64(ticks.system) + UInt64(ticks.user) > 0)
        #expect(sample.freeDiskMb != nil)
        #expect(sample.swapTrafficBytes != nil)
        let level = try #require(sample.pressureLevel)
        #expect([1, 2, 4].contains(level))

        let footprints = BudgetProbes.readFootprints(devServerRoots: [], leaseRoots: [selfPid, 0, -3])
        #expect(footprints.identities.keys.sorted() == [selfPid])
        #expect(try #require(footprints.megabytes[selfPid]) > 0)
        #expect(footprints.megabytes[0] == nil)
    }

    @Test func virtualMemoryCountersBecomeOccupiedMemoryAndSwapTraffic() {
        let memory = BudgetVirtualMemory(
            compressorPages: 300, internalPages: 500, pageBytes: 16_384, purgeablePages: 100,
            swapins: 7, swapouts: 9, wiredPages: 200)
        #expect(memory.occupiedMb == (200 + 500 - 100 + 300) * 16_384 / 1_048_576)
        #expect(memory.swapTrafficBytes == 16 * 16_384)

        let mostlyPurgeable = BudgetVirtualMemory(
            compressorPages: 1, internalPages: 1, pageBytes: 16_384, purgeablePages: 10_000,
            swapins: 0, swapouts: 0, wiredPages: 1)
        #expect(mostlyPurgeable.occupiedMb == 0)
    }

    @Test func theLiveMemoryReadUsesTheKernelPageSize() throws {
        let memory = try #require(BudgetProbes.readVirtualMemory())
        #expect(memory.pageBytes == UInt64(getpagesize()))
    }

    @Test func repeatedSamplesAddNoReferencesToTheHostPort() throws {
        _ = BudgetProbes.readMachineSample(at: Self.fixedNow, diskPath: "/tmp")
        let before = try Self.hostPortReferences()
        for _ in 0..<200 {
            _ = BudgetProbes.readMachineSample(at: Self.fixedNow, diskPath: "/tmp")
        }
        let after = try Self.hostPortReferences()
        #expect(after == before)
    }

    @Test func aDevServerRootGetsNoIdentityAndALeaseRootDoes() {
        let selfPid = getpid()
        let parentPid = getppid()
        let footprints = BudgetProbes.readFootprints(devServerRoots: [parentPid], leaseRoots: [selfPid])
        #expect(footprints.identities.keys.sorted() == [selfPid])
        #expect(footprints.megabytes.keys.contains(parentPid))
        #expect(footprints.megabytes.keys.contains(selfPid))
    }

    @Test func aRootWhoseOwnFootprintCannotBeReadIsLeftOutAndAnUnreadableChildAddsNothing() {
        let megabyte: UInt64 = 1_048_576
        let readable: [pid_t: UInt64] = [10: 100 * megabyte, 11: 50 * megabyte, 30: 7 * megabyte]
        let rootByPid: [pid_t: pid_t] = [10: 10, 11: 10, 12: 10, 20: 20, 21: 20, 30: 30]

        let megabytes = BudgetProbes.megabytes(rootByPid: rootByPid, footprintBytes: { readable[$0] })

        #expect(megabytes == [10: 150, 30: 7])
    }

    @Test func aRootsFootprintIncludesAChildHoldingAKnownAllocation() throws {
        let allocatedBytes = 300_000_000
        let output = try makeOutputPipe()
        defer { close(output.read) }
        let script = "/usr/bin/perl -e '$| = 1; $x = q(a) x \(allocatedBytes); print qq(holder pid $$\\n); sleep 60' & wait"
        let spawned = Result { try spawnReapedSessionLeader(["/bin/sh", "-c", script], stdoutFD: output.write) }
        close(output.write)
        let root = try spawned.get()
        let holder = readPrintedPid("holder", from: output.read)
        defer {
            kill(root, SIGKILL)
            if let holder { kill(holder, SIGKILL) }
        }
        let holderPid = try #require(holder, "the child never reported its allocation")

        let owners = try #require(ProcessTree.partitionByRoot(of: [root]))
        #expect(owners[holderPid] == root)

        let footprints = BudgetProbes.readFootprints(devServerRoots: [], leaseRoots: [root])
        let rootMb = try #require(footprints.megabytes[root])
        #expect(rootMb >= allocatedBytes / 1_048_576 * 9 / 10)
    }
}
