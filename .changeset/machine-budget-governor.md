---
"directa": minor
---

Added a machine-wide memory and CPU budget governor so parallel agent sessions, test suites, typechecks, and builds across all repositories share one budget without fighting over RAM or disk. Run heavy commands through `directa budget run --mb <N> -- <command...>` (or hold a lease across multi-command scripts with `directa budget hold --mb <N> --json`), inspect live leases and the wait queue with `directa budget status [--json]`, and adjust the usable RAM and CPU share from `directa budget set --percent <10-95>` or the new Machine budget slider in Settings.

Leases are bound to the open daemon socket, so crashed or killed commands release their share immediately with no stale locks. Small jobs jump ahead of waiting large runs (capped so large runs never starve) and burst above the budget while live free memory and disk are healthy, with an optional `--priority auto|fast|normal` override; nested commands bypass automatically via `DIRECTA_BUDGET_LEASE`, and registered projects waiting on low free disk receive a project-scoped cleanup hint. Session-start hooks now advertise the budget commands with `--mb` sizing guidance across every repository whenever the daemon is running, and the daemon writes a size-rotated `~/Library/Logs/directa/daemon/budget.log` recording admissions, wait times, hold times, and reclaims.
