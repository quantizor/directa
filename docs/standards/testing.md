# Testing standards

Depth behind the testing rules in AGENTS.md.

## Measuring coverage

The bar: above 80% of lines on DirectaKit and DirectaDaemonCore.

Measure with `swift test --enable-code-coverage`, which prints nothing itself, then `xcrun llvm-cov report` against `.build/debug/DirectaKitTests.xctest/Contents/MacOS/DirectaKitTests` plus `-object` for the DirectaDaemonCoreTests and DirectaCLITests binaries at the same layout (Swift Build writes one bundle per test target), with `-instr-profile=.build/out/Products/Debug/codecov/default.profdata` and `-ignore-filename-regex='(Tests|checkouts|\.build)/'`; read the Lines column, because the toolchain emits no branch data at all and every Branches row is zero.

## Reading a run that hit the deadline

`error: test run exceeded <N>s; tests still running:` lists each test (as `Target.Suite/name()`) whose Swift Testing `testStarted` event has no `testEnded`, `testSkipped`, or `testCancelled` event; a parameterized test is listed once, and a `(none: ...)` line means the hang sits outside any test body or before the first test.

## Test targets and helpers

- Targets: DirectaKitTests is the unit-test target of record and holds the schema goldens; DirectaDaemonCoreTests drives a real Router over temp paths; DirectaCLITests covers CLI-only behavior with @testable import of the executable (argument parsing, lock notices, identity verdict).
- TestSupport.swift (Tests/DirectaDaemonCoreTests) is the one home for the fixture-server lookup, the shared Router test env and call helpers, and a test's raw posix_spawn (spawnBare: close-on-exec by default, since a child that inherits a concurrent test's pipe stalls that pipe's reader, and every caller waiting on it, for the child's lifetime; and a reset signal mask and dispositions by default, since a spawn from a pool or Dispatch thread otherwise hands the child a blocked SIGTERM).
- TestSupport.swift is also the home for test ports: each test process leases one block of `span` ports from TestPorts on first use (an exclusive flock per block on a file in /tmp, held for the life of the process and dropped by the kernel however the process exits, so two worktrees running at once never share one), a test names its port as an offset into the block (`TestPorts.port(111)`, never a literal, which a test enforces), and fixture reaping is scoped to dead parents whose port is in the run's own block, so a concurrent run and smoke.sh are both left alone.
  - Every block stays clear of each range scripts/smoke.sh draws from (`theSuitePortBlocksAvoidEverySmokeRange` reads the script itself).
  - The flock guards only directa's own runs, so a block is also skipped (and its flock released) when any port in it already has a loopback listener from another program (LoopbackProbe over both families; a connect that times out counts as held). `chooseBlock` is that decision with the lock and probe injected.
  - When every block is locked by another run or has a held port, the lease retries every 100 ms to a clock deadline (`leaseDeadline`), then stops the process with a message naming the held ports, the blocks other runs lease, and the `lsof` command that names a port's owner.
- Tests/DirectaTestSupport/Polling.swift is the one home for waiting on a condition whose timing a test does not control (firstAnswer, eventually, awaitExit: deadline-bounded, suspending between checks); a test proving something never happens asserts `!eventually(...)` over the whole window rather than sleeping.
- Tests/DirectaTestSupport/TemporaryTree.swift (a library target every test target depends on) is the one home for a test's scratch directories: a `.temporaryTree` suite or test gets a tree per test case, removed however the case ends, and a test source that calls Foundation's temp directory directly fails TemporaryTreeTests.
- Tests/DirectaTestSupport/OffPool.swift is the one home for a test's work that blocks its thread (offPool) and for running a setup process (TestProcess): a test body runs on the same cooperative pool as every parallel suite and the daemon code under test, so a process wait, semaphore, pipe read, or sleep-poll there goes through offPool, and a gate a test holds a job on opens however the test's wait ends.
- The same holds for TestSupport.swift's gates (Latch, SpawnGate, AdoptGate), which open synchronously so a test opens each in a `defer` declared after the `async let` or Task that waits on it: a scope unwinds in reverse order, so a defer declared earlier runs after the implicit await and a failed `#require` hangs the whole run.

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
