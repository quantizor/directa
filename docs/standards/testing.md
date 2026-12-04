# Testing standards

Depth behind the testing rules in AGENTS.md.

## Test runners

`make test` and `make test-narrow-pool` remove the user temp dir's day-old `directa-run.*` and `directa-test-*` trees (best effort: a failed removal never fails the run) and run scripts/sweep-swift-temp.sh; `make test` then runs scripts/run-tests.sh, and `make test-narrow-pool` runs scripts/test-narrow-pool.sh, which sources run-tests.sh for its build, bundle, and deadline steps. CI's Test step runs `make test`. Both scripts run only through make, which exports `TEST_PARALLEL_WIDTH`; a direct run of the suites fails saying so.

- Build: `swift build --build-tests`, then each test bundle runs through the toolchain's `swiftpm-testing-helper` directly, never through `swift test`, because `swift test` goes through a SIP-protected /usr/bin shim that strips `DYLD_INSERT_LIBRARIES`, which the narrow-pool watcher loads through. A toolchain with no helper at `<toolchain bin>/../libexec/swift/pm/swiftpm-testing-helper` fails the run with that path.
- Filter: `make test FILTER=<swift-testing filter>` passes `--filter` to every bundle.
- Parallel width: each run sets `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH` to `TEST_PARALLEL_WIDTH` (the Makefile's one value). Unset, Swift Testing starts every test at once, and on a three-core CI runner that opening burst leaves ready work waiting seconds for a cooperative-pool thread, so the suites' wall-clock bounds (a deadline, a "fails fast" check) miss; the cap keeps that wait short without lengthening the run. A toolchain before Swift 6.3 ignores the variable without a word, which is why CI's Toolchain step fails below 6.3.
- Deadline: `TEST_DEADLINE_SECONDS` (default 240, a whole number above 0, else exit 2). Past it, the runner kills every process tagged with the run, lists the tests still running (reading that list: below), and exits 124.
- Isolation: `DIRECTA_TEST_RUN_ID` and `DIRECTA_TEST_TEMP_ROOT` name a fresh `directa-run.*` directory in the user temp dir. A run that leaves a process tagged with it fails, listing and killing each one; a run that leaves a tree in it fails and keeps the directory for inspection.
- No test started: the helper exits 69 when a filter matches no test in a bundle.

  When a bundle starts no test (an empty event stream), `run-tests.sh`:
  - the helper exited 69 and a filter was given: skips the bundle with a line saying so
  - otherwise: fails the run, since a bundle that ran nothing proves nothing
  - unless every bundle was skipped: fails the run, naming the filter as matching nothing
- Crash: a helper exit of 139 is a crash in the test process, reported as a `swiftpm-testing-helper` entry in ~/Library/Logs/DiagnosticReports.

`make test-narrow-pool [ARGS="<swift-testing args> | --self-test"]` runs the same bundles under that deadline with Swift's cooperative pool narrowed to a CI runner's size, so a test or daemon path that blocks a pool thread (a semaphore, a process wait, a pipe read, a sleep) fails on a many-core laptop as it would stall CI.

- How: it builds scripts/narrow-pool/narrow-pool.c into `.build/narrow-pool` and inserts it into the helper process (`DYLD_INSERT_LIBRARIES`, which the library removes so the processes a test spawns run unmodified). The library parks every default-QoS cooperative thread past `NARROW_POOL_WIDTH` (default 3) and, every 100 ms, reports a pool thread that has waited on an event (a semaphore, a condition, a child process, a pipe read or poll, a sleep, a Mach message) for `NARROW_POOL_BLOCKED_SECONDS` (default 1).
- Output: the Swift Testing report, one `[narrow-pool] BLOCKED:` line with the waiting thread's stack per episode (repeated demangled at the end), a full `sample` of the process per episode beside the run log, and the run log's path.
- Fails on every run-tests.sh failure above, and when a pool thread was reported blocked or the pool was not narrowed in a bundle.
- `--self-test`: runs only the library's own checks (a thread-churning process survives the watcher; a pool thread blocked on a semaphore is reported with its waiting function). Run it after editing narrow-pool.c.
- Blind spots: a wait under the threshold however often it repeats; a thread spinning in user space or waiting through a call outside the list (a contended `os_unfair_lock`); work at another QoS class, which keeps every core.

## Measuring coverage

The bar: above 80% of lines on DirectaKit and DirectaDaemonCore.

Measure with `SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=<the Makefile's TEST_PARALLEL_WIDTH> swift test --enable-code-coverage`, the one sanctioned run outside scripts/run-tests.sh: run-tests.sh has no coverage path, and a coverage run measures and gates nothing. It runs without the deadline, so a hung test hangs it (stop it and run `make test`, which names the hung test), and without the leftover-process and leftover-tree checks. It prints nothing itself; then run `xcrun llvm-cov report` against `.build/debug/DirectaKitTests.xctest/Contents/MacOS/DirectaKitTests` plus `-object` for the DirectaDaemonCoreTests and DirectaCLITests binaries at the same layout (Swift Build writes one bundle per test target), with `-instr-profile=.build/out/Products/Debug/codecov/default.profdata` and `-ignore-filename-regex='(Tests|checkouts|\.build)/'`; read the Lines column, because the toolchain emits no branch data at all and every Branches row is zero.

## Reading a run that hit the deadline

`error: test run exceeded <N>s; tests still running:` lists each test (as `Target.Suite/name()`) whose Swift Testing `testStarted` event has no `testEnded`, `testSkipped`, or `testCancelled` event; a parameterized test is listed once, and a `(none: ...)` line means the hang sits outside any test body or before the first test.

## Test targets and helpers

- Targets: DirectaKitTests is the unit-test target of record and holds the schema goldens; DirectaDaemonCoreTests drives a real Router over temp paths; DirectaCLITests covers CLI-only behavior with @testable import of the executable (argument parsing, lock notices, identity verdict).
- TestSupport.swift (Tests/DirectaDaemonCoreTests) is the one home for the fixture-server lookup, the shared Router test env and call helpers, and a test's raw posix_spawn.
  - spawnBare passes `POSIX_SPAWN_CLOEXEC_DEFAULT` (the child gets only stdin, stdout, and stderr), since a child that inherits a concurrent test's pipe stalls that pipe's reader, and every caller waiting on it, for the child's lifetime. It also empties the child's signal mask and resets every disposition (`POSIX_SPAWN_SETSIGMASK`, `POSIX_SPAWN_SETSIGDEF`), since a spawn from a pool or Dispatch thread otherwise hands the child a blocked SIGTERM and a teardown test passes or fails on which thread spawned it. The caller reaps the child; a bare spawn has no `swift-subprocess` reaping it, and a zombie answers `kill(pid, 0)` as alive.
  - captureOutput reaps with `waitpid`, never Foundation's `Process`, whose `waitUntilExit` spins a run loop on the calling cooperative thread; it blocks, so it is for synchronous setup only (async code uses `TestProcess`).
  - The first fixture-server lookup in a test process reaps strays once. It kills only processes whose parent is gone (`ppid` 1): a fixture whose command line names a port in this process's own block, and a process whose command line names a tree under a `make test` run root whose owner pid is dead. A run root counts only directly in the per-user temp dir, and a missing or unreadable owner file counts as alive, so nothing a live run or smoke.sh owns is touched. After killing, it waits for the kernel to free the listening sockets before any suite spawns.
  - Test launchd jobs carry a test-only label prefix (built only through the test factory, which a test enforces), so the live daemon's `doctor`, its leftover-job reap, and a concurrent smoke.sh never see a test job as a real leftover. A made-up root identity uses `unissuedUniqueID` (`UInt64.max`, a kernel unique id no process carries), since a neighbor of a real id names whatever process the machine created next and the lineage walk would signal its children.
- TestSupport.swift is also the home for test ports: each test process leases one block of `span` ports from TestPorts on first use (an exclusive flock per block on a file in /tmp, held for the life of the process and dropped by the kernel however the process exits, so two worktrees running at once never share one), a test names its port as an offset into the block (`TestPorts.port(111)`, never a literal, which a test enforces), and fixture reaping is scoped to dead parents whose port is in the run's own block, so a concurrent run and smoke.sh are both left alone.
  - Every block stays clear of each range scripts/smoke.sh draws from (`theSuitePortBlocksAvoidEverySmokeRange` reads the script itself).
  - The flock guards only directa's own runs, so a block is also skipped (and its flock released) when any port in it already has a loopback listener from another program (LoopbackProbe over both families; a connect that times out counts as held). `chooseBlock` is that decision with the lock and probe injected.
  - A block's probe stops at its first held port. When every block is locked by another run or has a held port, the lease retries every 100 ms to a clock deadline (`leaseDeadline`), then stops the process with a message naming the first held port of each blocked block, the blocks other runs lease, and the `lsof` command that names a port's owner.
- Tests/DirectaTestSupport/Polling.swift is the one home for waiting on a condition whose timing a test does not control (firstAnswer, eventually, awaitExit: deadline-bounded, suspending between checks); a test proving something never happens asserts `!eventually(...)` over the whole window rather than sleeping.
- Tests/DirectaTestSupport/TemporaryTree.swift (a library target every test target depends on) is the one home for a test's scratch directories: a `.temporaryTree` suite or test gets a tree per test case, removed however the case ends, and a test source that calls Foundation's temp directory directly fails TemporaryTreeTests.
- Tests/DirectaTestSupport/OffPool.swift is the one home for a test's work that blocks its thread (offPool) and for running a setup process (TestProcess): a test body runs on the same cooperative pool as every parallel suite and the daemon code under test, so a process wait, semaphore, pipe read, or sleep-poll there goes through offPool, and a gate a test holds a job on opens however the test's wait ends.
- The same holds for TestSupport.swift's gates (Latch, SpawnGate, AdoptGate), which open synchronously so a test opens each in a `defer` declared after the `async let` or Task that waits on it: a scope unwinds in reverse order, so a defer declared earlier runs after the implicit await and a failed `#require` hangs the whole run.

## Writing a process or daemon test

- A test that asserts a refusal or an empty answer sits beside a positive control on the same input shape, because a function that refuses everything passes the refusal alone (ProcessTreeTests pairs `narrowed`'s refusals with the runner's own pid, and each lineage and stranger-root refusal with a seed or identity that does answer).
- A test that asserts a trapping conversion is refused passes by returning; a regression crashes the whole bundle (helper exit 139) rather than failing one case.
- A session-sweep test spawns its root with `spawnBare(..., flags: POSIX_SPAWN_SETSID)`, which matches the launcher's `createSession`, and first requires that the root leads its session. Foundation's `Process` starts a new process group but no session, so the sweep's own-session guard refuses its child, and the test passes without reaching the sweep.
- A test that reads a fixture server's `out` lines from the structured log leaves out the fixture's own lines (its `listening on` line and its heartbeats, which reach the log in blocks or not at all because its stdout is a spool file).
- A test that writes to an adopted spool with no usable recorded position (a spool replaced during the handoff) keeps writing until a line shows in the log: the adopting daemon's tailer starts at the spool's end on its first drain, which can land after a single write.
- A test that leaves a server for a Router to supervise ends the process and waits until every Router involved reports the server `crashed` or `stopped`, so no state write lands in the test's tree after the test returns.

## fixture-server modes

Sources/fixture-server is the test double for a real dev server. Modes compose:

```text
    --listen-tcp PORT      accept TCP connections (healthcheck target)
    --exit-after SECONDS   terminate itself after a delay
    --code N               exit code to use with --exit-after
    --spawn-grandchild     spawn a `sleep 1000` child (group-kill verification).
                           Foundation's Process puts it in its OWN process group,
                           so a group-directed kill cannot reach it and only the
                           daemon's descendant snapshot can find it
    --grandchild-after S   delay that spawn (or the --setsid-listener spawn),
                           which is what puts it past the supervisor's early
                           snapshot and makes the teardown race deterministic
                           instead of load-dependent
    --setsid-listener PORT spawn a copy of this fixture listening on PORT in a
                           session of its own (POSIX_SPAWN_SETSID), so neither
                           the root's group nor its session can reach it and
                           only a descendant snapshot taken while the root
                           still parents it can. Prints `setsid listener pid N`
    --exit-after-spawn     exit with --code the moment the setsid listener is
                           spawned, so no snapshot refresh can land between the
                           spawn and the root's exit
    --orphan-grandchild    background a `sleep 1000` through a shell that then
                           exits, so the sleep reparents away from this process
                           but keeps its session. A parent-chain sweep can no
                           longer find it; only a session sweep can. Prints
                           `grandchild pid N` so a teardown test can verify it
    --orphan-grandchild-ignterm
                           same, but the shell traps SIGTERM to ignore, and the
                           backgrounded sleep inherits that ignore: it answers
                           the first SIGTERM pass by ignoring it, so only an
                           escalation pass can reach it
    --ignore-sigterm       install SIG_IGN for SIGTERM (escalation verification)
    --emit-binary          write raw non-UTF8 bytes into stdout once
    --err-lines N          write N lines to stderr at startup (error-tally fixture)
    --flood                write lines as fast as possible, only while the
                           process that started this one lives: a flood exits
                           when that process exits, or at once if it is gone
                           before the watch is armed (ppid already 1), so a
                           test run killed part way never leaves one burning
                           a core under launchd. No other mode is tied to its
                           parent, since the teardown fixtures exist to
                           outlive theirs
    --print-file PATH      print `config: <first line>` of PATH once at startup,
                           which is how a watch test proves the RESTARTED process
                           read the new file rather than only that a pid changed
    --touch-file PATH      rewrite PATH every 300ms (self-write loop fixture)
    --quiet                print no heartbeats, for a test that writes the
                           spool itself: the fixture's stdout keeps its own
                           offset, so a heartbeat flushed later overwrites
                           the test's bytes
    Default behavior: print a heartbeat line every 200ms.
```
