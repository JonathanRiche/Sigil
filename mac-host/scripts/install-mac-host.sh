#!/bin/bash
# Sigil Host for macOS: test, build, sign, install and report. Installed as
# ~/sigil-mac-host/install-mac-host.sh; run it in Terminal or over SSH:
#   ~/sigil-mac-host/install-mac-host.sh                 tests, then build/sign/install if changed
#   ~/sigil-mac-host/install-mac-host.sh --force         reinstall even if unchanged
#   ~/sigil-mac-host/install-mac-host.sh --skip-tests    no unit tests
#   ~/sigil-mac-host/install-mac-host.sh --open-settings open the Privacy panes that still need a switch
# Signing uses the RICHE VENTURES, INC. team's Apple Development certificate
# (team 38GQPVTPNT; see mac-host/scripts/build-app.sh), so permission grants
# survive rebuilds.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
if [[ -d "$HERE/mac-host" ]]; then PKG="$HERE/mac-host"; else PKG="$(cd "$HERE/.." && pwd)"; fi
TESTS=1
OPEN=0
BUILD_ARGS=()
for a in "$@"; do
  case "$a" in
    --skip-tests) TESTS=0 ;;
    --force) BUILD_ARGS+=(--force) ;;
    --open-settings) OPEN=1 ;;
    *) echo "unknown option $a" >&2; exit 2 ;;
  esac
done

cd "$PKG"
if [[ $TESTS -eq 1 ]]; then
  echo "== unit tests"
  LOG="$PKG/.build/unit-tests.log"
  mkdir -p "$PKG/.build"
  if ! swift test >"$LOG" 2>&1; then
    grep -E "error:|failed" "$LOG" | head -20 >&2
    echo "unit tests failed (full log: $LOG); nothing installed" >&2
    exit 1
  fi
  grep -E "Executed [0-9]+ tests" "$LOG" | tail -1
fi

echo "== build, sign, install"
scripts/build-app.sh ${BUILD_ARGS[@]+"${BUILD_ARGS[@]}"}

echo "== status"
sleep 1
STATUS=$("$HOME/.local/bin/gliff-server" --sigil-status 2>/dev/null || true)
echo "$STATUS"
SCREEN=$(grep -o '"screenRecording":[a-z]*' <<<"$STATUS" | cut -d: -f2)
AX=$(grep -o '"accessibility":[a-z]*' <<<"$STATUS" | cut -d: -f2)
echo "Screen Recording: ${SCREEN:-unknown}   Accessibility: ${AX:-unknown}"
if [[ "$SCREEN" != true || "$AX" != true ]]; then
  echo "Switch Sigil Host on in System Settings > Privacy & Security (Screen Recording and Accessibility)."
  if [[ $OPEN -eq 1 ]]; then
    if [[ "$SCREEN" != true ]]; then open "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"; fi
    if [[ "$AX" != true ]]; then open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"; fi
  fi
fi
