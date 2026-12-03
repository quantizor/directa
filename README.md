<div align="center">
  <br>
  <img src="logo.svg" width="96" height="96" alt="directa">
  <h1>directa</h1>
  <p>An agent-friendly coordinator for many devservers and their unique configurations.</p>
</div>

A macOS menu bar app and a CLI, built so coding agents never lose track of the servers they started.

![directa menu bar popover showing per-project servers, status dots, and pinned heads](./docs/images/menu-bar.png)

A launchd-supervised daemon owns every server process. Sessions come and go, contexts compact, terminals close: the servers, their logs, and their crash forensics stay. A CLI designed for agents (stable `--json` everywhere) and a quiet menu bar app for you sit on top of the same unix socket.

## Why

Agents forget their dev servers. After a context compaction they spawn duplicates, tail dead logs, and fight over ports. directa gives them one idempotent verb (`directa ensure myproj`) that always lands in the same place, a session hook that re-teaches every new or compacted session what is running, and a `why` command that turns a broken server into a root-cause diagnosis.

## Quick start

directa runs on Apple silicon Macs with macOS 26 or later.

Install with Homebrew:

```sh
brew install --cask quantizor/tap/directa
```

The fully qualified `quantizor/tap/directa` trusts only this cask. `brew upgrade` keeps it current, and the in-app footer offers a one-click upgrade when a new version ships. To remove it later: `directa uninstall`, then `brew uninstall --cask --zap quantizor/tap/directa` if Homebrew installed the app.

### Coming from devctl?

directa is devctl's new name, and `brew upgrade` moves a devctl install over once you trust the renamed cask:

```sh
brew trust --cask quantizor/tap/directa
brew upgrade
```

Your `devservers.json` files work unchanged. directa starts with an empty server list and picks up each project the first time you run a `directa` command in it. Run `directa hook install` to replace devctl's agent hooks.

Prefer a direct download? Grab the latest DMG from [GitHub Releases](https://github.com/quantizor/directa/releases) and double-click `directa` inside it. Either way nothing changes until you confirm: the setup panel lists what it will do, then moves the app to Applications, installs the CLI and daemon (migrating any older `make install` copy), and offers agent hooks for Antigravity, Claude Code, Cursor, Grok Build, and OpenCode (checked by default when needed).

Or build from source (your agent can do this for you):

```sh
make install          # CLI + daemon to ~/.local/bin, app to /Applications, daemon installed
cd your-project
directa register --name myproj --cmd bun --cmd run --cmd dev --port 3000
directa ensure myproj  # idempotent: healthy is a no-op
directa why myproj     # root cause when something breaks
directa hook install   # wires every agent harness this machine has (Antigravity, Claude Code, Cursor, Grok Build, OpenCode) to rediscover servers automatically; pass --harness to install just one
```

Name each server after the project (`myproj`, not a generic `web`) so it is easy to spot in the menu bar and search, and give it a `<project>.localhost` host rather than bare `localhost`: the per-project subdomain keeps browser cookies, storage, and service workers isolated between projects.

Or write a `devservers.json` at the project root (multiple servers, dependencies, healthchecks, `*.localhost` host signatures, multi-headed proxies, lifecycle playbooks); `directa up` brings the whole project up in dependency order. `directa config check` validates the file against the daemon's own validator, the schema is in [docs/design.md](./docs/design.md), and the full CLI contract lives in [docs/cli-contract.md](./docs/cli-contract.md).

Commit that file where the whole team runs the same servers. Keep it gitignored and per-machine where the repository would rather not carry it: a shared checkout, a repository whose own docs should name no personal tooling, or a project where each person's ports and heads differ. Runtime behavior is identical either way; the difference is whether a fresh clone arrives with one. `directa config init` writes the file back from what the daemon already knows, so a gitignored one that goes missing can be recovered.

## The parts

- `ddirecta`: the daemon. Spool-file output capture (children survive daemon restarts without SIGPIPE), process-group plus descendant-sweep teardown, health-gated phases, crash forensics, structured logs with correlation marks, a unified event feed.
- `directa`: the CLI. `ensure`, `wait`, `up`/`down`, `logs --since-mark`, `mark`, `events`, `restart`, `why`, `open`, `switch`, `monitor` (stream a server's output into an agent's own streaming tool, Claude Code's Monitor or Grok Build's monitor, with a budget so a flooding or looping server can't fill the agent's context), `lock` (take exclusive access to a resource a server holds while a harness runs, leaving the server up by default or stopping it with `--pause`, and report when a command changed that resource while a server still held it open), `config init`, `doctor`, and launchd management. A server can list the config files it reads at boot and directa restarts it when one changes. Agents are the first-class consumer.
- `directa.app`: the menu bar. Presence dots with counts, per-project rows with click-to-open heads (pinnable), crash notifications, a dashboard with live logs, an event timeline, and a validating config editor.

## Environment variables

None are needed for everyday use. They point the CLI at a daemon other than the background one, such as a throwaway daemon in a test script started with `ddirecta --foreground --socket … --data-dir … --logs-dir …`:

- `DIRECTA_SOCKET`: the daemon socket to talk to.
- `DIRECTA_DATA_DIR` and `DIRECTA_LOGS_DIR`: the CLI's own data and logs folders, matching the daemon's `--data-dir` and `--logs-dir`. Without `DIRECTA_SOCKET`, the socket is `daemon.sock` inside `DIRECTA_DATA_DIR`.

With any of them set, the CLI never installs or starts the background daemon on its own, and the commands that manage the background daemon (`directa daemon install`, `start`, `restart`, `uninstall`, and `directa uninstall`) refuse to run, so a test script can never remove or purge your real setup. `directa daemon stop` stops the daemon those variables point at. Details: [docs/cli-contract.md](./docs/cli-contract.md#environment).

Machine budget variables (these do not affect daemon layout or auto-bootstrap):

- `DIRECTA_BUDGET_LEASE` and `DIRECTA_BUDGET_WORKERS`: exported to child commands by `directa budget run` so nested commands bypass re-acquiring a lease and read their granted worker count.
- `DIRECTA_BUDGET_MB`: optional daemon override pinning the machine run budget to an exact MB value instead of a percentage of physical RAM minus dev-server memory.

## Building

`make build` and `make test`; `make app` / `make dmg` assemble the menu bar app (and a double-click-to-install disk image) without Xcode, and `make release-dmg` builds the signed, notarized release image maintainers ship. `scripts/smoke.sh` is the end-to-end gate. See `AGENTS.md` for the codebase map and `CONTRIBUTING.md` for adding an agent-harness adapter and for release DMG signing secrets.
