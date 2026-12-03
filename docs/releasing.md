# Releasing directa

How the app bundle, DMG, signing, notarization, the GitHub release workflow, and the Homebrew cask bump fit together. Version bumps and tagging live in CONTRIBUTING.md.

## make app

`make app` assembles the fat `directa.app` via `scripts/make-app-bundle.sh`:

- CLI in `Contents/Resources`.
- Signed `Helpers/ddirecta` plus two `Contents/Library/LaunchAgents` BundleProgram plists for SMAppService: the daemon's agent and the app's own (`dev.quantizor.directa.app`).
- `AppIcon.icns`, rendered from the root `logo.svg` via `make icon` (`scripts/make-app-icon.sh`). The icns is checked in so `make app` does not need librsvg; re-run `make icon` after changing the mark.
- Declares the `directa://` URL scheme.
- Writes both `CFBundleShortVersionString` and `CFBundleVersion`.

## Signing

Signing identity comes from `scripts/signing-identity.sh`:

- A Developer ID certificate when the keychain has one, else ad-hoc with a warning.
- `SIGN_IDENTITY=...` overrides, including `SIGN_IDENTITY=-` to force ad-hoc.
- `DIRECTA_REQUIRE_SIGNING=1` (set by the release build) fails rather than falling back to ad-hoc. This is enforced in `make-app-bundle.sh` because the Makefile's `$(shell ...)` swallows `signing-identity.sh`'s exit code.

Ad-hoc signing has consequences for launchd spawn under the BTM constraint; see docs/macos-lifecycle.md.

## make dmg

`make dmg` builds a UDZO image via `scripts/make-dmg.sh`:

- Holds the app alone (no `/Applications` symlink: the app installs itself after an in-app confirm).
- Background rendered by `scripts/make-dmg-background.swift` that says to double-click.
- Finder window layout needs a GUI session and a volume name that is not already mounted. On a headless runner that pass is skipped and the image still ships.

Two paths, two commands:

- `make dmg` is the contributor path: a TEST DMG, signed with whatever identity is present (ad-hoc when none), not notarized. Fast, no credentials needed.
- `make release-dmg` is the maintainer path: Developer ID signed, notarized, stapled, `com.apple.quarantine`-stamped. It sets `DIRECTA_REQUIRE_SIGNING=1` (fails the build rather than signing ad-hoc when no Developer ID cert is present) and `DIRECTA_NOTARIZE=1` (fails loudly if the notary credentials are unreachable). Use it for anything a user will install or launch. Credentials live where the release is built: the `devctl-notary` keychain profile locally, App Store Connect API key env in CI.

Why a dedicated target rather than trusting `make dmg` to auto-notarize: on macOS 26 a GUI app must be notarized to launch at all (Developer ID signing plus a cleared quarantine is not enough, and Gatekeeper blocks the app), so a TEST DMG's app is unlaunchable on a modern Mac.

## Notarization

- `make dmg` notarizes only when it detects reachable credentials, but that probe (`security find-generic-password`) cannot see a notary profile stored in the data-protection keychain, where recent `notarytool store-credentials` puts it. On such a machine `make dmg` ships a TEST image even though notarization would work, which is why the maintainer path forces it rather than relying on detection.
- `DIRECTA_NOTARIZE=1` (implied by `DIRECTA_REQUIRE_SIGNING=1`) demands the real path and fails if credentials are missing.
- `SKIP_NOTARIZE=1` forces the fast loop.
- `DIRECTA_DMG_QUARANTINE=0` drops the quarantine stamp.
- `scripts/notarize.sh` holds the notarytool + staple step and still runs standalone.

## Release DMG workflow (GitHub Actions)

`Release DMG` publishes only on a `release` event or a dispatch from `main` (the ref `Release` uses). Dispatched from any other branch it builds, signs, notarizes, and verifies, then returns the image as a run artifact instead of uploading, so the release path is testable without clobbering a published asset:

```sh
gh workflow run "Release DMG" --ref <branch> [-f tag=vX.Y.Z]
```

After uploading, it dispatches `Bump Homebrew cask`, which injects the release's version + sha256 into `packaging/homebrew/directa.rb` (the one home for the cask's structure) and pushes to the `quantizor/homebrew-tap` repo.

## Homebrew cask gate (scripts/smoke-cask.sh)

- Default tier is non-destructive: a throwaway local tap via `brew tap-new --no-git`, the cask rewritten to a local `file://` DMG with its real checksum, then style/audit/info/dry-run/fetch, then untap.
- `DIRECTA_CASK_DESTRUCTIVE=1 scripts/smoke-cask.sh --install` runs a real `brew install --cask` into a temp `--appdir` and asserts the Caskroom backlink resolves to the app and the CLI symlink lands in brew's bin. Its uninstall runs the real `directa uninstall --agent-only`, so it quits and unregisters a running app's agent (recoverable at the app's next launch). It refuses to run when a directa cask is already installed, never installs to the real /Applications (smoke.sh and smoke-launchd.sh cover behavior at the real path), and leaves nothing behind.
- The gate skips the strict `--new-cask` audit (a `gktool` signing scan and minimum-OS enforcement), which passes only on a Developer ID signed, notarized DMG; nothing runs it automatically, so run it by hand against one.

## make install

`make install`: CLI + daemon to `~/.local/bin`, app to `/Applications`, then `daemon install`.
