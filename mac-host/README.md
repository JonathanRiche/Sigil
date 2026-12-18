# Sigil Host for macOS

A Gliff protocol v1 server for the Sigil Android and iOS clients, plus Sigil's
desktop actions (dock, app list, launch, focus, media keys, text) and desktop
audio. Same wire protocol as a Hyprland host; no client or core changes.

- `Sigil Host.app` (menu-bar agent, `dev.omarchy.sigil.host`) owns the Screen
  Recording and Accessibility permissions and does all the work.
- `gliff-server` is the command Sigil runs over SSH; it relays to the app over
  a private Unix socket (`HostIPC.swift`).

## Install / rebuild (on the Mac)

```
~/sigil-mac-host/install-mac-host.sh            # unit tests, then build, sign, install if changed
~/sigil-mac-host/install-mac-host.sh --force    # reinstall even if unchanged
```

Works in Terminal or over SSH. The app is signed only with an Apple
Development certificate of the paid team **RICHE VENTURES, INC.** (team ID
`38GQPVTPNT`, read from the certificate's OU), never the personal
`j.riche64@gmail.com` team that is also in the keychain; the newest such
certificate wins, and the signed bundle's TeamIdentifier is checked before it is
installed. `SIGIL_SIGN_TEAM` / `SIGIL_SIGN_IDENTITY` override (`-` = ad-hoc). Over SSH the login keychain is locked, so `build-app.sh` signs
through a tiny helper app started in the logged-in GUI session with `open`.
With a certificate, macOS keeps the Screen Recording / Accessibility grants
across rebuilds. A change of signer (ad-hoc to certificate, or a new
certificate) needs them switched on once more.

## How desktop actions and audio reach the app

The Sigil core runs fixed helpers written for Hyprland/PipeWire:
`python3 -c '<core/src/desktop.py>' <kind> <identity>` and
`python3 -c '<core/src/audio_helper.py>'`. `build-app.sh` installs
`~/.local/share/sigil-host/bin/python3 -> gliff-server` and a marked block in
`~/.zshenv` that puts it first on PATH **only for non-interactive SSH
commands**. Run as `python3`, gliff-server recognises exactly those two scripts
by their first line (`SigilHelper` in `DesktopAction.swift`) and forwards them
to the app. Every other invocation `exec`s the next real python3 on PATH, so
Terminal and other SSH users are unaffected. The controller-input helper still
goes to python3 and reports `nouinput`, as before.

| kind | macOS behaviour |
| --- | --- |
| 1 metadata | `clients`: on-screen windows of regular apps (address = CGWindowID, class = bundle id), plus one entry per running app with no visible window (address = 2^32 + pid; focusing it acts like a Dock click). `outputs` = displays. `workspaces` = []. Battery from IOKit |
| 2 focus | activate the app (Accessibility frontmost) and raise the matching AX window |
| 3/4 | Control-Left/Right (Mission Control Spaces) |
| 6-13 | system media keys (volume, mute, play, next, previous, brightness) |
| 14 | Spotlight (Command-Space) |
| 15 | type the text (Unicode key events) |
| 16 | app name + 96x96 PNG icon for a bundle id |
| 17 | apps in /Applications, /System/Applications (+Utilities), ~/Applications, Finder and running apps |
| 18 | open / bring forward an app by bundle id |
| 22 | wake sleeping displays before mirroring |
| 5, 19-21 | fail cleanly (no numbered Spaces, no phone-sized screens) |

Audio: ScreenCaptureKit system audio (48 kHz stereo, speakers keep playing),
Opus-encoded by AudioToolbox as 10 ms CELT frames (TOC config 30) at
128 kbit/s, in the exact `SIGIL-AUDIO 1 opus 48000 2 480` stream the core
parses (`AudioWire.swift`, `AudioCapture.swift`). Silence frames keep 100
packets/s when capture is quiet. Needs the app's Screen Recording permission.
Without it, the stream reports "capture failed".

## Checks

- `swift test` on the Mac (protocol, shim classification, encoder vs libopus,
  real app list / icon / metadata queries, audio stream over a socket pair).
- `scripts/check-audio-stream.py user@mac -i KEY` runs the core's exact audio
  command over SSH and validates or decodes the stream (from any machine with
  this repo).
