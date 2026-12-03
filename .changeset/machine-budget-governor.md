---
"directa": minor
---

Added a machine-wide budget so parallel agent sessions, test suites, typechecks, and builds across every repository share one Mac without fighting over memory. Run heavy commands through `directa budget run -- <command...>` (or keep one lease, a reserved share of memory, across a multi-command script with `directa budget hold --json`), check live leases and the wait line with `directa budget status`, and change the share of memory runs may use with `directa budget set --percent <10-95>` or the Machine budget slider in Settings.

There is nothing to size: directa measures each run's real memory use as it goes. Short checks such as lint, one test file, or a typecheck go in the fast lane (`--fast`) and start ahead of other work. Background work that can wait for idle CPU goes in the idle lane (`--idle`). Everything else runs in the default lane. A run waits only while the share is full, free disk space runs low, or the Mac is in real trouble (heavy swapping, which is memory spilling to disk, or critical memory pressure); an idle-lane run also waits until the CPU has stayed mostly idle for a while. Each wait line says what it is waiting on.

A crashed or killed command gives its share back right away, nested commands share their parent's lease automatically, and leases survive a daemon restart. The older `--mb` flag is still accepted and ignored. The daemon keeps a size-rotated `~/Library/Logs/directa/daemon/budget.log` of every start, wait, and release.
