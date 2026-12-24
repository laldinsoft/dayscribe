# Security

DayScribe records and transcribes entirely on your Mac. The app's only network
code is its updater: it reads this repository's latest GitHub release and
downloads new versions over HTTPS. A new version is installed only if it
matches the release's SHA-256 checksum and is signed with Laldinsoft's
Developer ID, notarized by Apple and accepted by Gatekeeper; anything else is
refused and the installed app is left as it was. The build's downloads happen
in `scripts/`, from pinned URLs, and are verified against SHA-256 checksums
before use.

If you find a vulnerability, please open a GitHub security advisory for this
repository (Security → Report a vulnerability) rather than a public issue.
Include steps to reproduce and the affected version from
`Resources/Info.plist`.
