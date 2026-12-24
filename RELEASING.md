# Releasing DayScribe

A release is a notarized `DayScribe.dmg` attached to a GitHub Release. The
README's download link points at `releases/latest/download/DayScribe.dmg`, so
publishing a release is all it takes for new downloads to get it.

Signing uses the **Laldinsoft Ltd** team (`A8F2K75G7M`) and its
**Developer ID Application** certificate. That is a different certificate from
the Apple Distribution one Xcode manages for the App Store apps: `codesign`
needs the private key locally, so it cannot be cloud-managed.

## Publishing a release

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in
   `Resources/Info.plist`.
2. In `CHANGELOG.md`, rename `## Unreleased` to `## X.Y.Z — YYYY-MM-DD`. That
   section becomes the release notes.
3. Commit, then tag and push:

   ```sh
   git tag vX.Y.Z
   git push origin main vX.Y.Z
   ```

The **Release** workflow checks the tag matches `Info.plist`, runs
`scripts/release.sh`, smoke-tests the result, and publishes the release.
Notarization uploads the app twice (the app, then the disk image), so expect
it to take 15–30 minutes.

## What the in-app updater relies on

From the first release that has the updater (the one after 0.4.0), every
installed copy updates itself from
`api.github.com/repos/laldinsoft/dayscribe/releases/latest`. Every release
must therefore:

- be tagged `vX.Y.Z` (numbers only) and not be a draft or pre-release; a
  pre-release is the way to publish a build the updater must not offer;
- carry the assets `DayScribe.dmg` and `DayScribe.dmg.sha256` under exactly
  those names, the image no larger than 1 GiB;
- hold an app whose `CFBundleShortVersionString` equals the tag, with bundle id
  `com.laldinsoft.dayscribe`, signed with the Developer ID of team
  `A8F2K75G7M` and notarized with the ticket stapled. `scripts/release.sh`
  already does all of this.

Keep the bundle id and the signing team: macOS ties the microphone permission
to them, so a release signed any other way would ask every user for it again,
and the updater refuses it anyway.

A release that misses any of these is refused by every installed copy, so it is
never half-installed. Publishing a release starts automatic downloads (about
430 MB each) on users' Macs within a day; each copy installs it once it has
been idle for five minutes, never while a note is in hand.

Copies of 0.4.0 and earlier have no updater: their users install the first
release with one by hand, from the download link.

## Releasing from a Mac instead

With the Developer ID certificate in your keychain and notary credentials
stored once:

```sh
xcrun notarytool store-credentials dayscribe-notary \
  --key AuthKey_XXXXXXXXXX.p8 --key-id XXXXXXXXXX --issuer <issuer id>
make release
```

This produces `dist/DayScribe.dmg` and its `.sha256`, verified with `stapler`
and `spctl` exactly as Gatekeeper will check them. Upload both to a GitHub
Release by hand.

## Repository secrets

| Secret | Value |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | The Developer ID certificate and key exported from Keychain Access as `.p12`, then `base64 -i DeveloperID.p12 \| pbcopy` |
| `DEVELOPER_ID_P12_PASSWORD` | The password chosen when exporting the `.p12` |
| `NOTARY_KEY_P8` | The full text of the App Store Connect API key, `AuthKey_XXXXXXXXXX.p8` |
| `NOTARY_KEY_ID` | That key's Key ID |
| `NOTARY_ISSUER_ID` | The Issuer ID shown above the keys list in App Store Connect |

The API key needs the **Developer** role. Keep the `.p12`, its password and
the `.p8` in the company password manager; Apple lets you download a `.p8`
only once.

## Certificate expiry

The current Developer ID certificate expires on **1 February 2027**, capped by
Apple's intermediate authority. Releases already published keep opening after
that, because each is timestamped and notarized. To publish after that date,
create a new Developer ID Application certificate (Xcode → Settings → Accounts
→ Manage Certificates) and replace the two `DEVELOPER_ID_P12_*` secrets.
