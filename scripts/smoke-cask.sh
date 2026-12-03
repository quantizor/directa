#!/bin/zsh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_TIER=0
[[ "${1:-}" == "--install" ]] && INSTALL_TIER=1

TAP="quantizor/tap"
TOKEN="quantizor/tap/directa"
TAP_DIR="$(brew --repository)/Library/Taps/quantizor/homebrew-tap"
WORK="$(mktemp -d /tmp/directa-cask-smoke.XXXXXX)"

fail() { echo "CASK SMOKE FAIL: $1" >&2; exit 1 }
pass() { echo "  ok: $1" }
note() { echo "  note: $1" }

cleanup() {
  brew untap "$TAP" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

if [[ "$INSTALL_TIER" == "1" ]]; then
  if [[ "${DIRECTA_CASK_DESTRUCTIVE:-0}" != "1" ]]; then
    fail "the --install tier quits and unregisters your running app; re-run with DIRECTA_CASK_DESTRUCTIVE=1 to accept that"
  fi
  if brew list --cask directa >/dev/null 2>&1; then
    fail "a directa cask is already installed; refusing to run the destructive tier over it"
  fi
fi

echo "building the app + DMG (this can take a minute)…"
SKIP_NOTARIZE=1 DIRECTA_DMG_QUARANTINE=0 make -C "$ROOT" dmg >/dev/null 2>&1 \
  || fail "make dmg failed; run it directly to see why"
VERSION="$("$ROOT/.build/release/directa" --version 2>/dev/null || echo 0.0.0)"
DMG="$ROOT/dist/directa-${VERSION}.dmg"
[[ -f "$DMG" ]] || fail "expected DMG at $DMG"
SHA="$(shasum -a 256 "$DMG" | awk '{print $1}')"
pass "built directa-${VERSION}.dmg (sha ${SHA:0:12}…)"

brew untap "$TAP" >/dev/null 2>&1 || true
brew tap-new "$TAP" --no-git >/dev/null 2>&1 || fail "brew tap-new"
rm -rf "$TAP_DIR/.github" 2>/dev/null || true
mkdir -p "$TAP_DIR/Casks"

/usr/bin/python3 - "$ROOT/packaging/homebrew/directa.rb" "$TAP_DIR/Casks/directa.rb" \
  "$VERSION" "$SHA" "$ROOT/dist" <<'PY'
import re, sys
src, dst, version, sha, dist = sys.argv[1:6]
text = open(src).read()
text = re.sub(r'version "[^"]*"', f'version "{version}"', text, count=1)
text = re.sub(r'sha256 "[^"]*"', f'sha256 "{sha}"', text, count=1)
text = re.sub(
    r'url "[^"]*"',
    f'url "file://{dist}/directa-#{{version}}.dmg"',
    text, count=1)
open(dst, "w").write(text)
PY
pass "generated local cask (file:// DMG)"

echo "=== brew style ==="
brew style "$TAP" >/dev/null 2>&1 || fail "brew style reported offenses (run: brew style $TAP)"
pass "brew style clean"

echo "=== brew audit ==="
brew audit --cask "$TOKEN" >/dev/null 2>&1 \
  || note "brew audit reported issues (some are expected for a file:// local build)"
note "skipped --new-cask audit; nothing runs it automatically, so run it by hand against a notarized DMG"

echo "=== brew info / dry-run / fetch ==="
brew info --cask "$TOKEN" >/dev/null 2>&1 || fail "brew info"
pass "brew info"
brew install --cask --dry-run "$TOKEN" >/dev/null 2>&1 || fail "brew install --dry-run"
pass "brew install --dry-run"
brew fetch --cask "$TOKEN" >/dev/null 2>&1 || fail "brew fetch (sha256 mismatch?)"
pass "brew fetch verified the checksum"

if [[ "$INSTALL_TIER" == "0" ]]; then
  echo "CASK SMOKE PASS (non-destructive; --install for the real install tier)"
  exit 0
fi

echo "=== install tier (temp --appdir) ==="
APPDIR="$WORK/Applications"
mkdir -p "$APPDIR"
brew install --cask --appdir="$APPDIR" "$TOKEN" >/dev/null 2>&1 || fail "brew install --cask"
[[ -d "$APPDIR/directa.app" ]] || fail "app not staged into --appdir"
pass "installed into $APPDIR"

CASK_APP="$(/bin/ls -d "$(brew --caskroom)/directa"/*/directa.app 2>/dev/null | head -1)"
[[ -n "$CASK_APP" ]] || fail "no Caskroom entry for directa"
[[ "$(/usr/bin/readlink "$CASK_APP" 2>/dev/null || echo "")" == "$APPDIR/directa.app" \
   || "$(cd "$CASK_APP" && pwd -P)" == "$(cd "$APPDIR/directa.app" && pwd -P)" ]] \
  || fail "Caskroom entry does not resolve to the installed app"
pass "Caskroom backlink resolves to the installed app"

BREW_CLI="$(brew --prefix)/bin/directa"
[[ -L "$BREW_CLI" ]] || fail "CLI symlink not created in brew's bin"
pass "CLI symlink at $BREW_CLI"

xattr -dr com.apple.quarantine "$APPDIR/directa.app" 2>/dev/null || true

echo "=== uninstall ==="
brew uninstall --cask --force "$TOKEN" >/dev/null 2>&1 || fail "brew uninstall"
[[ ! -e "$APPDIR/directa.app" ]] || fail "app survived uninstall"
[[ ! -e "$BREW_CLI" ]] || fail "CLI symlink survived uninstall"
pass "uninstall removed the app and the CLI symlink"

echo "CASK SMOKE PASS (install tier)"
