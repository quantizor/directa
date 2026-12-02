---
"directa": minor
---

`directa doctor` runs in about 2.3 s instead of over 10 s on a multi-project machine (measured locally with 12 registered projects and 2 running servers) by running independent checks concurrently and skipping LaunchAgent checks when inspecting a foreground or non-default daemon.

`directa lock` without `--pause` now warns on stderr without overriding a command's `0` exit code when a running server shares the locked resource, and ignores volatile SQLite `-shm` sidecars and file modification timestamps so read-only queries no longer fail with false mutation errors.

`directa ensure`, `restart`, `wait`, `up`, and `switch` now exit `75` (`EX_TEMPFAIL`) when a health wait times out while every remaining server is still starting, separating slow cold boots from crashes and unhealthy failures. Bare `directa ensure` defaults to the sole server in single-server projects, `down`/`stop`/`unregister`/`status` accept a vanished `--project` path, and `register` / `config init` accept `-- <command...>` plus `register --healthcheck-url <url>`.

HTTP healthchecks now accept `"insecure": true` for local HTTPS dev servers using untrusted development certificates.

Upgrading through Homebrew now hands off running servers instead of stopping them.

Fixed daemon health probes getting stuck paused after DarkWake or headless SSH wakes, prevented read-only status/why/log queries from leaking stopped server entries across deleted worktrees, curbed idle telemetry writes, fixed `directa hook` partial uninstalls and duplicate post-hook paths, removed Spotlight indexing from the menu bar app, and fixed dashboard config reload and log auto-scroll.
