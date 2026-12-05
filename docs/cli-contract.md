# directa CLI contract

The JSON surface agents depend on. Every schema here is generated from the Codable types in `Sources/DirectaKit` and locked by golden-file tests. All timestamps are ISO-8601 UTC with milliseconds. Timeouts are seconds.

## Envelope

Success: the command's result object on stdout. Failure with `--json`: `{"ok": false, "error": {"code", "message", "hint"}}` on stdout; `hint` is the literal remediation command when one exists.

Stable `error.code` values: `already-exists`, `config-invalid`, `daemon-starting`, `daemon-unreachable`, `internal-error`, `not-found`, `not-trusted`, `port-drift`, `port-held`, `project-still-exists`, `request-too-large`, `resource-locked`, `resource-mutated`, `spawn-failed`, `usage`, `version-mismatch`. (Grows append-only.)

Each connection opens with a daemon `hello` frame carrying `proto` and `daemonVersion`. A `proto` that differs from the client's fails `version-mismatch`, naming both protocols and versions, hint `run: directa daemon restart`.

A request line with no newline yet is capped at a fixed size, far above the largest legitimate request (a whole devservers.json through `project.writeConfig`). Exceeding it answers `request-too-large` with no `hint` and closes the connection: the cause is a client writing raw NDJSON without a newline, which no `directa` command fixes. Responses are uncapped (`directa logs` without `--tail` can answer tens of megabytes).

Exit codes:

- 0: ok
- 1: operation failed (crash, timeout, conflict)
- 2: `usage` (directa's own validation, through the envelope under `--json`)
- 3: daemon unreachable
- 4: named server not found
- 64 (`EX_USAGE`): the argument parser rejected the command line (an unknown option, an unexpected argument, a missing `--`); its message and usage go to stderr, with no envelope even under `--json`
- 75 (`EX_TEMPFAIL`): a health wait (`wait --healthy`, `ensure`, `restart`, `up`, `switch`) timed out while every shortfall server is still `starting`; the human line says the server is still starting and names `directa wait <name> --timeout <seconds>`. Crashes, failures, unhealthy servers, other timeouts, and `wait --stopped` exit 1.

When the current directory no longer exists (a removed worktree), a project-scoped command:

- by default: fails `usage` (exit 2) at once, saying the current directory is gone, hint `run: directa status --all`; it never walks a relative path
- `lock`, even with `--project`: refuses the same way (its command runs in the caller's directory)
- a session hook or `statusline`: stays silent (Antigravity's hook writes its empty envelope)

`--project` must name an existing directory; a project name fails `usage` (exit 2) rather than reading as an empty project. Teardown and inspection commands (`down`, `stop`, `unregister`, `status`) also accept a vanished absolute or `~`-prefixed path (a removed worktree), resolved through its nearest existing ancestor.

Every `--timeout` and `--acquire-timeout` takes seconds from 0 to 86400. Anything else (text, `inf`, `nan`, a negative or larger number) fails `usage` (exit 2) before any request reaches the daemon, naming the flag, the value, and the range.

## Environment

- `DIRECTA_SOCKET`: the daemon socket every command talks to.
- `DIRECTA_DATA_DIR` / `DIRECTA_LOGS_DIR`: the CLI's local data and logs directories (the counterparts of `ddirecta --data-dir` / `--logs-dir`). Without `DIRECTA_SOCKET`, the socket is `<data dir>/daemon.sock`, matching a daemon started with `--data-dir` alone. An empty value counts as unset. `daemon.info` reports the answering daemon's `dataDir` and `logsDir`.
- When any of the three is set:
  - auto-bootstrap is off: a command never installs or starts the background agent, which runs only the default locations
  - `daemon install|start|restart|uninstall` and `uninstall` (any flags) refuse `usage` (exit 2) before touching anything, naming the variables, hint `run: env -u DIRECTA_DATA_DIR -u DIRECTA_LOGS_DIR -u DIRECTA_SOCKET directa <command>`
  - `daemon stop` stops whichever daemon the resolved socket reaches (how a daemon started by hand with `--socket`/`--data-dir`/`--logs-dir` is stopped)

## ServerStatus (the core schema)

```jsonc
{
  "blockedOn": "interactive-auth",  // present when the last runs died the way an interactive credential prompt blocks: self-exit, nonzero, bounded tens-of-seconds lifetime, repeatedly, without ever passing a healthcheck. Heuristic, in directa's own words; clears when a run dies differently or a healthcheck passes
  "declaredPort": 3000,          // committed / ad-hoc declaration
  "effectivePort": 3742,         // what this run binds (override, overlay, sibling rebind, or declared)
  "errorSummary": { "count": 3, "firstAt": "…", "lastAt": "…" },  // stderr tally for the last run; present once it turns crashed/failed/unhealthy
  "heads": { "admin": "http://admin.myproj.localhost:3742/" },    // multi-headed server: display name → URL (follows effective host/port)
  "healthcheck": "http",        // "http" | "tcp" | "none"
  "icon": "assets/icon.png",    // absolute path after config validation, when the config declares one
  "lastExit": { "at": "…", "code": 1, "signal": null },   // exit of the run that just ended (crashed, failed, or stopped). Absent on the run that replaced it, including while that run is still starting
  "lastHealthAt": "…",          // when the current run last passed a health check; absent until it does, and cleared when the run ends
  "lastHealthCheck": { "at": "…", "detail": "HTTP 500", "failures": 4, "passed": false },  // the current run's latest health check; `failures` counts the failed checks in a row ending at it (0 when it passed), `detail` says why it failed (absent on a pass). Absent until the run's first check and on a server with healthcheck "none"; cleared when the run ends
  "locks": ["d1"],               // resources this server holds while running; `directa lock <resource> -- …` gets exclusive access without stopping it
  "logPath": "~/Library/Logs/directa/myproj-a1b2c3d4/web/current.log",
  "observedPort": 3742,          // from post-healthy listen scan; must match effectivePort or the server fails with port-drift
  "phase": "running",            // stopped|starting|running|unhealthy|stopping|crashed|failed
  "pid": 4242,
  "portConflict": {              // present when a conflict was handled or is latent / fatal
    "declaredPort": 3000,
    "effectivePort": 3742,
    "holder": "web@/Users/me/code/myproj",
    "message": "port 3000 held by sibling; rebound to 3742",
    "state": "rebound"           // "rebound" | "held" | "drift" | "foreign" | "shared"
  },
  "ports": { "admin": 3743 },    // resolved named secondaries when the spec declares `ports`
  "project": "/Users/me/code/myproj",
  "recentLogTail": ["…"],       // crashed/failed only
  "server": "web",
  "spawnError": { "errno": 2, "message": "…" },            // failed only
  "specStale": false,           // the merged config differs from the spec the current run started with; a run started by restart, ensure, or start is never stale until the config changes again
  "terminalEvidence": ["…"],    // short out/err/sys lines persisted across ensure truncate / daemon rehydrate, for `why`
  "uptimeSec": 123,
  "url": "http://myproj.localhost:3742/",
  "worktree": "review",         // present only when the server runs from a linked git worktree: display label, host unaffected
  "mainProject": "myproj"       // with worktree: the main checkout's slug, so displays read "myproj · review"
}
```

## Commands and behavior

- `directa status [name] [--all] --json` → `{servers: [ServerStatus], trusted?}`.
  - A named lookup matching nothing exits 4 (`not-found`); an unnamed one always exits 0 (`{"servers": []}` in an unconfigured project).
  - `--all` is machine-wide (every registered project) and auto-prunes checkouts whose path is gone; `trusted` appears only on a scoped query.
  - Human mode: an unnamed scoped query that finds no servers while other projects have some names `directa status --all` (the JSON is unchanged).
- When a server name is missing from the resolved project (every command that takes a name, CLI or daemon side), the `not-found` looks for the name in the other registered projects, never resolving into one on its own:
  - none has it: hint `run: directa status --all`
  - exactly one: the message names that project; the hint is the same command with `--project '<path>'`
  - several: the message names every defining project path; hint `run: directa status --all <name>`
  - unless the project is a linked worktree: its own message says copying devservers.json into the worktree keeps the worktree's own server, and `--project` with the main checkout's path acts on the main checkout's server instead
- `directa register --name N (-- <command...> | --cmd word --cmd word …) [--port P] [--cwd D] [--healthcheck-url URL] [--write [--force]] --json` → `{server: ServerStatus}`.
  - The command goes verbatim after `--` (preferred when argv carries `--` or flags) or as one `--cmd` per argv word (dash-prefixed values accepted); both fails `usage`.
  - `--healthcheck-url` sets an `http` healthcheck from an absolute HTTP(S) URL or a `/`-rooted path (which requires `--port`).
  - The spec is validated like a committed one: a name carrying `::`, an empty command, an out-of-range port or healthcheck value fail `config-invalid`.
  - `--write` also merges the server into devservers.json, keeping every other entry; an existing entry of the same name fails `already-exists` unless `--force`.
- `directa unregister <name> --json` → `{}`.
  - A name not registered ad hoc (including one declared only in committed devservers.json) fails `not-found`.
  - A server with a process (running, starting, or failed for its port with the process up) is stopped through the normal stop path; unregister waits for the exit before dropping the registry entry and the log directory.
  - The server always ends with no restore-at-launch intent, so a committed server of the same name does not return at the next daemon launch.
  - A stop that does not finish in time keeps the log directory for `doctor`. A process that had not appeared yet is stopped when it does; one still running at the next daemon launch is stopped then if its start time matches the recorded one (a reused pid is left alone).
  - A `restart` of the server in flight when unregister lands does not start it again; its result carries `reason: "stopped"`.
- `directa start <name> [--port P] --json` / `directa stop <name> --json` → `{server: ServerStatus}`. `start` returns at spawn with `phase: "starting"` (block with `wait` or `ensure`), joining an attempt already starting rather than spawning again; `--port` works as on `ensure`. `stop` of a stopped server exits 0.
- `directa ensure [<name>] [--port P] [--timeout 60] --json` → `{reason?, server}`.
  - Without `<name>`: selects the project's sole declared or registered server; with several, fails `usage` (exit 2) listing them (or how to register one when none exist).
  - `--port` overrides the committed port for this run, through the same effectivePort pipeline as sibling rebind and `directa.local.json`.
  - When the server is, ensure:
    - running, with the latest health check for this process passed: does nothing
    - running, with that check failing: waits without restarting
    - starting: joins the in-flight attempt (single-flight; concurrent ensures never double-spawn)
    - stopping: waits for the stop, then ensures with what is left of `--timeout`; `reason: "timeout"` when the stop outlasts it
    - unhealthy: restarts it as one daemon-side stop-then-spawn (the restart's port re-check included), recording the stop with detail `restarted by ensure: unhealthy`, and blocks until healthy
    - stopped, crashed, or failed: starts it and blocks until healthy
  - Fails fast once the phase turns crashed or failed.
  - `reason` is `"crashed"|"failed"|"stopped"|"timeout"`; present ⇒ exit 75 or 1 (Exit codes), with `lastExit`/`spawnError`/`recentLogTail` forensics in `server`.
- `directa wait <name> [--healthy|--stopped] [--timeout 60] --json` → `{reason?, server}`.
  - `--healthy` (default) rides through non-terminal transitions (another session's restart) and fails fast on crashed, failed, or stopped. It resolves only once a check has passed for the current process (never its predecessor), and keeps blocking while the latest checks fail even when `phase` still reads `running`. Human mode: a shortfall on crashed or stopped names `directa ensure <name>`.
  - `--stopped` resolves once the server has no live process (stopped, crashed, or failed with its process gone). A server failed for its port whose process runs keeps the wait open, and a human-mode timeout on one names `directa stop <name>`.
- Port pre-check, on every start-shaped path (`start`, `ensure`, `up`, `switch`, a lock resume, boot recovery) when the target is not already up: resolves `effectivePort`, then when the port is held:
  - by a managed sibling (same git common-dir): auto-rebinds and continues (`portConflict.state: "rebound"`) to a block (primary, span, named offsets) with no listener that clears every port a live managed server holds (a declared `portSpan` reserves its whole block)
  - by an unrelated managed server: `port-held` naming that server and project
  - by an unmanaged listener: `port-held` with pid and command when lsof names it
  - by the target itself: no conflict (its own run)
  - under `up`/`switch`, unhandled: fails the whole rollout with `port-held`
- A server holds its whole claim while `running`, `starting`, or `unhealthy` (never `stopping`); a server failed for its port holds the port it was seen listening on while its process lives. The holder scan covers live supervisors and holders recorded in state whose pid is alive. The listener probe tries both loopback families and runs before the holder scan, so a run a concurrent request just spawned reads as managed.
- After first-healthy, `observedPort != effectivePort` ⇒ `port-drift` (a Vite silent bump is not healthy).
- When one transition stops a run and spawns the next (`restart`, a watch-sweep restart, `start`/`ensure` over a port-failed run), it re-checks between stop and spawn, waiting a bounded time until no claimed port has a listener that belongs to the stopped run, cannot be attributed, or sits on a port idle before the stop (an outside listener on a port already busy before the stop is the shared or foreign case and does not block). When a listener remains:
  - the server's sys log names it (pid, command, whether it was the stopped run's) and the transition fails `port-held` naming it, hint `run: directa why <name> --project '<path>'`
  - the server is left stopped
  - a multi-name `restart` ends at that entry: earlier entries stay restarted; later ones keep their spec, port, and url (preparing a spawn never alters a live run's reported spec)
  - a watch-sweep restart records a `stopped` event whose detail names the held port
- After first-healthy, every pid listening on `effectivePort` is compared with the server's process tree (a passing check proves something answered, not this server). When the listeners are:
  - inside and outside the tree: `portConflict.state: "shared"`, phase untouched (a v4-only listener beside a v6 wildcard bind, for instance)
  - all outside: `portConflict.state: "foreign"`; the phase becomes `failed` only when one is another server this daemon supervises (provable theft), and an unattributable one is annotated and left running (a container-backed or daemonizing server's socket is held by a process directa never parented)
  - none reported: nothing is recorded (lsof can be unavailable); when lsof answered and named no listener, the sys log says so (another process answered the check)
- A server failed for `port-drift` or a proven foreign owner keeps its process: `stop`, `unregister`, and forgetting its project stop it; `start`/`ensure` stop it before the next spawn; `lock --pause` stops it like any running declarer and a non-pausing `lock` lists it live; a status read keeps its spawn settings (an overridden or rebound port, the url built from it).
- Every status read, the machine-wide sweep and `why` included, annotates latent port conflicts, so a stopped server names the holder keeping it down.
- `directa.local.json` (project root, gitignored by convention): a partial per-server overlay merged after committed `devservers.json` (port, portEnv, portSpan, ports, command, cwd, env, url, host, heads, healthcheck, shell). `portSpan` claims a consecutive block from the effective primary; `ports` names secondaries as `{ "offset": N, "env"? }` (moves with sibling rebind) or `{ "port": N, "env"? }` (absolute, machine-singleton). Overlapping `portSpan` and named offsets is a config error.
- `errorSummary` is arithmetic over the log, never the lines, so the session-context hook can report piled-up errors without emitting attacker-influenceable child output; `directa why` shows the lines.
- `terminalEvidence` / `recentLogTail`: short out/err/sys lines captured at terminal transitions and persisted across ensure truncate and daemon rehydrate, so `why` still sees a refusal after a retry.
- Healthchecks: an explicit `healthcheck` block wins; else a declared `port` implies a TCP probe; else healthy means alive past a 2s stabilization window. `ServerStatus.healthcheck` names which, so `none` marks `running` unverified.
  - An `http` healthcheck passes on status 200-399 and fails otherwise with detail `HTTP <status>`.
  - An `http` healthcheck accepts `insecure: true` to skip TLS certificate verification (untrusted or self-signed local HTTPS).
  - `unhealthyAfter` applies only after first-healthy; a slow boot stays `starting`.
  - `timeoutMs` bounds each probe in full (an HTTP answer inside it passes however slow).
  - A probe falls back from IPv4 to IPv6 only when IPv4 was refused, never after a timeout.
- `directa logs <name> [--follow] [--tail N | --head N] [--all] [--since 5m|ISO] [--since-mark <id>] [--grep RE] [--stream out|err|sys|mark] --json` → one `{at, stream, text}` object per line on stdout. When the request names:
  - none of `--tail`/`--head`/`--since`/`--since-mark`/`--follow`/`--all`: an implicit client-side `tail: 200` (against any daemon version)
  - `--head N`: the oldest N matches of the window (read what was skipped: `--since <ts> --head 200`); fails `usage` with `--tail`, `--all`, or `--follow`
  - `--all`: the full history; fails `usage` with `--tail`; a no-op on the tail beside `--since`/`--since-mark`
  - `--follow`: its own initial backlog, `tail: 50`
- `logs --grep` is the Swift Regex dialect; a pattern that fails to compile or nests an unbounded quantifier inside another (the `(a+)+` family, minutes of CPU on one line) fails `usage` without running.
- `logs --follow` polls past the daemon's cursor (restart-safe): the first answer seeds it even when nothing matched; each poll returns exactly the lines appended since, same-millisecond lines included; stdout flushes per poll. Under `CLAUDECODE=1` with stdout not a terminal, it prints one stderr line pointing at `directa monitor <name>` and the Monitor tool.
- `logs --head` and `--follow` against a daemon whose answer lacks `cursor` fail `version-mismatch` (exit 3, hint `run: directa daemon restart`).
- Structured lines are sanitized (ANSI/OSC escapes stripped, NULs removed, CR spinner rewrites collapsed to the final frame); timestamps are per-file monotonic.
- `logs.query` wire fields (all optional, append-only both ways; an older client's params and an older daemon's result still decode):
  - `LogCursor` `{at, count, position?}`: every record before `at`, plus the first `count` records stamped exactly `at` (all streams, file order), lie behind it. `{"at":"1970-01-01T00:00:00.000Z","count":0}` is the cursor of a family with no records. `position` `{file, offset}` appears once `count` reaches the daemon's threshold (a large same-millisecond run, as after a backward clock step): `file` is the inode number of the log file holding the newest record behind the cursor (kept across a rotation's rename), `offset` the byte just past that record. A poll resumes at that byte, and the next cursor's `count` adds what arrived to the one sent. A position that no longer names a record ending there stamped `at` (rotated out of the family, or made up) is ignored and `count` applies; callers pass a cursor back exactly as received.
  - `LogStreamCounts` `{err?, mark?, out?, sys?}`: one number per stream, always an object. `LogStreamTotals` `{err, mark, out, sys}`: the same with all four fields.
  - Params: `after: LogCursor` (exclusive lower bound), `head: N` (oldest N matches), `tailByStream: LogStreamCounts` (newest N per stream, so one stream's burst never crowds another out; nil leaves a stream untrimmed, 0 excludes it), `maxLineCharacters: N` (each text cut to N characters, the last being `…`). Refused `usage` with a hint: `after` with `since` or `sinceMark`; `tail` with `tailByStream`; `head` with `tail` or `tailByStream`; any negative count (`after.count`, `head`, `tail`, a `tailByStream` field); `maxLineCharacters` below 1.
  - Result: `cursor: LogCursor` on every answer, even an empty one (the position after the family's newest record when the query ran; the next `after`); `totals: LogStreamTotals` only when the query carried `after` or `tailByStream` (records matched per stream before trimming, so `totals` minus the returned lines is what the trim withheld). A `head` query without `after` carries no `totals`, and the daemon stops reading once it holds the N lines.
- `server.awaitChange` (wire only; how a client follows status without polling): params `{after?, timeoutSeconds}`, result `{changed, token}`, append-only both ways. The token is opaque (daemon process plus change count). When `after`:
  - equals the current token: the daemon holds the request, answering `changed: true` with the new token at the next change, or `changed: false` with the same token once `timeoutSeconds` passes (clamped to at most 60)
  - is anything else (absent, stale, another daemon process's, malformed): answers at once with `changed: true` and the current token
- A client takes the token before reading status, so no change can fall between the read and the token covering it, and follows each `changed: true` with `server.status`. A change is a phase transition, an observed-port change, any event (readable through `events.query` by the time the wait answers), or a config write through the daemon (`project.writeConfig`, `initConfig`, `trust`, `forget`); health timestamps, port-conflict annotations, uptime, and devservers.json edits outside the daemon are not. `server.awaitChange` is refused `daemon-starting` during restore. An older daemon refuses it with the unknown-method `usage` error; the client then polls `server.status` until a request fails (a daemon gains the method only by restarting).
- `directa monitor <name> [--lines-per-minute N] [--lines-per-arm N] [--errors-per-minute N] [--errors-per-arm N] [--tick S] [--json]`: streams a server's output for an agent's streaming tool (Claude Code's Monitor tool, Grok Build's monitor tool). Flags are validated before connecting (exit 2, the envelope under `--json`, naming the flag and range):
  - `--tick`: default 2, range 0.5-60 seconds
  - `--lines-per-minute`: default 120, range 1-1200
  - `--lines-per-arm`: default 600, range 1-20000; the run's permanent total (re-arm by running the command again)
  - `--errors-per-minute`: default 30, range 1-600
  - `--errors-per-arm`: default 300, range 1-5000; independent of stdout's, so stderr keeps flowing after stdout is spent
- `monitor` attaches with a `tail: 0` query (the end cursor, no history) gated on its `cursor` like `logs --head`/`--follow` (`version-mismatch`, exit 3), then prints a start marker (checkout path, phase, pid, last exit, effective budget, `directa logs <name> --tail 200` for earlier output). The first tick gates on `totals` the same way, ending the run with the message and exit 3.
- Each `monitor` tick polls `logs.query` past the cursor for at most 300 lines each of out and err and 50 each of sys and mark, applying repeat suppression and the per-stream budgets; `server.status` every 10s prints a health line only on change.
  - Lines past a tick cap get a `suppressed` line (count, stream, cap, `directa logs <name> --since <cursor time> --stream <stream> --head 200`), unless trimmed while that stream is over its per-minute budget: those count toward its resume line.
  - A read-what-was-skipped hint starts at the oldest suppressed repeat (repeat summaries) or at the cursor the query read past (daemon-trimmed lines).
  - A reprinted multi-line block (a stack trace) collapses only lines already seen; the first new line ends it and shows. Every child line shown, a `(repeated xN)` collapse included, spends its stream's budget.
- When `monitor` meets an error:
  - `not-found` before attaching: exit 4 before any output
  - `not-found` after attaching: ends gracefully, `ended (server unregistered)`, never a nonzero exit
  - `daemon-unreachable`, `daemon-starting`, `config-invalid`, or an undecodable answer: waited out with backoff up to 10s, one line reported when each begins; unreachable and undecodable answers share one 60s clock, after which the run exits 3 (unreachable) or 1 (undecodable) before attaching, or ends gracefully after
  - any other: exits through the failure envelope before attaching, or after attaching ends `ended (<message>; <hint>)` with that code's exit status
- `monitor` never starts the daemon (a daemon may be stopped on purpose, and an agent re-arms its monitor in a loop).
- At 29 minutes (under Claude Code's 30-minute Monitor-tool kill), `monitor` reads past its cursor once more, prints what arrived, and ends naming the command to rerun and `directa logs <name> --since <final cursor time> --head 200`.
- Every `directa logs <name> ...` hint names the server bare only when it is shell-inert (ASCII letters, digits, `-`, `_`, `.`, at most 64 characters), else `<name>`.
- `monitor` human lines use two namespaces: `<label> out| ` / `<label> err| ` for child output and its `(repeated xN)`/`(again, Nth in <window>)` collapses; `directa <label>: ` for everything else (start marker, lifecycle, marks, health, budget, transient, suppressed-summary lines). `<label>` is `<name>`, or `<name>@<worktree label>` in a linked worktree.
- `monitor --json` emits one `MonitorEvent` per line: `{at, count?, kind, label, stream?, text}`; `kind` one of `attached|line|repeated|suppressed|lifecycle|health|budget|transient|ended` (append-only); `count` only on `repeated`/`budget`/`suppressed` (the repeat count, the crossed cap, the suppressed total); `stream` (`out|err|sys|mark`) on `line`/`repeated` (picking the namespace) and on any kind that names a stream.
- `directa mark <name> <text> [--label L] --json` (or `--all <text>`) → `{marks: [{at, id, server}]}`. The id feeds `--since-mark` on `logs` and `events` (no clock agreement needed). Marks share process output's append path, so ordering is exact.
- `directa events [--all] [--since …] [--since-mark <id>] [--tail N] --json` → `{events: [{at, detail?, kind, project, server}]}`, scoped to the current project unless `--all`.
  - `kind` is `started|stopped|crashed|failed|healthy|unhealthy|marked|registered|unregistered` and append-only: a client tolerates an unknown value rather than failing the response, and a relaying client passes it through unchanged.
  - An `unhealthy` event's `detail` is the failing check's reason in directa's own words (`connection refused`, `timed out after 2s`, `HTTP 503`), never server text.
  - A negative `--tail` (`events.query` `tail`) is refused `usage` with a hint.
- `directa why <name> --json` → `{findings: [{server, phase, summary, evidence[]}], rootCause?}`, over the merged project view (committed `devservers.json` plus ad-hoc registry, as `status` and `ensure`). It walks `dependsOn` to the deepest broken dependency; evidence prefers `recentLogTail` / `terminalEvidence`, else a structured-log window (out+err+sys). Exit 0 after a short life notes that controlled refusals are common. When a server is running, why reports:
  - latest check passed: `running and healthy`
  - healthcheck `none`: `running (no healthcheck)`
  - latest checks failing: running with the count of failed checks in a row and the latest detail, and a broken dependency in the root-cause walk
- `directa up [<name>] [--only a,b] [--port P] [--timeout 60] --json` → `{results: [{reason?, server}]}`, wave-parallel in dependency order (Kahn waves).
  - `<name>` is shorthand for `--only <name>` (both fail `usage`); either pulls in transitive dependencies.
  - `--port` applies to each started server, as on `ensure`.
  - A wave with a failure stops the rollout; any `reason` ⇒ exit 75 or 1 (Exit codes).
  - A server with `waitFor: "started"` launches without blocking on health; the default blocks until healthy.
- `directa down [<name>] --json` stops the project in reverse waves, exit 0 always. A named server stops alone, never its dependents, through `server.stop` (never `group.down`'s `only`, so every daemon version understands it); an unknown name exits 4 `not-found`.
- `directa trust --json` approves the project's committed config. An explicit `start`/`ensure`/`up`/`restart` on a file-sourced server, and `switch` (before its playbook), also record trust. The SessionStart hook advertises only trusted projects.
- `directa open <name> [head]` opens the server's URL, or a named head, in the default browser.
  - URLs derive as `http://<host>:<port>/` from the project `host` (default `<slug>.localhost`), overridable per server (`host` or `url`).
  - `heads` (display name → URL) models one server fronting several surfaces (a Host-routing dev proxy); heads appear in `ServerStatus.heads`, the agent context block, and the app's row and detail menus.
  - A head or `healthcheck.url` is an absolute URL or a root-relative path (`/admin`) resolved against the server's effective base, so it follows a rebind; anything else, or a root-relative value on a server with neither `port` nor `url`, is a `config check` error.
- `directa link <verb> <name> [head] [--json]` prints a `directa://` URL for the cwd project (`directa://ensure/<slug>/<name>`); verbs `open`, `ensure`, `stop`, `why`; `--json` → `{url}`. The menu bar app handles these URLs via Launch Services.
- `directa x-url <url> [--json]` (hidden): dispatches a `directa://` URL through the app's `DeepLinkRunner` (no Launch Services); the smoke and CI entry. Success → `DeepLinkRunResult` `{verb, projectPath, detail?}`; a bad URL or unknown slug → `usage`/`not-found`.
- `directa config check --json` → `{errors, host, servers, warnings}` from the daemon's own validator; errors ⇒ exit 1.
  - Errors: cycles, unknown dependencies, unresolvable `heads` / `healthcheck.url`.
  - Warnings: duplicate declared ports, unknown versions, an http healthcheck with no url, bare-loopback hosts and heads.
  - In a linked worktree: adds `worktree` (the display label) and reports `config ok`.
  - `serverHosts` lists servers whose effective host differs from the project's (only a `directa.local.json` overlay does this); top-level `effectiveHost`/`effectiveHostReason` come only from an older daemon.
- `directa restart <name> | --all [--port P] [--timeout 60] --json` → `{results: [{reason?, server}]}`.
  - Stop and re-ensure are one daemon-side transition: no other session's `ensure` lands between, and a refusal (a held resource, a paused server, an unparsable config) arrives before anything stops.
  - The stop is non-retiring, so resume-on-boot survives it.
  - Neither a name nor `--all` is a usage error. Any `reason` ⇒ exit 75 or 1 (Exit codes); human mode prints each shortfall server with its reason (the line `up` and `switch` print).
  - The CLI reads `server.status`, then sends `server.restart` once, never repeating it blindly.
- When the connection drops before `server.restart` answers (a crash, a system kill, a restart), the CLI says so on stderr, waits for a daemon to answer (the `--timeout`, at least 30 seconds, waiting out `daemon-starting`, each status read bounded by what is left of the wait), then reads status again and, per server, compared with the pid it read first:
  - the same process running (the restart never reached it): restarts it again
  - no process, with none before or phase `stopped`: finishes with `server.ensure` (the same `--port`)
  - anything else (a new process, or a new run that crashed): `server.wait --healthy`, whose result stands in for the restart's
  - another drop: repeats the decision, a bounded number of times, keeping the `{results}` shape
  - unless no daemon answers again: `daemon-unreachable` (exit 3), hint `run: directa status`, the message saying the restart may already have happened
- `watch` (per server) lists project-relative files the server reads at boot and does not reload (`"watch": ["vite.config.ts"]`); a change to one restarts the server.
  - Paths are literal and may not exist yet (appearing is a change); a glob, an absolute path, a path outside the project, or a directory is a `config check` warning and ignored.
  - The baseline is taken after a settle window of uptime (a config the server writes while booting does not bounce it); a change must hold still for a quiet window (one save touching several files is one restart).
  - While a declared resource is held, the restart waits and fires on release.
  - Repeated restarts inside a short window suspend the watch with a `sys` line naming the paths (directa cannot tell a server rewriting its own file from a person saving); `directa restart` re-arms it.
  - `DIRECTA_NO_WATCH=1` disables the sweep for the whole daemon.
- `directa config init [--dry-run] [--force] [--host H] [--name N (-- <command...> | --cmd word …) [--port P]] --json` → `{check: CheckResult, content, notRecovered?, path, written}`: writes devservers.json from the servers the daemon knows (recovery from a lost gitignored file).
  - `--cmd` and `-- <command...>` are mutually exclusive.
  - An existing file fails `already-exists` unless `--force`; `--dry-run` returns the content and writes nothing.
  - Only what the file declares is written: effective or rebound ports, materialized urls, absolute icon paths, the injected port and host env keys, and a worktree label host from an older build's state are dropped, so the file stays portable.
  - `lifecycle` cannot be recovered and is named in `notRecovered`.
  - The file is indented, unlike every wire frame.
- `project.writeConfig` (wire only; the app's config editor; optimistic concurrency: docs/design.md) params `{baselineHash, content, project}` → `{host, servers, warnings}`. It writes only for a project the daemon tracks or whose devservers.json already exists; any other path fails `not-found`, hint `run: directa config init --project '<path>'`, so a wire client cannot create a devservers.json anywhere on disk.
- `directa doctor [--fix] --json` → `{findings: [{detail, kind, severity}]}`. Without `--fix`, every finding is report-only and names the exact command to run; `--fix` changes only directa's own state, never a file the user owns, and each attempt reports its own `fixed` or `error` finding. Findings:
  - daemon and launchd state, captured-PATH staleness, the host:port signature table with conflicts, and unmanaged listeners on managed ports
  - `port-collision`: two unrelated projects declaring one port (different hostnames, one bind); sibling worktrees are excluded, since they rebind
  - a registry entry whose project path is gone. The daemon prunes these itself at boot, on machine-wide status, and on a timer sweep, once a path stays missing a full sweep interval (a network blip or slow unmount costs nothing; a discarded checkout's servers stop within about a minute). `--fix` calls `project.forget` (params `{project}`) on one not yet pruned: it stops its supervisors, drops its registry row, trust, locks, and state, and removes its log directory, failing `project-still-exists` if the checkout has reappeared
  - `harness-hook`: a detected harness with no directa hook, or a hook pointing at a missing path
  - `install-shadow`: a second copy shadows the Homebrew install (a `make install` CLI in `~/.local/bin` ahead of brew's bin on PATH, or a foreign `/Applications/directa.app` Homebrew could not overwrite), which keeps an old version running after an upgrade
  - `orphan-log-dir`: below
  - `update`: a newer release, read from the shared update-check cache (refreshed only when stale)
  - `jetsam-coalition`: a live server still shares the daemon's jetsam coalition, so memory pressure can kill the daemon instead of that server
  - `jetsam`: the agent last exited `OS_REASON_JETSAM` (macOS killed ddirecta as the largest compressed process)
  - `leftover-job`: one-shot `dev.quantizor.directa.job.*` labels registered with no live server
- `doctor` reads and writes daemon-owned files (the update-check cache, `agent.path`, the logs tree) in the answering daemon's `dataDir` and `logsDir` from `daemon.info`, and in the local layout (Environment) only when no daemon answers. When that daemon is not the LaunchAgent (a `--foreground` daemon), launchd state, `jetsam`, and `leftover-job` are skipped.
- `orphan-log-dir` reports a directory under the daemon's logs dir (`daemon.info` `logsDir`) named like a project log directory (`<slug>-<8 lowercase hex>`) that matches no project the daemon claims (`daemon.info` `claimedProjects`: every registry project plus every project with a resident supervisor, so a trusted project mid-edit on an invalid config keeps its directory), naming its apparent size and `directa doctor --fix`. Unregistering a project's last server, or forgetting a missing project, already removes its directory; only `directa uninstall --purge` removes the whole logs tree. A symbolic link, or a folder without that name shape (a shared logs dir holds other apps' folders), is never reported.
  - `--fix` lists unclaimed directories without sizing them and asks the daemon to remove each by name through `logs.removeOrphan` (params `{directory}`, one name inside the logs dir, never a path; result `{outcome, path, reason?, remedy?}`, `outcome` one of `removed|refused|failed`). The CLI never deletes a log directory itself.
  - The daemon checks each name against the projects it claims at that moment, with no other request in between (a project started while doctor ran keeps its directory), and removes only a real directory (never a symbolic link) directly inside the logs dir (compared with links resolved, so `/var` and `/private/var` agree), in the name shape, claimed by no project. A refusal names a next step where one exists, never a deletion command.
  - Against a daemon without `logs.removeOrphan`, `--fix` removes nothing, reports as it would without `--fix`, and adds one `error` finding naming `directa daemon restart`.
  - Against a daemon whose `daemon.info` predates `claimedProjects`, the finding, `--fix` included, is skipped (never guessed from server status).
  - A second daemon on another socket sharing the logs dir is outside the check; `--fix` refuses orphan removal when `daemon.info` shows the default logs dir with a non-default data dir or socket.
- `directa switch <branch> [--no-fetch] [--timeout 120]` runs, in order:
  1. a clean-tree guard (refuses a dirty tree; never stashes)
  2. fetch, then group down
  3. `git switch` (remote-tracking fallback)
  4. validation of the branch's devservers.json: a config `config check` would reject (an empty lifecycle command included) fails `config-invalid` before any argv reaches the shell
  5. trust recorded for the project (a failure warns on stderr and switch continues; recording it first keeps state coherent if the playbook dies midway)
  6. the project's `lifecycle.switch` playbook: argv arrays run in sequence from the project root; a failure stops with `directa up` as the resume hint
  7. group up; a shortfall exits 75 or 1 (Exit codes)
- Project-level `icon` (project-relative, per-server override) resolves to an absolute path at config validation; `heads` and pins surface in the menu bar app.
- `directa lock <resource> [--acquire-timeout 300] [--pause] [--timeout 120] -- <command…>` runs the command holding a project resource exclusively and exits with the command's status. All of lock's own output is stderr; stdout belongs to the command.
  - `--` is required and directa's options precede it; everything after it reaches the command verbatim (a nested `--`, a dash option, an empty string). A missing `--` or an unknown option exits 64.
  - The command runs in the caller's current directory, never the resolved project root (a monorepo subpackage, or `--project` pointing elsewhere), so relative paths and cwd-walking tools see what they would unwrapped.
  - Locks are path-scoped (`canonicalPath::resource`) and never pause other checkouts. A resource name containing `,` or `::` fails `usage`.
  - The command's environment adds `DIRECTA_LOCKS`: the comma-joined keys held, appended to any inherited value. A `directa lock` whose inherited `DIRECTA_LOCKS` already lists its key runs the command at once without acquiring (re-entrant; a guarded script never waits on its own parent).
  - A contended acquire prints the holder's pid, its running time, and what it paused or left running, then a still-waiting line every 15s; `--acquire-timeout 0` tries once and fails `resource-locked`.
  - A `resource-locked` refusal naming no holder: when `lock.status` shows none, the CLI retries once at once and fails if that retry is refused with no holder again (never waiting out `--acquire-timeout`).
  - While a live holder owns the key, `ensure`/`start` of a declaring server fails `resource-locked` naming the holder pid, with or without `--pause`.
- When `lock` holds a resource, its declarers (servers listing it in `locks` in devservers.json):
  - by default: keep running; the lock serializes holders, and the fingerprint guard flags a live server changing the state
  - with `--pause`: stop for the command and are re-ensured on release, even on command failure (for state a running server holds open, such as a local database). The command starts only after every paused declarer's whole tree (descendants included) has exited, a stop already in flight counting once its tree has exited. The key is reserved once pausing begins, so a `start`, `ensure`, or second acquire during the pause is refused as contended
  - with `--pause`, unless a declarer's stop gives up with processes still running: the lock fails `resource-locked` naming that server, hint `run: directa why <name>`; declarers already paused resume, that one does not (its processes may still hold the port), and the command never runs
- Locks persist across a daemon crash: a dead holder auto-releases and resumes its paused set; a live holder keeps it paused. A server the daemon would bring back at boot (or resume on another lock's release) that declares a resource a live holder owns joins that holder's paused set: it reads `stopped` until the release, then starts like a resumed declarer, and several held resources are awaited in turn.
- Boot restore marks a server `crashed` only when its process died with the daemon; a server the daemon stopped on its way down reads `stopped` when its restore is refused for another reason (trust, config).
- A `locks` entry is a bare name (`"d1"`) or an object naming where the state lives (`{"name": "d1", "path": ".wrangler/state/v3/d1"}`); both parse, and a bare one re-encodes bare. Two servers giving one resource different paths is a config error.
- With a path declared, `lock` fingerprints the state before and after the command (device and inode, size, and a SHA-256 over a bounded manifest; directory walks skip SQLite `-shm` sidecars, keep `-wal` hashed, and ignore file mtime). When the state changed:
  - a declarer still running (the default): a stderr warning naming the resource, path, live declarers, and the `--pause` rerun command, leaving the exit code alone (a live server can write cached pages back over the change)
  - under `--pause`: a plain stderr note
- The fingerprint flags the risk window, not the damage (the corrupting flush can land after the command exits). It misses state outside the path (a sibling `-wal` when `path` names only the `.sqlite`), divergence that never reaches disk, a change reverted to identical bytes inside the window, and a change confined to a directory file past the hashing byte budget (the result reports `exact: false`); it never names the writer. A single-file resource is hashed whole at any size, so a size- and mtime-preserving middle rewrite is caught.
- A bare-named lock has no state to fingerprint. When its hold leaves a declarer running, `lock` warns on stderr that the guard is off, naming the declarer to edit and the object form to give it (`{"name": "d1", "path": "<path to d1's state>"}`), or `--pause`.
- `directa context`: the harness-agnostic session context, a fenced `<directa-servers>` plain-text block that never contains raw log lines or command strings. When the daemon:
  - is down: silent, exit 0, never bootstraps
  - answers, for an unregistered or untrusted project: only the one-line machine budget directive, never untrusted servers
  - answers, for a trusted project with servers: the budget directive (which runs belong in the `--fast` and `--idle` lanes, no size asked, and a waiting run is queued and must not be killed or rerun unwrapped), server phases, effective URLs, log paths, latent and rebound port-conflict warnings, and the ensure/wait/why/logs/lock cheat-sheet; a linked worktree adds a banner naming its display label
- `directa daemon status --json` → `{daemon?, launchd, reachable}`, exit 0 either way.
  - Branch on `reachable` (the daemon answered over the socket); `launchd` reporting `running` only means a job is loaded.
  - `daemon` appears only when reachable. `daemon.restoring` is true only during boot restore, else absent; a usable daemon is `reachable` without `restoring`.
- Boot restore: from the moment the socket accepts, `daemon.info` and `daemon.shutdown` answer and every other method fails `daemon-starting`, hint `run: directa daemon status`. `daemon-unreachable` means nothing answered (starting a daemon is the fix); `daemon-starting` means one is coming up (starting another is wrong).
  - The CLI waits out `daemon-starting` up to 30 seconds, saying on stderr what it waits for, then exits 3.
  - The session-start hook never waits; it stays silent.
- A deferred survivor is a surviving process restore could not yet adopt because launchd's job list did not answer. Until the daemon reads the job list again, start-shaped and stop-shaped requests naming it (`stop`, `down`, `unregister`, a pausing lock) and `wait` fail `daemon-starting` naming the server and pid, and the CLI fails at once on that refusal rather than waiting; status shows the recorded phase and pid. A deferred survivor:
  - declaring a non-pausing lock's resource: is listed live by that lock
  - whose process has exited: is settled at once
  - after the retry window passes with the job list silent: has the refusal name `run: directa daemon restart`
  - during a drain: is stopped too
- `directa uninstall [--agent-only [--upgrade]] [--purge] --json` → `{actions: [string], agentOnly, purged}`.
  - Without `--upgrade`, the daemon drains (stops every running server) on its way down. `--upgrade` (valid only with `--agent-only`, else `usage` exit 2) hands running servers off so the replacement daemon adopts them.
  - Removes, in order: the background agent (and any legacy home LaunchAgent) and Start at Login; agent hooks from every harness; the CLI and daemon binaries directa installed at `~/.local/bin` (a no-op for a Homebrew install, whose cask removes brew's symlink). A non-Homebrew `/Applications/directa.app` goes to the Trash; a cask's bundle is left for brew.
  - Data, logs, preferences, and caches stay unless `--purge`; `purged` is true only when data was removed (never under `--agent-only`).
  - `--agent-only` stops after the agent and never touches Start at Login, hooks, binaries, or data. The Homebrew cask runs `uninstall --agent-only --upgrade`, so upgrades hand off running servers and leave user state alone.
- `directa daemon uninstall [--purge] --json`: a deprecated alias for `directa uninstall --agent-only` (`--purge` mapping to data removal), its notice on stderr. Removal is a future major.
- `directa daemon install|start|stop|restart|status`: launchd lifecycle.
  - `stop` drains and writes a deliberate-stop marker that auto-bootstrap honors.
  - `restart` and `install` (upgrade) record running servers, bounce the daemon, and re-ensure them by name. `install` also stages-and-renames the daemon binary and captures the login-shell PATH into the agent plist.
  - Handoff is `daemon.shutdown` with params `{"handoff": true}` (optional; absent, false, or params that do not decode drain, since shutdown is the way out of a wedged restore). A handed-off daemon exits on the SIGTERM that follows without draining. The menu bar app hands off the same way before it re-registers the agent (a daemon older than the app, or one it could not reach).
- When `daemon restart`, `daemon install`, `uninstall --agent-only --upgrade`, or the menu bar app's re-register bounces a daemon that is:
  - the background agent at 3.1.0 or later: it is handed off; its servers keep running, the new daemon adopts them (a `restart` or `install` re-ensure is a no-op for each), and an adopted server's log resumes from the byte the old daemon last read
  - run with `--foreground`: it drains, and its servers stop and come back
  - the agent below 3.1.0 (`daemon.info` version): it is never sent `handoff` (it would drain); the CLI and app SIGKILL it, its servers keep running as launchd child jobs, and the relaunched daemon adopts them (from 3.0.x; an older daemon's servers restart). That successor is handed off in turn once its restore finishes (or when the wait runs out); a relaunch of the same pre-handoff binary was itself the restart, so `daemon restart` skips its bounce. Output between the kill and the adoption is lost.
  - below 3.1.0 and not the agent: it drains
- Reboot recovery: the LaunchAgent runs at load. Starting a server records resume-on-boot; a machine shutdown drains without clearing it; a deliberate `directa stop`/`down` clears it. A server with resume-on-boot, or with a recorded phase still running or starting, comes back. `recoverAtStartup` resolves specs through the merged config+registry view (committed `devservers.json` servers return, not only `register` entries), restores servers one at a time so sibling port claims see each other, and drops orphan state rows of renamed or deleted servers. Restore honors the trust gate: a committed server whose project no explicit `start`/`ensure`/`up` approved is not spawned.
- `directa hook install [--harness antigravity|claude|cursor|grok|opencode] [--cli-path PATH] [--statusline]` idempotently wires a session hook into a harness's settings (`--statusline` also prints how to pipe a statusline script through `directa statusline`, editing nothing), per harness:
  - antigravity: PreInvocation in ~/.gemini/config/hooks.json (no session-start event exists; PreInvocation fires before every model call, `invocationNum` restarting at 0 on each message). It emits `injectSteps` with `ephemeralMessage` once per conversation and again when `initialNumSteps` drops (the harness shortened the conversation); a missing step count counts as one past the recorded one. Later calls, and PostInvocation after tools, follow the tool-change rule; when that rule quotes err lines, PostInvocation sets `terminationBehavior` to `force_continue`, at most three times per conversation. An empty project still records the conversation, so later messages skip the daemon.
  - claude: SessionStart, matcher `startup|resume|clear|compact`, in ~/.claude/settings.json, emitting `hookSpecificOutput.additionalContext`; silent when the payload carries `cursor_version` while directa's Cursor hook is installed (Cursor also runs `~/.claude/settings.json` hooks). Plus PostToolUse, matcher `*`, under the tool-change rule.
  - cursor: sessionStart in ~/.cursor/hooks.json emitting `{additional_context}`, plus postToolUse under the tool-change rule.
  - grok: PostToolUse with no matcher in ~/.grok/hooks/directa.json (Grok delivers its additionalContext after the tool result), under the tool-change rule. Install removes this command from every other event (a leftover SessionStart, PreToolUse, UserPromptSubmit, or Stop) and writes a managed ~/.grok/rules/directa.md telling the agent to run `directa context` (home rules apply to every project and cannot hold a live snapshot).
  - opencode: a managed ~/.config/opencode/directa.md with the same instruction, wired through the `instructions` array of the winning global config (opencode.jsonc over opencode.json), carrying in entries effective from the losing file (OpenCode has no session-start injection point).
- Hook conversation records (Antigravity's step count included) are one file per agent under `$TMPDIR/directa-hook-snapshot` (`DIRECTA_HOOK_SNAPSHOT_DIR` relocates it); invocations on one record take turns under a file lock, and one that cannot get it within a few seconds proceeds without it.
- `hook install` without `--harness` installs every harness detected on this machine (present, hooked or not), printing a line per harness installed and per harness skipped as not detected; `--harness X` installs exactly `X`, detected or not. `--cli-path` (absolute) overrides the CLI path recorded in the hook; the menu bar app passes the CLI owner's path, so a Homebrew install records brew's stable shim rather than the bundle path. After success it prints a one-bullet discovery tip for the project's CLAUDE.md/AGENTS.md (wired to the nearest devservers.json's first server when one exists), for a human to paste, never auto-appended. Adding a harness: CONTRIBUTING.md.
- Tool-change rule (every after-tool hook, and every Antigravity call past a boundary). A conversation is one agent: a Claude Code subagent (its payload carries `agent_id` beside its parent's `session_id`) keeps its own record. A record keeps one picture per project, so an agent moving between checkouts compares each with that checkout's own last picture. An untrusted project counts as having no servers, so its servers read as new once trusted. When a call:
  - is at a boundary (Claude Code and Cursor session start, compaction included; Antigravity's first call and a dropped `initialNumSteps`): pastes the full summary and drops the agent's pictures of every other project
  - finds no record for the resolved project (hooks installed mid-session, Grok's first call, the first call from another checkout): pastes the full summary
  - finds a server changed in phase, displayed port, url, port-conflict state, `specStale`, last exit code or signal, spawn errno, worktree label, or presence: writes one line per changed server and nothing about the rest
  - finds anything else: writes nothing (stderr growth and new err tails never speak; `directa monitor` streams those)
- A tool-change line sits in the `<directa-servers>` fence, every value sanitized like an err line: `<name>: <phase> (was <old phase>)` when the phase moved, else `<name>:`, then `; `-joined clauses per other changed field (`port <n>` or `port cleared`, `url <url>` or `url cleared`, `port conflict <state>` or `port conflict cleared`, `config changed, restart to apply` or `config applied`, `exit <code>` or `signal <n>`, `spawn errno <n>`, `worktree <label>` or `worktree cleared`). A cleared exit or spawn errno updates the record silently; a line with no clause is never written. A new server reads `<name>: new, <phase>; url <url>`, a gone one `<name>: removed`.
  - A server now crashed, failed, or unhealthy ends its line with `; run: directa why <name>` (the name bare only when shell-inert, else `<name>`).
  - A server that entered crashed, failed, or unhealthy in this delta is followed by `  err: <line>` for each of its last 5 err lines not yet shown to this conversation, sanitized (a shown line is never requoted, even after a restart; a failed log read still writes the line, with no quotes). No other call reads the log. Only these quotes count as new err lines for Antigravity's pull-back.
- `directa hook uninstall [--harness antigravity|claude|cursor|grok|opencode] --json` → `{}` (as `hook install`): idempotently removes directa's session hook, leaving the rest of the file (an entry holding only directa's hook is dropped whole; a foreign hook beside it stays). Without `--harness`: every detected harness.
- `directa statusline`: reads harness statusline stdin JSON (workspace.current_dir or cwd), prints `myproj:3000 ok · api crashed` for the project, empty otherwise.
- `directa run [--fast | --idle] [--kind <kind>] [--label <label>] [--checkout <dir>] [--no-bootstrap] [--json] -- <command…>` runs the command (verbatim after `--`, in the caller's cwd) under a machine-wide budget lease owned by `ddirecta`, which holds a new start until the budget admits it (admission, lanes, roots, warm-up, charging, and what the budget never does to a started command: docs/architecture.md). The lease is charged for this process and its descendants. It exports `DIRECTA_BUDGET_LEASE=<id>` to the child, sends its own pid as `holderPid`, and exits with the child's status (`128 + signal` on an uncaught signal).
  - `directa budget run` (hidden, absent from `directa budget --help`) takes the same flags and behaves identically: its usage refusals (exit 2) and their hints name `directa run`, while argument-parser rejections (exit 64) and `--help` name `directa budget run`.
  - The caller picks a lane, never a size: `--fast` for a short run expected to saturate and finish quickly (lint, one test file, a typecheck), no flag for the default lane (a full suite, a build), `--idle` for background work that can wait for spare CPU. `--fast` with `--idle` fails `usage` (exit 2).
  - Hidden legacy flags parse: `--priority fast` acts as `--fast` (so with `--idle` it fails `usage`); `--mb`, `--priority auto|normal`, `--workers-min`, `--workers-max`, and `--extra-mb` are ignored.
  - With `DIRECTA_BUDGET_LEASE` or `CI` already non-empty, the command runs directly, bypassing the daemon. With the daemon unreachable, predating `budget.acquire`, or refusing the acquire (a pre-lanes daemon cannot decode it), a stderr warning names the cause and the command runs directly.
  - While waiting, a `directa budget: waiting to run …` stderr line prints at once and each minute, naming the gate holding the run, the live leases, the waiter first in line (the next the scheduler admits; omitted when it is this run), and stopped-process (`T`) advice when that waiter is stopped.
  - While the daemon stays up, leases and queued waiters are bound to the client's open socket: client exit, crash, or `SIGKILL` reclaims them at once (a lease that joined clients share ends when its last bound client goes). Across a daemon restart, reinstall, or handoff, admitted leases survive while any of their holders (the owner and each client that joined) lives and reclaim when the last one exits; queued waiters are not persisted but reconnect and requeue. The client's retry budgets cover one daemon outage (10 seconds of reconnecting to an unreachable daemon, 15 seconds of waiting while it restores, then a warning and a direct run); a `budget.waiting` event on the new connection resets both, so each later restart gets its own budgets and repeated restarts stay governed.
- `directa budget hold [--fast | --idle] [--kind <kind>] [--label <label>] [--checkout <dir>] [--pid <pid>] [--no-bootstrap] [--json]`: acquire-and-hold for multi-command shell scripts and programmatic runners (Node, Python, Vitest).
  - Waits for a lease, prints the grant to stdout (`BudgetAcquireResult` with `--json`, else a `DIRECTA_BUDGET_LEASE=<id>` line) and flushes at once, then holds the socket open until stdin reaches EOF or `SIGINT`/`SIGTERM` arrives. EOF while still queued abandons the acquire and exits 0 with no lease printed; the closed connection drops the waiter. A named pipe's close counts as EOF (how the input is read: docs/architecture.md).
  - Sends its own pid as `holderPid` and the root as `pid`: `--pid`, else the hold's parent (the shell or runner that started it). The lease is charged for the root's tree; the root is the pid `budget status` shows and the process checked for a stop (which roots the daemon replaces with the hold process, two holds sharing a lease, and the charge after the root exits: docs/architecture.md).
  - Otherwise as `directa run`: lane and hidden legacy flags, the `DIRECTA_BUDGET_LEASE`/`CI` bypass, the daemon fallback (granting lease id `fallback`), lease survival, and waiter requeue.
- `directa budget status [--json]` → `BudgetStatusResult` `{cpuIdlePercent?, cpuSpare, critical, devServerMb, freeDiskMb?, governedMb, headroomMb?, leases: [{chargeMb, checkout, kind, label, lane, leaseId, peakMb?, pid, startedAt, warming}], occupiedMb?, pendingMb, physicalMb, pressureLevel?, queue: [{checkout, kind, label, lane, pid, queuedAt, stopped?, waiterId}], roomMb, sampledAt, sharePercent, swapMbPerSecond?, swapping, thresholdMb}`, every figure from the daemon's latest machine sample, taken at `sampledAt` (what each figure and latch means, and when one is absent: docs/architecture.md). Queue entries are in arrival order; `stopped` appears only on the waiter the scheduler admits next. An older daemon's unknown-method refusal becomes `version-mismatch` (exit 3, hint `run: directa daemon restart`).
- `directa budget set (--percent <10-95> | --reset) [--json]` → the updated `BudgetStatusResult`. Sets `sharePercent` (default 75, range 10-95; the menu bar Settings slider also sets it), the share of physical RAM governed work may use and so the limit on admitting a new lease (`roomMb`: docs/architecture.md), in `<dataDir>/budget.json` (the same two keys as the `budget.configure` params) through `budget.configure`, and re-evaluates queued waiters at once.
- Budget wait reasons (`why.reason` on `budget.waiting`, and the cause each stderr wait line names): `critical`, `disk-low`, `room`, `swapping`, and `cpu-busy`, each naming the gate holding the waiter, and `turn`, meaning every gate is open but another run goes first or the daemon has no swap and CPU rates yet (gates, their lanes, and their order: docs/architecture.md). No reason carries a maximum wait.
- Budget wire methods (no `proto` bump):
  - `budget.acquire`: params `{checkout, holderPid?, kind, label, lane?, pid}`, result `{joinedAncestorPid?, lane, leaseId}`.
    - `holderPid` in `2..Int32.max` (pid 1 refused; an older client's omission falls back to `pid`); `pid`, the lease's root, in `1..Int32.max`; `lane` one of `"fast"|"default"|"idle"` (missing decodes as `"default"`); `kind` and `label` non-blank and at most 256 bytes in UTF-8; `checkout` at most 1024 bytes in UTF-8. A param out of range is refused `usage` with a message naming the field and its limit (`<field> must be at most 256 bytes, got N`; `checkout`: 1024).
    - An older client's `memoryMb`, `priority`, and `scale` keys are ignored, so its acquire runs in the default lane. An older CLI cannot decode the result and runs its command directly, its closed connection reclaiming the lease.
    - A retried acquire from any recorded holder of a restored lease (its owner or a client that joined it) takes that lease over (docs/architecture.md).
    - Interleaved push event `budget.waiting` `{head?, lane, leases, now, registeredCheckout?, why}`, `why` `{cpuIdlePercent?, freeDiskMb?, pressureLevel?, reason, roomMb?, swapMbPerSecond?}` carrying the readings behind `reason`. On `disk-low` with `registeredCheckout` true, the stderr wait line adds a project-scoped cleanup hint (prune finished worktrees or rebuildable build/test caches in that project, or run `directa doctor --fix`).
  - `budget.release`: params `{leaseId}`, result `{}`; checked by connection: a connection bound to the lease (its owner, or an acquire that joined it) unbinds only itself, and the lease ends once no bound connection remains (docs/architecture.md); any other connection is refused `usage`, unless the lease has no bound connection at all (a restored lease no acquire has adopted or joined), where the release succeeds as a no-op and the last recorded holder's exit reclaims it.
  - `budget.status`: params `{}`, result `BudgetStatusResult`.
  - `budget.configure`: params `{sharePercent?, usablePercent?}`, result `BudgetStatusResult`. The params and `budget.json` share one shape.
    - A writer (the client sending the params, the daemon saving `budget.json`) puts the share under both keys with the same value, so a downgraded or older daemon that reads only `usablePercent` still gets it.
    - A reader takes `sharePercent`, else `usablePercent`. With both keys absent, the params reset the share to the default and the file loads as the default.
