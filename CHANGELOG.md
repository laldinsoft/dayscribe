# Changelog

## Unreleased

- DayScribe updates itself. It checks this repository's GitHub releases at
  launch and once a day, and **Check for Updates…** in the menu checks at
  once. A new version (about 430 MB, with the speech model inside) goes in only
  if it matches the release's checksum and is signed by Laldinsoft, notarized
  by Apple, accepted by Gatekeeper and has DayScribe's bundle id. It then
  replaces the app in one step, wherever it is kept, and reopens.
- The previous version (about 500 MB) goes to the Trash, never deleted. If the
  Trash refuses it, the Updates submenu says where it was left. Only the copy
  that is running is replaced: if it was moved, replaced or updated by hand
  since launch, nothing is installed.
- If the daily check is due when a waiting version would go in by itself, the
  check runs first, and a version withdrawn or replaced by then doesn't go in;
  one withdrawn since the last check can still go in until the next. After a
  failed check a waiting version waits for one that succeeds, retried hourly.
  Choosing Install downloads and installs even with automatic checking off. Not Now holds a version
  back for a day, across restarts; Install X.Y.Z in the menu installs exactly
  that version; after one update, nothing more is installed until DayScribe
  reopens.
- Never while a note is in hand: nothing is replaced while recording,
  transcribing or writing a note, or while a recording waits in `Pending/`.
  New recordings are held off from the moment the swap is decided until the
  relaunch. Automatic installs also wait for five idle minutes.
- The download is streamed to disk, needs room for itself and the new app with
  1 GB to spare, and is removed if it fails, is refused or is cancelled.
  Automatic downloads skip metered and Low Data Mode connections. A download
  you start shows its progress, with Cancel.
- The menu's **Updates** submenu turns off automatic checking or automatic
  installing. The app's only preferences are these two switches, the time of
  the last check, versions declined with Not Now in the last day, and where a
  previous version was left if the Trash refused it.
- Transcription is still entirely local, and DayScribe sends no audio or notes
  (a notes folder in a synced Documents folder syncs through that service).
  The README, `SECURITY.md` and `CONTRIBUTING.md` now say what goes online
  (update checks and downloads only), what doesn't, and how to turn it off.
  Copies of 0.4.0 and earlier have no updater: install the next release by
  hand once.
- whisper.cpp 1.9.4 → 1.9.6 (its ggml 0.23.0 → 1.0.0), for its fixes. The
  sample transcribes to the same text. No speed change is claimed: one Apple
  Silicon Mac showed none, and the CI timings were inconclusive, especially on
  Intel. The `small.en` model is unchanged.
- `scripts/bootstrap.sh` replaces the extracted whisper.cpp source and rebuilds
  the engine from scratch when the pinned version changes. It used to keep
  building the old source, or mix old and new objects.
- Swift 6 language mode (tools version 6.0).
- CI and releases run on GitHub's macOS 26 images (Apple Silicon and Intel).
  The macOS 15 images retire in November 2027. The app still supports macOS 14
  on both.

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
