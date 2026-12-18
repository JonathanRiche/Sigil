#!/bin/bash
# Build and install the Sigil macOS host. Run on the Mac from anywhere, in
# Terminal or over SSH:
#   mac-host/scripts/build-app.sh            build, install if changed
#   mac-host/scripts/build-app.sh --force    reinstall even if the app is unchanged
#
# Installs:
#   ~/Applications/Sigil Host.app   (bundle id dev.omarchy.sigil.host, LSUIElement agent)
#   ~/.local/bin/gliff-server       (the command Sigil runs over SSH)
#   ~/.local/share/sigil-host/bin/python3 -> gliff-server, on PATH for
#       non-interactive SSH commands only (a marked block in ~/.zshenv). Sigil's
#       desktop actions (dock, app list, launch, focus, media keys, text) and
#       desktop audio run fixed `python3 -c` helpers; gliff-server answers those
#       two natively through the app and runs the real python3 for anything else.
#       SIGIL_NO_PYTHON_SHIM=1 skips this (and removes nothing).
#
# Signing: with a certificate, macOS keeps the Screen Recording and
# Accessibility grants across rebuilds (they follow the bundle id and signing
# certificate instead of the exact binary). The app is signed only with an
# "Apple Development" certificate of the paid team RICHE VENTURES, INC.
# (team ID 38GQPVTPNT, the certificate's OU), never the personal team that is
# also in this keychain; the newest such certificate wins. SIGIL_SIGN_TEAM picks
# another team, SIGIL_SIGN_IDENTITY a specific identity (name or SHA-1; "-" =
# ad-hoc, whose grants reset whenever the binary changes). The signed bundle's
# TeamIdentifier is checked before installing. Over SSH the login keychain is locked, so the app is
# signed by a small helper started in the logged-in GUI session with `open`
# (someone must be logged in at the Mac, as for Sigil itself).
set -euo pipefail

FORCE=0
[[ "${1:-}" == "--force" ]] && FORCE=1

cd "$(dirname "$0")/.."
ROOT=$PWD
APP_NAME="Sigil Host.app"
BUNDLE_ID=dev.omarchy.sigil.host
DEST_DIR="${SIGIL_APP_DIR:-$HOME/Applications}"
BIN_DIR="${SIGIL_BIN_DIR:-$HOME/.local/bin}"
SHIM_DIR="${SIGIL_SHIM_DIR:-$HOME/.local/share/sigil-host/bin}"
STATE_DIR="$HOME/Library/Application Support/$BUNDLE_ID"
VERSION=0.2.0
TEAM="${SIGIL_SIGN_TEAM:-38GQPVTPNT}"  # RICHE VENTURES, INC.

# Valid code-signing identities as "SHA1<TAB>name<TAB>team OU<TAB>org<TAB>expiry epoch".
identities() {
  local hash name pem subject
  security find-identity -v -p codesigning 2>/dev/null | sed -nE 's/^ *[0-9]+\) ([0-9A-F]{40}) "(.*)"$/\1	\2/p' | sort -u |
    while IFS=$'\t' read -r hash name; do
      pem=$(security find-certificate -a -Z -p 2>/dev/null | awk -v h="$hash" '
        /^SHA-1 hash:/ { keep = ($3 == h) } keep && /BEGIN CERT/ { p = 1 } p && keep { print } /END CERT/ { if (p && keep) exit; p = 0 }')
      [[ -z "$pem" ]] && continue
      subject=$(openssl x509 -noout -subject -nameopt multiline <<<"$pem" 2>/dev/null)
      local ou org end
      ou=$(sed -nE 's/^ *organizationalUnitName *= *(.*)$/\1/p' <<<"$subject" | head -1)
      org=$(sed -nE 's/^ *organizationName *= *(.*)$/\1/p' <<<"$subject" | head -1)
      end=$(date -j -f "%b %e %T %Y %Z" "$(openssl x509 -noout -enddate <<<"$pem" | cut -d= -f2)" +%s 2>/dev/null || echo 0)
      printf '%s\t%s\t%s\t%s\t%s\n' "$hash" "$name" "$ou" "$org" "$end"
    done
}

if [[ "${SIGIL_SIGN_IDENTITY:-}" == "-" ]]; then
  IDENTITY=-
  IDENTITY_LABEL=ad-hoc
  TEAM=""
else
  ALL=$(identities)
  if [[ -n "${SIGIL_SIGN_IDENTITY:-}" ]]; then
    LINE=$(awk -F'\t' -v want="$SIGIL_SIGN_IDENTITY" '$1 == want || index($2, want) == 1' <<<"$ALL" | sort -t$'\t' -k5,5nr | head -1)
    TEAM=$(cut -f3 <<<"$LINE")
  else
    LINE=$(awk -F'\t' -v team="$TEAM" '$3 == team && $2 ~ /^Apple Development: /' <<<"$ALL" | sort -t$'\t' -k5,5nr | head -1)
  fi
  if [[ -z "$LINE" ]]; then
    echo "error: no valid Apple Development certificate for team ${TEAM:-${SIGIL_SIGN_IDENTITY:-?}} in the keychain." >&2
    echo "       Valid identities found:" >&2
    awk -F'\t' '{ printf "         %s  (team %s, %s)\n", $2, $3, $4 }' <<<"$ALL" >&2
    echo "       Add the RICHE VENTURES, INC. certificate in Xcode > Settings > Accounts, or set SIGIL_SIGN_IDENTITY=- for ad-hoc." >&2
    exit 1
  fi
  IDENTITY=$(cut -f1 <<<"$LINE")
  IDENTITY_LABEL=$(cut -f2 <<<"$LINE")
  echo "signing identity: $IDENTITY_LABEL (team $(cut -f3 <<<"$LINE"), $(cut -f4 <<<"$LINE"))"
fi

swift build -c release --product SigilHost
swift build -c release --product gliff-server
BIN=$(swift build -c release --show-bin-path)

STAGE="$ROOT/.build/stage/$APP_NAME"
rm -rf "$ROOT/.build/stage"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$BIN/SigilHost" "$STAGE/Contents/MacOS/SigilHost"
cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Sigil Host</string>
  <key>CFBundleDisplayName</key><string>Sigil Host</string>
  <key>CFBundleExecutable</key><string>SigilHost</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSScreenCaptureUsageDescription</key><string>Sigil Host streams this Mac's screen and sound to the Sigil app over SSH.</string>
  <key>NSHumanReadableCopyright</key><string>Sigil macOS host (Gliff protocol v1 server)</string>
</dict>
</plist>
PLIST

# --- gliff-server and the python3 shim (no permissions; replaced freely) ---
mkdir -p "$BIN_DIR"
install -m 0755 "$BIN/gliff-server" "$BIN_DIR/gliff-server.new"
codesign --force --sign - --identifier dev.omarchy.sigil.gliff-server "$BIN_DIR/gliff-server.new" 2>/dev/null
mv -f "$BIN_DIR/gliff-server.new" "$BIN_DIR/gliff-server"
echo "installed $BIN_DIR/gliff-server"

if [[ "${SIGIL_NO_PYTHON_SHIM:-0}" != 1 ]]; then
  mkdir -p "$SHIM_DIR"
  ln -sfn "$BIN_DIR/gliff-server" "$SHIM_DIR/python3"
  ZSHENV="$HOME/.zshenv"
  if ! grep -q '>>> Sigil Host python3 shim >>>' "$ZSHENV" 2>/dev/null; then
    # Appended last so it comes first on PATH; only for commands run by sshd
    # (non-interactive), so Terminal's python3 is untouched.
    cat >> "$ZSHENV" <<ZSH

# >>> Sigil Host python3 shim >>> (managed by sigil-mac-host/mac-host/scripts/build-app.sh)
# Sigil runs its desktop actions and desktop audio as fixed \`python3 -c\` helpers
# over SSH; gliff-server answers those through Sigil Host.app and runs the real
# python3 for everything else. Interactive shells are not affected.
if [[ -n "\$SSH_CONNECTION" && ! -o interactive && -x "$SHIM_DIR/python3" ]]; then
  path=("$SHIM_DIR" \$path)
fi
# <<< Sigil Host python3 shim <<<
ZSH
    echo "added the Sigil python3 shim block to $ZSHENV"
  fi
  LOGIN_SHELL=$(dscl . -read "/Users/$USER" UserShell 2>/dev/null | awk '{print $2}')
  if [[ -n "$LOGIN_SHELL" && "$(basename "$LOGIN_SHELL")" != zsh ]]; then
    echo "warning: your login shell is $LOGIN_SHELL, not zsh; put $SHIM_DIR first on PATH for SSH commands yourself" >&2
  fi
  echo "installed $SHIM_DIR/python3 -> gliff-server"
fi

# --- the app ---
NEW_HASH=$( (shasum -a 256 "$STAGE/Contents/MacOS/SigilHost" "$STAGE/Contents/Info.plist"; echo "$IDENTITY") | shasum -a 256 | cut -d' ' -f1)
OLD_HASH=$(cat "$STATE_DIR/installed-app.sha256" 2>/dev/null || true)
if [[ $FORCE -eq 0 && "$NEW_HASH" == "$OLD_HASH" && -d "$DEST_DIR/$APP_NAME" ]]; then
  echo "app unchanged; kept $DEST_DIR/$APP_NAME (signed by $IDENTITY_LABEL)"
  pgrep -x SigilHost >/dev/null || open -g -j "$DEST_DIR/$APP_NAME" || true
  exit 0
fi

signed_by() { codesign -dvv "$1" 2>&1 | sed -n 's/^Authority=//p' | head -1; }

sign_app() {
  if [[ "$IDENTITY" == "-" ]]; then
    codesign --force --sign - --identifier "$BUNDLE_ID" "$STAGE"
    return
  fi
  if codesign --force --sign "$IDENTITY" --timestamp=none --identifier "$BUNDLE_ID" "$STAGE" 2>"$ROOT/.build/codesign.log"; then
    return
  fi
  if ! grep -q -e errSecInternalComponent -e "User interaction is not allowed" "$ROOT/.build/codesign.log"; then
    cat "$ROOT/.build/codesign.log" >&2
    return 1
  fi
  # The login keychain is locked in this (SSH) session: sign from the GUI session.
  echo "keychain locked here (SSH); signing in the logged-in GUI session"
  local signer="$ROOT/.build/signer/Sigil Signer.app" log="$ROOT/.build/signer/codesign.log"
  rm -rf "$ROOT/.build/signer"
  mkdir -p "$signer/Contents/MacOS"
  cat > "$signer/Contents/Info.plist" <<SPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>dev.omarchy.sigil.signer</string>
  <key>CFBundleExecutable</key><string>sign</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
SPLIST
  cat > "$signer/Contents/MacOS/sign" <<'SIGN'
#!/bin/bash
# Sigil Signer: codesign in the GUI session. Arguments: identity identifier bundle
exec /usr/bin/codesign --force --sign "$1" --timestamp=none --identifier "$2" "$3"
SIGN
  chmod +x "$signer/Contents/MacOS/sign"
  : > "$log"
  if ! open -W -n -g -j --stdout "$log" --stderr "$log" "$signer" --args "$IDENTITY" "$BUNDLE_ID" "$STAGE"; then
    echo "error: could not start the signing helper in the GUI session (is someone logged in at the Mac?)" >&2
    return 1
  fi
  cat "$log"
  [[ "$(signed_by "$STAGE")" == "$IDENTITY_LABEL" ]]
}

if ! sign_app; then
  echo "error: signing with $IDENTITY_LABEL failed; the installed app was left as it is." >&2
  echo "       Run ~/sigil-mac-host/install-mac-host.sh in Terminal on the Mac (it may ask to allow keychain access)." >&2
  exit 1
fi
codesign --verify --strict "$STAGE"
if [[ -n "$TEAM" ]]; then
  SIGNED_TEAM=$(codesign -dvv "$STAGE" 2>&1 | sed -n 's/^TeamIdentifier=//p')
  if [[ "$SIGNED_TEAM" != "$TEAM" ]]; then
    echo "error: the app was signed by team ${SIGNED_TEAM:-none}, expected $TEAM; the installed app was left as it is." >&2
    exit 1
  fi
fi

OLD_SIGNER=""
[[ -d "$DEST_DIR/$APP_NAME" ]] && OLD_SIGNER=$(signed_by "$DEST_DIR/$APP_NAME")
mkdir -p "$DEST_DIR" "$STATE_DIR"
chmod 700 "$STATE_DIR"
# Copy next to the old bundle first and swap with mv, so a Sigil client that
# connects meanwhile (gliff-server launches the app on demand) can never start
# a half-copied or already-replaced bundle; then restart whatever is running.
rm -rf "$DEST_DIR/.$APP_NAME.new" "$DEST_DIR/.$APP_NAME.old"
cp -R "$STAGE" "$DEST_DIR/.$APP_NAME.new"
[[ -d "$DEST_DIR/$APP_NAME" ]] && mv "$DEST_DIR/$APP_NAME" "$DEST_DIR/.$APP_NAME.old"
mv "$DEST_DIR/.$APP_NAME.new" "$DEST_DIR/$APP_NAME"
for _ in 1 2 3; do
  pgrep -x SigilHost >/dev/null || break
  pkill -x SigilHost || true
  sleep 0.5
done
rm -rf "$DEST_DIR/.$APP_NAME.old"
echo "$NEW_HASH" > "$STATE_DIR/installed-app.sha256"
rm -rf "$ROOT/.build/stage" "$ROOT/.build/signer"
echo "installed $DEST_DIR/$APP_NAME, signed by $IDENTITY_LABEL${TEAM:+ (team $TEAM)}"
echo "  $(codesign -d -r- "$DEST_DIR/$APP_NAME" 2>&1 | grep designated)"
open -g -j "$DEST_DIR/$APP_NAME" || true
if [[ "$(signed_by "$DEST_DIR/$APP_NAME")" != "$OLD_SIGNER" ]]; then
  echo
  echo "NOTE: the app's signer changed (${OLD_SIGNER:-ad-hoc} -> $IDENTITY_LABEL)."
  echo "      macOS asks once more: switch on Sigil Host in System Settings > Privacy & Security >"
  echo "      Screen Recording and Accessibility (remove the old entry with '-' if it is listed but not working)."
  if [[ "$IDENTITY" != "-" ]]; then
    echo "      With a certificate this is the last time; later rebuilds keep the grants."
  fi
fi
