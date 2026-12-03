import Darwin
import DirectaKit
import DirectaTestSupport
import Foundation
import Testing
import os

@testable import DirectaDaemonCore

@Suite struct TestSupportTests {
    private let binary = "fixture-server"
    private let block = 45000..<46000

    @Test func reapsAnOrphanHoldingAPortInTheLeasedBlock() {
        #expect(
            shouldReapStray(
                command: "/Users/x/directa/.build/debug/fixture-server --listen-tcp 45411",
                parent: 1, binaryName: binary, ports: block))
    }

    @Test func reapsAnOrphanInvokedThroughARelativePath() {
        #expect(
            shouldReapStray(
                command: "./.build/debug/fixture-server --listen-tcp 45411", parent: 1,
                binaryName: binary, ports: block))
    }

    @Test func refusesAFixtureWithALiveParent() {
        #expect(
            shouldReapStray(
                command: "/Users/x/directa/.build/debug/fixture-server --listen-tcp 45411",
                parent: 40100, binaryName: binary, ports: block) == false)
    }

    @Test func refusesAnOrphanInAnotherRunsBlock() {
        #expect(
            shouldReapStray(
                command: "/Users/x/directa/.build/debug/fixture-server --setsid-listener 46411",
                parent: 1, binaryName: binary, ports: block) == false)
    }

    @Test func refusesAnOrphanOutsideTheLeasedBlock() {
        #expect(
            shouldReapStray(
                command: "/Users/x/directa/.build/debug/fixture-server --listen-tcp 39421",
                parent: 1, binaryName: binary, ports: block) == false)
    }

    @Test func refusesAProcessThatIsNotTheFixture() {
        #expect(
            shouldReapStray(
                command: "/usr/bin/node server.js --port 45411", parent: 1, binaryName: binary,
                ports: block) == false)
    }

    @Test func refusesAFixtureCarryingNoPort() {
        #expect(
            shouldReapStray(
                command: "/Users/x/directa/.build/debug/fixture-server --spawn-grandchild", parent: 1,
                binaryName: binary, ports: block) == false)
    }

    @Test func refusesEverythingWhenNoFixtureBinaryIsNamed() {
        #expect(
            shouldReapStray(
                command: "/Users/x/directa/.build/debug/fixture-server --listen-tcp 45411", parent: 1,
                binaryName: nil, ports: block) == false)
    }

    @Test func reapsATreeShellOfADeadRun() {
        #expect(
            shouldReapStray(
                command: "/bin/sh -c trap 'exit 0' TERM; : > /var/folders/T/directa-run.Ab3dEf/directa-test-sup-1234/ready",
                parent: 1, binaryName: binary, ports: block, deadRunRoots: ["directa-run.Ab3dEf"]))
    }

    @Test func refusesATreeShellWithALiveParent() {
        #expect(
            shouldReapStray(
                command: "/bin/sh -c : > /var/folders/T/directa-run.Ab3dEf/directa-test-sup-1234/ready",
                parent: 40100, binaryName: binary, ports: block, deadRunRoots: ["directa-run.Ab3dEf"])
                == false)
    }

    @Test func refusesATreeShellOfALiveRun() {
        #expect(
            shouldReapStray(
                command: "/bin/sh -c : > /var/folders/T/directa-run.Ab3dEf/directa-test-sup-1234/ready",
                parent: 1, binaryName: binary, ports: block) == false)
    }

    @Test func refusesATreeShellUnderALongerRunName() {
        #expect(
            shouldReapStray(
                command: "/bin/sh -c : > /var/folders/T/directa-run.Ab3dEfX/directa-test-sup-1234/ready",
                parent: 1, binaryName: binary, ports: block, deadRunRoots: ["directa-run.Ab3dEf"])
                == false)
    }

    @Test func refusesANonTreePathUnderADeadRun() {
        #expect(
            shouldReapStray(
                command: "/bin/sh -c : > /var/folders/T/directa-run.Ab3dEf/other-thing/ready",
                parent: 1, binaryName: binary, ports: block, deadRunRoots: ["directa-run.Ab3dEf"])
                == false)
    }

    @Test func refusesADefaultTemporaryTreeShell() {
        #expect(
            shouldReapStray(
                command: "/bin/sh -c : > /var/folders/T/directa-test-sup-1234/ready", parent: 1,
                binaryName: binary, ports: block, deadRunRoots: ["directa-run.Ab3dEf"]) == false)
    }

    @Test func refusesAProcessOutsideTheTemporaryRoots() {
        #expect(
            shouldReapStray(
                command: "/usr/bin/vim /Users/x/notes/directa-run.Ab3dEf/directa-test-sup-1234/todo.md",
                parent: 1, binaryName: binary, ports: block, deadRunRoots: ["directa-run.Ab3dEf"])
                == false)
    }

    @Test func namesTheRunRootOfATreePath() {
        #expect(
            runName(of: "/bin/sh -c : > /var/folders/T/directa-run.Ab3dEf/directa-test-sup-1234/ready")
                == "directa-run.Ab3dEf")
        #expect(runName(of: "/var/folders/T/directa-test-sup-1234/ready") == nil)
        #expect(runName(of: "/var/folders/T/directa-runner.Ab3dEf/directa-test-sup-1234") == nil)
        #expect(runName(of: "/Users/x/directa-run.Ab3dEf/other/directa-test-sup-1234") == nil)
        #expect(runName(of: "/usr/bin/sleep 300") == nil)
    }

    @Test func aBareSpawnHoldsNoPipeTheTestProcessHasOpen() throws {
        let pipe = Pipe()
        let survivor = try spawnSurvivor()
        defer { kill(survivor, SIGKILL) }
        try pipe.fileHandleForWriting.close()

        let reader = pipe.fileHandleForReading.fileDescriptor
        var poller = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
        try #require(poll(&poller, 1, 2000) == 1, "the survivor still holds the pipe's write end")
        var byte: UInt8 = 0
        #expect(read(reader, &byte, 1) == 0)
    }

    @Test func aBareSpawnTakesSIGTERMWhateverTheSpawningThreadBlocks() async throws {
        var blockTerm = sigset_t()
        var previous = sigset_t()
        sigemptyset(&blockTerm)
        sigaddset(&blockTerm, SIGTERM)
        pthread_sigmask(SIG_BLOCK, &blockTerm, &previous)
        let spawned = Result { try spawnSurvivor() }
        pthread_sigmask(SIG_SETMASK, &previous, nil)
        let survivor = try spawned.get()
        defer { kill(survivor, SIGKILL) }

        kill(survivor, SIGTERM)
        #expect(try await awaitExit(survivor, within: .seconds(5)), "the child kept the spawning thread's mask")
    }

    @Test func anAdoptGateSignalledUnderAWaiterStaysOpen() async throws {
        let gate = AdoptGate()
        let first = Task { await gate.outcome() }
        defer { gate.signal(.exitedStatusUnknown) }
        try #require(try await eventually(within: .seconds(5)) { await gate.callCount == 1 })
        gate.signal(.exited(code: 3))
        #expect(Self.exitCode(await first.value) == 3)

        let second = OSAllocatedUnfairLock<Int?>(initialState: nil)
        Task {
            let code = Self.exitCode(await gate.outcome())
            second.withLock { $0 = code }
        }
        let answered = try await eventually(within: .seconds(2)) { second.withLock { $0 } != nil }
        #expect(answered, "a second outcome() after the signal never returned")
        #expect(second.withLock { $0 } == 3)
    }

    @Test func anAdoptGateSignalledUnderTwoWaitersResumesBoth() async throws {
        let gate = AdoptGate()
        let codes = OSAllocatedUnfairLock(initialState: [Int]())
        for _ in 0..<2 {
            Task {
                if let code = Self.exitCode(await gate.outcome()) {
                    codes.withLock { $0.append(code) }
                }
            }
        }
        defer { gate.signal(.exitedStatusUnknown) }
        try #require(try await eventually(within: .seconds(5)) { await gate.callCount == 2 })
        gate.signal(.exited(code: 4))
        let resumed = try await eventually(within: .seconds(2)) { codes.withLock { $0.count } == 2 }
        #expect(resumed, "\(codes.withLock { $0.count }) of 2 waiters resumed after the signal")
        #expect(codes.withLock { $0 } == [4, 4])
    }

    @Test func aLatchKeepsItsFirstValueAndAnswersLaterWaits() async {
        let latch = Latch<Int>()
        latch.open(1)
        latch.open(2)
        #expect(await latch.wait() == 1)
    }

    @Test func aGateOpenedInADeferAfterTheJobLetsAThrowingTestFinish() async throws {
        let gate = SpawnGate()
        let thrown = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        Task {
            do { try await Self.throwWhileAJobWaits(on: gate) } catch { thrown.withLock { $0 = error } }
        }
        defer { gate.open() }

        let finished = try await eventually(within: .seconds(2)) { thrown.withLock { $0 } != nil }
        #expect(finished, "the throwing test never finished: its gate was not opened before the job was awaited")
        #expect(thrown.withLock { $0 } is EarlyExit)
    }

    @Test func aGateOpenedInADeferBeforeTheJobLeavesAThrowingTestStuck() async throws {
        let gate = SpawnGate()
        let thrown = OSAllocatedUnfairLock<(any Error)?>(initialState: nil)
        Task {
            do { try await Self.throwWhileAJobWaitsWithTheDeferFirst(on: gate) } catch { thrown.withLock { $0 = error } }
        }
        defer { gate.open() }

        let finished = try await eventually(within: .milliseconds(500)) { thrown.withLock { $0 } != nil }
        #expect(!finished, "the test finished without the gate opening")
        gate.open()
        let released = try await eventually(within: .seconds(2)) { thrown.withLock { $0 } != nil }
        #expect(released, "opening the gate did not release the stuck test")
    }

    private struct EarlyExit: Error {}

    private static func throwWhileAJobWaits(on gate: SpawnGate) async throws {
        async let _: Void = gate.wait()
        defer { gate.open() }
        throw EarlyExit()
    }

    private static func throwWhileAJobWaitsWithTheDeferFirst(on gate: SpawnGate) async throws {
        defer { gate.open() }
        async let _: Void = gate.wait()
        throw EarlyExit()
    }

    @Test func aFixtureSetsidListenerTakesSIGTERMFromADispatchThread() async throws {
        let fixture = try #require(fixtureServerExecutable())
        let (readEnd, writeEnd) = try makeOutputPipe()
        defer { close(readEnd) }
        let root = try spawnReapedSessionLeader(
            [
                fixture, "--setsid-listener", "\(TestPorts.port(60))", "--grandchild-after", "0.1",
                "--exit-after-spawn",
            ], stdoutFD: writeEnd)
        close(writeEnd)
        defer { kill(root, SIGKILL) }
        let listener = try #require(await readPrintedPid("setsid listener", from: readEnd))
        defer { kill(listener, SIGKILL) }

        kill(listener, SIGTERM)
        #expect(try await awaitExit(listener, within: .seconds(5)), "the listener kept the spawning thread's mask")
    }

    private func startFixtureFromAShell(
        flags: String, afterwards: String
    ) async throws -> (shell: pid_t, fixture: pid_t) {
        let fixture = try #require(fixtureServerExecutable())
        let (readEnd, writeEnd) = try makeOutputPipe()
        defer { close(readEnd) }
        let shell = try spawnReapedSessionLeader(
            ["/bin/sh", "-c", "\"$0\" \(flags) >/dev/null 2>&1 & echo \"started pid $!\"; \(afterwards)", fixture],
            stdoutFD: writeEnd)
        close(writeEnd)
        let started = await readPrintedPid("started", from: readEnd)
        guard let started else {
            kill(shell, SIGKILL)
            throw NSError(
                domain: "directa.test", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "the shell never printed the fixture's pid"])
        }
        return (shell, started)
    }

    @Test func aFloodFixtureExitsWithTheProcessThatStartedIt() async throws {
        let (shell, flood) = try await startFixtureFromAShell(flags: "--flood", afterwards: "exec sleep 30")
        defer {
            kill(shell, SIGKILL)
            kill(flood, SIGKILL)
        }

        kill(shell, SIGKILL)
        #expect(try await awaitExit(flood, within: .seconds(5)), "the flood kept running after its starter was killed")
    }

    @Test func aFloodFixtureWhoseStarterIsAlreadyGoneExits() async throws {
        let (shell, flood) = try await startFixtureFromAShell(flags: "--flood", afterwards: "exit 0")
        defer {
            kill(shell, SIGKILL)
            kill(flood, SIGKILL)
        }

        #expect(try await awaitExit(flood, within: .seconds(5)), "the flood kept running with no process that started it")
    }

    @Test func aHeartbeatFixtureOutlivesTheProcessThatStartedIt() async throws {
        let (shell, heartbeat) = try await startFixtureFromAShell(flags: "", afterwards: "exec sleep 30")
        defer {
            kill(shell, SIGKILL)
            kill(heartbeat, SIGKILL)
        }

        kill(shell, SIGKILL)
        #expect(!(try await eventually(within: .seconds(1)) { kill(heartbeat, 0) != 0 }))
    }

    @Test func aPrintedPidIsTakenFromItsWholeLineAmongOtherOutput() async throws {
        let (readEnd, writeEnd) = try makeOutputPipe()
        defer {
            close(readEnd)
            close(writeEnd)
        }
        let text = Array("heartbeat 1\ngrandchild pid 4242\nheartbeat 2\n".utf8)
        try #require(write(writeEnd, text, text.count) == text.count)

        #expect(await offPool { readPrintedPid("grandchild", from: readEnd, within: .seconds(5)) } == 4242)
    }

    @Test(arguments: ["grandchild pid 12", "setsid listener pid 12\n", ""])
    func aReadWithoutItsPidLineEndsAtTheDeadline(printed: String) async throws {
        let (readEnd, writeEnd) = try makeOutputPipe()
        defer {
            close(readEnd)
            close(writeEnd)
        }
        let text = Array(printed.utf8)
        try #require(write(writeEnd, text, text.count) == text.count)

        #expect(await offPool { readPrintedPid("grandchild", from: readEnd, within: .milliseconds(200)) } == nil)
    }

    private static func exitCode(_ outcome: ProcessOutcome) -> Int? {
        guard case .exited(let code) = outcome else { return nil }
        return code
    }

    @Test func thisRunHoldsTheLeaseOnItsPortBlock() throws {
        let base = TestPorts.range.lowerBound
        #expect(TestPorts.bases.contains(base))
        #expect(TestPorts.range.count == TestPorts.span)
        let descriptor = open(TestPorts.lockPath(base: base), O_RDONLY | O_CLOEXEC)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        #expect(flock(descriptor, LOCK_EX | LOCK_NB) == -1)
        #expect(errno == EWOULDBLOCK)
    }

    @Test func aBlockWithAPortSomeProgramHoldsIsSkippedAndReleased() {
        var unlocked: [Int] = []
        let choice = TestPorts.chooseBlock(
            bases: [100, 200, 300], span: 10, tryLock: { _ in true }, unlock: { unlocked.append($0) },
            isHeld: { $0 == 105 || $0 == 209 })

        #expect(choice == TestPorts.BlockChoice(heldPorts: [105, 209], leased: 300..<310, leasedByOtherRuns: []))
        #expect(unlocked == [100, 200])
    }

    @Test func aFreeFirstBlockIsLeasedWithoutTouchingTheOthers() {
        var locked: [Int] = []
        let choice = TestPorts.chooseBlock(
            bases: [100, 200], span: 10, tryLock: { locked.append($0); return true }, unlock: { _ in },
            isHeld: { _ in false })

        #expect(choice == TestPorts.BlockChoice(heldPorts: [], leased: 100..<110, leasedByOtherRuns: []))
        #expect(locked == [100])
    }

    @Test func aBlockAnotherTestRunHasLockedIsSkippedWithoutProbingItsPorts() {
        var probed: [Int] = []
        let choice = TestPorts.chooseBlock(
            bases: [100, 200], span: 10, tryLock: { $0 != 100 }, unlock: { _ in },
            isHeld: { probed.append($0); return false })

        #expect(choice == TestPorts.BlockChoice(heldPorts: [], leased: 200..<210, leasedByOtherRuns: [100]))
        #expect(probed == Array(200..<210))
    }

    @Test func aBlockIsProbedOnlyUntilItsFirstHeldPort() {
        var probed: [Int] = []
        let choice = TestPorts.chooseBlock(
            bases: [100, 200], span: 10, tryLock: { _ in true }, unlock: { _ in },
            isHeld: { probed.append($0); return $0 == 103 })

        #expect(choice == TestPorts.BlockChoice(heldPorts: [103], leased: 200..<210, leasedByOtherRuns: []))
        #expect(probed == [100, 101, 102, 103] + Array(200..<210))
    }

    @Test(arguments: [
        (LoopbackProbe.Outcome.listening, true),
        (LoopbackProbe.Outcome.timedOut, true),
        (LoopbackProbe.Outcome.refused, false),
        (LoopbackProbe.Outcome.failed, false),
    ])
    func aPortCountsAsHeldOnlyWhenSomethingAnswersOrStalls(outcome: LoopbackProbe.Outcome, held: Bool) {
        #expect(TestPorts.isHeld(outcome) == held)
    }

    @Test func whenEveryBlockIsTakenTheChoiceNamesWhoHoldsEach() {
        let choice = TestPorts.chooseBlock(
            bases: [100, 200, 300], span: 10, tryLock: { $0 != 300 }, unlock: { _ in }, isHeld: { $0 == 105 || $0 == 205 })

        #expect(choice == TestPorts.BlockChoice(heldPorts: [105, 205], leased: nil, leasedByOtherRuns: [300]))
    }

    @Test func theExhaustedMessageNamesTheHeldPortsAndTheOtherRuns() {
        let choice = TestPorts.BlockChoice(heldPorts: [45445, 45667], leased: nil, leasedByOtherRuns: [47000])

        #expect(
            TestPorts.exhaustedMessage(choice, waited: .seconds(120))
                == "no test port block became free in 120.0 seconds: ports held by other programs: [45445, 45667]; blocks leased by other test runs: [47000]. Name a port's owner with `lsof -nP -iTCP:<port> -sTCP:LISTEN` and ask them to stop it, or wait for the other test runs to end."
        )
    }

    @Test(.temporaryTree) func aSiblingProjectIsARealDirectoryBesideTheFirst() throws {
        let env = try makeRouterEnv(named: "sibling", project: "first")
        let second = try env.sibling(named: "second")
        let base = URL(fileURLWithPath: env.project).deletingLastPathComponent()

        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: second, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        #expect(second == base.appending(path: "second").path)
        #expect(env.project == base.appending(path: "first").path)
        #expect(env.paths.dataDir == base.appending(path: "data"))
        #expect(env.paths.logsDir == base.appending(path: "logs"))
    }

    @Test func theSuitePortBlocksAvoidEverySmokeRange() throws {
        let script = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "scripts/smoke.sh")
        let text = try String(contentsOf: script, encoding: .utf8)
        let ranges = text.matches(of: #/\$\(\((\d+) \+ \(RANDOM % (\d+)\)\)\)/#).compactMap { match in
            Int(match.1).flatMap { base in Int(match.2).map { base..<(base + $0) } }
        }
        try #require(!ranges.isEmpty, "found no RANDOM port range in scripts/smoke.sh")
        for range in ranges {
            #expect(!range.overlaps(TestPorts.reserved), "smoke draws \(range), inside the unit blocks")
        }
    }

    @Test func aLaunchdJobLauncherIsOnlyBuiltThroughTheTestFactory() throws {
        let testsRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let construction = "LaunchdJobLauncher" + "("
        let walker = try #require(FileManager.default.enumerator(atPath: testsRoot.path))
        var offenders: [String] = []
        for case let relative as String in walker
        where relative.hasSuffix(".swift") && relative != "DirectaDaemonCoreTests/TestSupport.swift" {
            let text = try String(contentsOf: testsRoot.appending(path: relative), encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where Self.constructs(construction, in: line) {
                offenders.append("\(relative):\(index + 1)")
            }
        }
        #expect(offenders == [], "build it with testLaunchdJobLauncher()")
    }

    @Test func noDaemonCoreSuiteNamesAPortInTheLeasableRangeByLiteral() throws {
        let suites = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let exempt = ["TestSupport.swift", "TestSupportTests.swift"]
        let literal = #/\b4[5-8]_?\d{3}\b/#
        var offenders: [String] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: suites.path).sorted()
        where name.hasSuffix(".swift") && !exempt.contains(name) {
            let text = try String(contentsOf: suites.appending(path: name), encoding: .utf8)
            for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            where line.firstMatch(of: literal) != nil {
                offenders.append("\(name):\(index + 1)")
            }
        }
        #expect(offenders == [], "name the port with TestPorts.port(offset)")
    }

    private static func constructs(_ name: String, in line: Substring) -> Bool {
        line.ranges(of: name).contains { range in
            guard range.lowerBound > line.startIndex else { return true }
            let before = line[line.index(before: range.lowerBound)]
            return !(before.isLetter || before.isNumber || before == "_")
        }
    }
}
