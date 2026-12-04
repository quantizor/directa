import Darwin
import DirectaKit
import DirectaTestSupport
import Foundation
import Testing

@testable import DirectaDaemonCore

@Suite struct ProcessTreeTests {
    @Test(arguments: [Int.max, Int.min, Int(Int32.max) + 1, Int(Int32.min) - 1, 4_294_967_296])
    func aPidTooLargeForTheKernelIsRefusedRatherThanTrapping(pid: Int) {
        #expect(ProcessTree.narrowed(pid) == nil)
        #expect(!ProcessTree.isAlive(pid))
    }

    @Test(arguments: [0, -1, -42])
    func aSelectorIsNotAProcess(pid: Int) {
        #expect(ProcessTree.narrowed(pid) == nil)
        #expect(!ProcessTree.isAlive(pid))
    }

    @Test func theRunnersOwnPidIsRepresentableAndAlive() {
        let mine = Int(getpid())
        #expect(ProcessTree.narrowed(mine) == pid_t(mine))
        #expect(ProcessTree.isAlive(mine))
    }

    @Test func ancestorsStartAtTheParentAndStopAtLaunchdOrTheDepthBound() {
        let selfPid = getpid()

        #expect(ProcessTree.ancestorPids(of: selfPid).first == getppid())
        #expect(ProcessTree.ancestorPids(of: 1).isEmpty)
        #expect(ProcessTree.ancestorPids(of: selfPid, maxDepth: 1) == [getppid()])
    }

    private static func rows(_ pairs: [(parent: pid_t, pid: pid_t)]) -> [ProcessTree.TableRow] {
        pairs.map { ProcessTree.TableRow(parent: $0.parent, pid: $0.pid, startMicroseconds: 0, startSeconds: 0) }
    }

    @Test func partitionChargesEachProcessToItsNearestRootUpTheParentChain() {
        let rows = Self.rows([(1, 10), (10, 11), (11, 12), (1, 20), (20, 21), (12, 30), (30, 31)])
        let owners = ProcessTree.partition(
            roots: [10, 30, 20], rows: rows, sessionOf: { $0 }, daemon: 99)
        #expect(owners == [10: 10, 11: 10, 12: 10, 20: 20, 21: 20, 30: 30, 31: 30])
    }

    @Test func partitionChargesAnEscapedChildToTheRootWhoseSessionItJoined() {
        let rows = Self.rows([(1, 10), (10, 11), (1, 50), (1, 60)])
        let sessions: [pid_t: pid_t] = [50: 10, 60: 777, 99: 5]
        let owners = ProcessTree.partition(
            roots: [10], rows: rows, sessionOf: { sessions[$0] ?? $0 }, daemon: 99)
        #expect(owners == [10: 10, 11: 10, 50: 10])
    }

    @Test func partitionReadsASessionOnlyForTheDaemonAndTheProcessesTheParentChainLeftUnclaimed() {
        let rows = Self.rows([(1, 10), (10, 11), (1, 50), (1, 60)])
        var asked: [pid_t] = []
        _ = ProcessTree.partition(
            roots: [10], rows: rows,
            sessionOf: { pid in
                asked.append(pid)
                return pid
            },
            daemon: 99)
        #expect(asked == [99, 50, 60])
    }

    @Test func partitionRefusesToClaimThroughTheDaemonsOwnSession() {
        let rows = Self.rows([(1, 10), (1, 20), (1, 99), (1, 98), (1, 97), (1, 96)])
        let sessions: [pid_t: pid_t] = [99: 20, 98: 10, 97: 20, 96: 20]
        let owners = ProcessTree.partition(
            roots: [10, 20], rows: rows, sessionOf: { sessions[$0] ?? $0 }, daemon: 99)
        #expect(owners == [10: 10, 20: 20, 98: 10])

        let sharedSession = ProcessTree.partition(
            roots: [10], rows: rows, sessionOf: { _ in 10 }, daemon: 99)
        #expect(sharedSession == [10: 10])
    }

    @Test func partitionKeepsARootThatNoRowNamesAndSkipsInvalidRoots() {
        let owners = ProcessTree.partition(
            roots: [10, 0, -4, 10], rows: Self.rows([(1, 20)]), sessionOf: { $0 }, daemon: 99)
        #expect(owners == [10: 10])
        #expect(ProcessTree.partition(roots: [0, -1], rows: Self.rows([(1, 20)]), sessionOf: { $0 }, daemon: 99) == [:])
        #expect(ProcessTree.partition(roots: [], rows: Self.rows([(1, 20)]), sessionOf: { $0 }, daemon: 99) == [:])
    }

    @Test func partitionSurvivesAParentCycleAndASelfParent() {
        let rows = Self.rows([(10, 11), (11, 12), (12, 11), (13, 13)])
        let owners = ProcessTree.partition(
            roots: [10], rows: rows, sessionOf: { $0 }, daemon: 99)
        #expect(owners == [10: 10, 11: 10, 12: 10])
    }

    @Test func partitionByRootChargesALiveChildToItsRoot() throws {
        let output = try makeOutputPipe()
        defer { close(output.read) }
        let spawned = Result {
            try spawnReapedSessionLeader(
                ["/bin/sh", "-c", "sleep 30 & echo \"child pid $!\"; wait"], stdoutFD: output.write)
        }
        close(output.write)
        let root = try spawned.get()
        let child = readPrintedPid("child", from: output.read)
        defer {
            kill(root, SIGKILL)
            if let child { kill(child, SIGKILL) }
        }
        let childPid = try #require(child, "the root never reported its child")

        let owners = try #require(ProcessTree.partitionByRoot(of: [root, getpid()]))
        #expect(owners[root] == root)
        #expect(owners[childPid] == root)
        #expect(owners[getpid()] == getpid())
    }

    @Test func allocationRoundsUpAndNeverOverstatesBytes() {
        let stride = MemoryLayout<kinfo_proc>.stride
        let plan = ProcessTree.allocation(forProbedBytes: stride * 3 + 1)
        #expect(plan.capacity >= 4)
        #expect(plan.byteCount == plan.capacity * stride)
        #expect(plan.byteCount % stride == 0)
    }

    @Test func allocationZeroProbeIsEmpty() {
        let plan = ProcessTree.allocation(forProbedBytes: 0)
        #expect(plan.capacity == 0)
        #expect(plan.byteCount == 0)
    }

    @Test func sessionSweepRefusesTheCallersOwnSession() {
        #expect(ProcessTree.sessionMembers(of: getsid(getpid())).identities.isEmpty)
    }

    @Test(arguments: [0, -1] as [pid_t])
    func sessionSweepRefusesASelector(leader: pid_t) {
        #expect(ProcessTree.sessionMembers(of: leader).identities.isEmpty)
    }

    @Test func sessionSweepFindsAMemberThatIsNotTheLeader() async throws {
        let leader = try spawnBare(["/bin/sh", "-c", "/bin/sleep 60 & sleep 60"], flags: POSIX_SPAWN_SETSID)
        defer {
            kill(-leader, SIGKILL)
            kill(leader, SIGKILL)
            var status: Int32 = 0
            waitpid(leader, &status, 0)
        }

        #expect(getsid(leader) == leader)

        let members: [pid_t] = try await firstAnswer(within: .seconds(5), every: .milliseconds(50)) {
            let members = ProcessTree.sessionMembers(of: leader).identities.map(\.pid)
            return members.isEmpty ? nil : members
        } ?? []
        #expect(!members.isEmpty, "session sweep found no members of session \(leader)")
        #expect(members.contains(leader) == false, "the leader itself must not be returned")
    }

    @Test func liveDescendantsSkipsTheRootPidSweepsWhenThePidNamesAStranger() async throws {
        let leader = try spawnBare(["/bin/sh", "-c", "/bin/sleep 60 & sleep 60"], flags: POSIX_SPAWN_SETSID)
        defer {
            kill(-leader, SIGKILL)
            kill(leader, SIGKILL)
            var status: Int32 = 0
            waitpid(leader, &status, 0)
        }
        let real = try #require(ProcessTree.identity(of: leader))
        let stranger = ProcessIdentity(
            pid: leader, startMicroseconds: real.startMicroseconds,
            startSeconds: real.startSeconds - 60, uniqueID: unissuedUniqueID)
        let found: [pid_t] = try await firstAnswer(within: .seconds(5), every: .milliseconds(50)) {
            let found = ProcessTree.liveDescendants(rootPid: leader, rootIdentity: real, snapshot: [])
                .map(\.pid)
            return found.isEmpty ? nil : found
        } ?? []
        #expect(!found.isEmpty, "the positive control found no descendants of \(leader)")
        #expect(
            ProcessTree.liveDescendants(rootPid: leader, rootIdentity: stranger, snapshot: []).isEmpty)
    }

    @Test func shouldSignalRejectsMissingAndReusedPid() {
        let snap = ProcessIdentity(pid: 42, startMicroseconds: 5, startSeconds: 100, uniqueID: 7)
        #expect(ProcessTree.shouldSignal(snapshotted: snap, live: nil) == false)
        let reused = ProcessIdentity(pid: 42, startMicroseconds: 0, startSeconds: 200, uniqueID: 9)
        #expect(ProcessTree.shouldSignal(snapshotted: snap, live: reused) == false)
        #expect(ProcessTree.shouldSignal(snapshotted: snap, live: snap) == true)
    }

    @Test func shouldSignalRejectsADifferentUniqueID() {
        let snap = ProcessIdentity(pid: 42, startMicroseconds: 5, startSeconds: 100, uniqueID: 7)
        let other = ProcessIdentity(pid: 42, startMicroseconds: 5, startSeconds: 100, uniqueID: 8)
        #expect(ProcessTree.shouldSignal(snapshotted: snap, live: other) == false)
    }

    private func row(_ uniqueID: UInt64, parent: UInt64, pid: pid_t) -> ProcessTree.LineageRow {
        ProcessTree.LineageRow(
            parentUniqueID: parent,
            process: ProcessIdentity(
                pid: pid, startMicroseconds: 0, startSeconds: 1_000, uniqueID: uniqueID))
    }

    @Test func lineageWalksParentUniqueIDsToAFixedPoint() {
        let rows = [
            row(1, parent: 0, pid: 1),
            row(10, parent: 1, pid: 100),
            row(30, parent: 20, pid: 300),
            row(40, parent: 30, pid: 400),
            row(50, parent: 40, pid: 500),
            row(60, parent: 10, pid: 600),
            row(70, parent: 1, pid: 700),
        ]
        let found = ProcessTree.lineage(of: [20], in: rows, daemon: 10)
        #expect(Set(found.map(\.pid)) == [300, 400, 500])
    }

    @Test func lineageSkipsSeedsAndFindsEachProcessOnce() {
        let rows = [
            row(10, parent: 1, pid: 100),
            row(30, parent: 20, pid: 300),
            row(40, parent: 30, pid: 400),
        ]
        let found = ProcessTree.lineage(of: [20, 30], in: rows, daemon: 10)
        #expect(found.map(\.pid) == [400])
    }

    @Test(arguments: [10, 1, 0] as [UInt64])
    func lineageRefusesTheDaemonItsAncestorsAndTheKernel(seed: UInt64) {
        let rows = [
            row(1, parent: 0, pid: 1),
            row(10, parent: 1, pid: 100),
            row(20, parent: 10, pid: 200),
            row(30, parent: 20, pid: 300),
            row(70, parent: 1, pid: 700),
        ]
        #expect(ProcessTree.lineage(of: [seed], in: rows, daemon: 10).isEmpty)
        #expect(ProcessTree.lineage(of: [20], in: rows, daemon: 10).map(\.pid) == [300])
    }

    @Test func lineageIgnoresARowWithNoUniqueID() {
        let unreadable = ProcessTree.LineageRow(
            parentUniqueID: 20,
            process: ProcessIdentity(pid: 300, startMicroseconds: 0, startSeconds: 1, uniqueID: nil))
        let rows = [unreadable, row(40, parent: 20, pid: 400)]
        #expect(ProcessTree.lineage(of: [20], in: rows, daemon: 10).map(\.pid) == [400])
    }

    @Test func uniqueIDsOfSelfNameTheParent() throws {
        let mine = try #require(ProcessUniqueIDs.read(of: getpid()))
        let parent = try #require(ProcessUniqueIDs.read(of: getppid()))
        #expect(mine.parent == parent.process)
        #expect(mine.process != parent.process)
        #expect(ProcessTree.identity(of: getpid())?.uniqueID == mine.process)
        #expect(ProcessUniqueIDs.read(of: -1) == nil)
    }

    @Test func lineageMembersFindsASetsidChildAfterItsParentExits() async throws {
        let fixture = try #require(fixtureServerExecutable())
        let (readEnd, writeEnd) = try makeOutputPipe()
        defer { close(readEnd) }
        let root = try spawnBare(
            [fixture, "--setsid-listener", "\(TestPorts.port(488))", "--exit-after-spawn"],
            flags: POSIX_SPAWN_SETSID, stdoutFD: writeEnd)
        close(writeEnd)
        let rootIDs = ProcessUniqueIDs.read(of: root)
        let reported = await offPool { () -> pid_t? in
            var status: Int32 = 0
            waitpid(root, &status, 0)
            return readPrintedPid("setsid listener", from: readEnd)
        }
        let child = try #require(reported)
        defer { kill(child, SIGKILL) }
        let rootID = try #require(rootIDs?.process)
        #expect(kill(child, 0) == 0)
        #expect(!ProcessTree.descendants(of: root).pids.contains(child))
        #expect(getsid(child) == child)
        #expect(ProcessUniqueIDs.read(of: child)?.parent == rootID)
        #expect(ProcessTree.lineageMembers(of: [rootID]).pids.contains(child))
    }

    @Test func startTimeConsistentAcceptsNilBaselineAndCloseStarts() {
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(
            ProcessTree.startTimeConsistent(processStart: Date(), persistedStartedAt: nil))
        #expect(
            ProcessTree.startTimeConsistent(
                processStart: recordedAt.addingTimeInterval(-1), persistedStartedAt: recordedAt))
        #expect(
            ProcessTree.startTimeConsistent(processStart: recordedAt, persistedStartedAt: recordedAt))
        #expect(
            ProcessTree.startTimeConsistent(
                processStart: recordedAt.addingTimeInterval(9), persistedStartedAt: recordedAt))
    }

    @Test func startTimeConsistentRejectsAProcessThatStartedWellAfter() {
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(
            ProcessTree.startTimeConsistent(
                processStart: recordedAt.addingTimeInterval(300), persistedStartedAt: recordedAt)
                == false)
        #expect(
            ProcessTree.startTimeConsistent(
                processStart: recordedAt.addingTimeInterval(11), persistedStartedAt: recordedAt)
                == false)
    }

    @Test func startTimeConsistentHonorsACustomTolerance() {
        let recordedAt = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(
            ProcessTree.startTimeConsistent(
                processStart: recordedAt.addingTimeInterval(2), persistedStartedAt: recordedAt,
                tolerance: 1) == false)
        #expect(
            ProcessTree.startTimeConsistent(
                processStart: recordedAt.addingTimeInterval(2), persistedStartedAt: recordedAt,
                tolerance: 3))
    }

    @Test func identityOfSelfMatchesLiveProcess() throws {
        let pid = getpid()
        let identity = try #require(ProcessTree.identity(of: pid))
        #expect(identity.pid == pid)
        #expect(ProcessTree.shouldSignal(snapshotted: identity, live: ProcessTree.identity(of: pid)))
        let forged = ProcessIdentity(
            pid: pid, startMicroseconds: identity.startMicroseconds,
            startSeconds: identity.startSeconds &+ 1, uniqueID: identity.uniqueID)
        #expect(
            ProcessTree.shouldSignal(snapshotted: forged, live: ProcessTree.identity(of: pid))
                == false)
    }

    @Test func isRunningRejectsAZombieAndAForgedIdentity() async throws {
        let me = try #require(ProcessTree.identity(of: getpid()))
        #expect(ProcessTree.isRunning(me))
        let forged = ProcessIdentity(
            pid: me.pid, startMicroseconds: me.startMicroseconds, startSeconds: me.startSeconds - 1,
            uniqueID: me.uniqueID)
        #expect(!ProcessTree.isRunning(forged))

        let child = try spawnBare(["/usr/bin/true"])
        defer {
            var status: Int32 = 0
            waitpid(child, &status, 0)
        }
        let exited = await offPool {
            var info = siginfo_t()
            return waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT)
        }
        try #require(exited == 0)
        let zombie = try #require(ProcessTree.identity(of: child))
        #expect(!ProcessTree.isRunning(zombie))
    }

    @Test func awaitExitWaitsForSlowExitsAndNamesWhatOutlivesTheBound() async throws {
        let lingering = try spawnSurvivor()
        let brief = try spawnReapedSessionLeader(["/bin/sh", "-c", "sleep 0.4"])
        defer { kill(lingering, SIGKILL) }
        let lingeringIdentity = try #require(ProcessTree.identity(of: lingering))
        let briefIdentity = try #require(ProcessTree.identity(of: brief))

        let started = ContinuousClock.now
        let remaining = await ProcessTree.awaitExit(
            of: [lingeringIdentity, briefIdentity], within: .seconds(1.5))
        #expect(remaining == [lingeringIdentity])
        #expect(ContinuousClock.now - started >= .milliseconds(300), "the brief process was not waited for")

        kill(lingering, SIGKILL)
        #expect(await ProcessTree.awaitExit(of: [lingeringIdentity, briefIdentity], within: .seconds(5)).isEmpty)
    }

    @Test func awaitExitAnswersAtOnceForNothingToWaitOn() async {
        #expect(await ProcessTree.awaitExit(of: [], within: .seconds(30)).isEmpty)
    }

    @Test func failedDescendantsAreNotEmptySuccess() {
        let none = DescendantsResult.ok([])
        let fail = DescendantsResult.failed(errno: ENOMEM)
        #expect(none.identities.isEmpty)
        #expect(fail.identities.isEmpty)
        #expect(none != fail)
    }

    @Test func coalitionIDsOfSelfAreReadable() throws {
        let ids = try #require(CoalitionIDs.read(of: getpid()))
        #expect(ids.jetsam != 0)
        #expect(ids.resource != 0)
    }

    @Test func posixSpawnInheritsJetsamCoalition() throws {
        let parent = try #require(CoalitionIDs.read(of: getpid()))
        let child = try spawnSleep(disclaim: false)
        defer { reap(child) }
        let ids = try #require(CoalitionIDs.read(of: child))
        #expect(ids.jetsam == parent.jetsam)
        #expect(ids.resource == parent.resource)
        #expect(getpgid(child) == child)
    }

    @Test func disclaimDoesNotSplitJetsamCoalition() throws {
        let parent = try #require(CoalitionIDs.read(of: getpid()))
        let child = try spawnSleep(disclaim: true)
        defer { reap(child) }
        let ids = try #require(CoalitionIDs.read(of: child))
        #expect(ids.jetsam == parent.jetsam)
        #expect(ids.resource == parent.resource)
    }

    private func spawnSleep(disclaim: Bool) throws -> pid_t {
        try spawnBare(["/bin/sleep", "8"], flags: POSIX_SPAWN_SETSID) { attributes in
            guard disclaim else { return }
            typealias DisclaimFn =
                @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
            let symbol = dlsym(
                UnsafeMutableRawPointer(bitPattern: -2), "responsibility_spawnattrs_setdisclaim")
            let ptr = try #require(symbol)
            let fn = unsafeBitCast(ptr, to: DisclaimFn.self)
            let rc = fn(&attributes, 1)
            try #require(rc == 0, "disclaim returned \(rc)")
        }
    }

    private func reap(_ pid: pid_t) {
        kill(pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }
}
