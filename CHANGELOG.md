# Changelog

## 0.5.0 — 2026-12-24

**Install this version by hand, once:** download `DayScribe.dmg` below and
replace DayScribe in Applications. Earlier versions can't update themselves;
from this one on, DayScribe does.

- **DayScribe updates itself.** It looks for a new version at launch and once a
  day, or at once with **Check for Updates…** in the menu. A new version (about
  430 MB, because the speech model is inside) goes in only if it matches the
  release's checksum and is signed by Laldinsoft and notarized by Apple. It
  replaces the app in one step, wherever you keep it, and reopens.
- **Never during a note.** Nothing is replaced while you are recording, while a
  note is being transcribed or written, or while a recording is waiting in
  DayScribe's Pending folder. An automatic install also waits until DayScribe
  has been idle for five minutes.
- **The previous version goes to the Trash**, never deleted. It is about 500 MB
  and stays there until you empty the Trash.
- **You choose.** The **Updates** submenu turns off automatic checking, or only
  automatic installing. **Not Now** holds a version back for a day. Choosing
  **Install** downloads it even with automatic checking off. A download you
  start shows its progress and can be cancelled. Automatic downloads skip
  metered and Low Data Mode connections. An update needs room for the download
  and the new app, with 1 GB to spare.
- **Still private.** Transcription stays on your Mac and DayScribe sends no
  audio or notes. Only update checks and downloads go online; the README says
  what they send and how to turn them off. If your Documents folder syncs
  through iCloud Drive or another service, your notes folder syncs with it.
- whisper.cpp, the speech engine, is updated to 1.9.6 for its fixes.

Behind the scenes: Swift 6, builds on GitHub's macOS 26 images, and the build
script now rebuilds whisper.cpp from scratch when its version changes.

## 0.4.0 — 2026-10-03

- App icon: a day-to-a-page calendar sheet whose last line is a sound wave
  turning into text. It is drawn in code by `icon/make-icon.swift`, and
  `make icon` regenerates `Resources/AppIcon.icns` and `docs/icon.png`.
- The README shows the icon.

## 0.3.0 — 2026-09-17

- Intel Mac support. `make build` now produces a universal app: Apple Silicon
  keeps Metal GPU inference, and Intel transcribes on the CPU with Accelerate
  and AVX2/FMA kernels. `scripts/bootstrap.sh` builds the whisper.cpp engine
  once per architecture and merges the static libraries with `lipo`.
- `make build ARCH=host|arm64|x86_64` builds a single architecture, and
  `scripts/smoke-test.sh --arch x86_64` runs the Intel slice through Rosetta 2
  on an Apple Silicon Mac.
- `scripts/package.sh` names its ZIP after what it built, so the default is now
  `dist/DayScribe-macOS-universal.zip`.
- CI runs the unit tests on Apple Silicon and Intel runners, and builds and
  smoke-tests the app on both.
- Downloadable releases. `make release` signs the universal app with
  Laldinsoft's Developer ID, notarizes and staples it, and wraps it in a
  notarized drag-to-Applications `dist/DayScribe.dmg`. Pushing a `v*` tag runs
  the same script in GitHub Actions and publishes the DMG to a GitHub Release,
  and the README links to the latest one.
- Signing with a real identity now adds a secure timestamp, which notarization
  requires.

## 0.2.0 — 2026-09-15

- Launch at Login via ServiceManagement, with the menu state refreshed each
  time the menu opens, plus `--enable-login`, `--disable-login` and
  `--login-status` command-line flags for scripting.
- `scripts/package.sh` produces a self-contained `dist/DayScribe-macOS-arm64.zip`
  with a SHA-256 sidecar for copying to another Apple Silicon Mac.
- Verified: extracted ZIP passes strict code-signature checks and transcribes
  the sample with all network access denied by a macOS sandbox.

## 0.1.0 — 2026-09-15

- Menu bar app with a Control–Option–N global shortcut (Carbon hotkey, so no
  Accessibility or Input Monitoring permission is needed).
- Local transcription with statically linked whisper.cpp v1.9.4 and the
  `small.en` model, using Metal and Accelerate on Apple Silicon.
- Append-only daily Markdown notes in `~/Documents/Dictation/` with an
  exclusive file lock, fsync before audio deletion, and midnight rollover
  based on when recording started.
- Failed or interrupted recordings are preserved in `~/Documents/Dictation/failed/`.
- 12 unit tests covering the notes writer and recording store, and a smoke
  test that runs real inference on whisper.cpp's bundled JFK sample.
