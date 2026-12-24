import Foundation

/// A release version: "0.4.0", "v1.2" (= 1.2.0). Numbers only; anything else (a
/// pre-release suffix, junk) is not a version the updater will act on.
public struct AppVersion: Comparable, CustomStringConvertible, Sendable {
    public let parts: [Int]

    public init?(_ text: String) {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
        let pieces = s.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(pieces.count) else { return nil }
        var parts: [Int] = []
        for p in pieces {
            guard !p.isEmpty, p.allSatisfy(\.isASCII), p.allSatisfy(\.isNumber), let n = Int(p) else { return nil }
            parts.append(n)
        }
        while parts.count < 3 { parts.append(0) }
        self.parts = parts
    }

    public var description: String {
        var p = parts
        while p.count > 3, p.last == 0 { p.removeLast() }
        return p.map(String.init).joined(separator: ".")
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0, y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }
}

/// The newest release as GitHub's `releases/latest` describes it.
public struct ReleaseInfo: Equatable, Sendable {
    public let version: AppVersion
    public let tag: String
    public let diskImage: URL
    public let checksum: URL
    /// The image's size as the feed declares it, if it does. Used to refuse early, to
    /// check free space and to show progress; the download itself is capped whatever
    /// this says.
    public let diskImageSize: Int64?
    /// The release's page on GitHub, built from the repository and the validated tag.
    /// The feed's own `html_url` is never used.
    public let page: URL

    public static let diskImageName = "DayScribe.dmg"
    public static let checksumName = "DayScribe.dmg.sha256"
}

/// The most the updater will read of each thing it downloads, and how long it waits.
/// The speech model is inside the app, so today's image is about 430 MB (0.3.0's was
/// 450,222,832 bytes). The image cap leaves room for a larger model or a second slice
/// and still stops a broken or hostile server from filling the disk before the
/// signature check could refuse it.
public enum UpdateLimits {
    public static let feedBytes = 1 << 20                    // 1 MiB of release JSON
    public static let checksumBytes = 4 << 10                // 4 KiB for one shasum line
    public static let diskImageBytes: Int64 = 1 << 30        // 1 GiB, over twice today's image
    /// Used for the free-space check when the feed doesn't declare a size.
    public static let assumedDiskImageBytes: Int64 = 600 << 20

    /// The feed and the checksum: a stalled request gives up after 30 s, and the
    /// whole transfer after two minutes.
    public static let smallRequestTimeout: TimeInterval = 30
    public static let smallResourceTimeout: TimeInterval = 120
    /// The image: no data for a minute ends it, and so does a transfer still going
    /// after three hours (430 MB at about a third of a megabit per second).
    public static let imageRequestTimeout: TimeInterval = 60
    public static let imageResourceTimeout: TimeInterval = 3 * 3600
}

public enum UpdateFeed {
    /// The repository's latest published release (drafts and pre-releases are excluded
    /// by GitHub). No key: the public API allows 60 requests an hour per address, and
    /// the app asks about once a day.
    public static let latestURL = URL(string: "https://api.github.com/repos/laldinsoft/dayscribe/releases/latest")!
    public static let releasesPage = URL(string: "https://github.com/laldinsoft/dayscribe/releases/latest")!

    public enum ParseError: Error, Equatable, LocalizedError {
        case notARelease, badVersion(String), missingAsset(String), tooLarge(String)
        public var errorDescription: String? {
            switch self {
            case .notARelease: return "The release feed could not be read."
            case .badVersion(let tag): return "The latest release has no plain version number (\(tag))."
            case .missingAsset(let name): return "The latest release has no \(name)."
            case .tooLarge(let name): return "The latest release's \(name) is larger than an update can be."
            }
        }
    }

    private struct Wire: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: String; let size: Int64? }
        let tag_name: String
        let draft: Bool?
        let prerelease: Bool?
        let assets: [Asset]
    }

    /// Reads GitHub's `releases/latest`. Assets must be `https`; `allowFileAssets` is for
    /// tests and debug builds pointed at a local feed.
    public static func parse(_ data: Data, allowFileAssets: Bool = false) throws -> ReleaseInfo {
        guard data.count <= UpdateLimits.feedBytes,
              let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.draft != true, wire.prerelease != true else {
            throw ParseError.notARelease
        }
        guard let version = AppVersion(wire.tag_name), let page = releasePage(tag: wire.tag_name) else {
            throw ParseError.badVersion(wire.tag_name)
        }
        let schemes = allowFileAssets ? ["https", "file"] : ["https"]
        func asset(_ name: String) throws -> Wire.Asset {
            guard let a = wire.assets.first(where: { $0.name == name }), let url = URL(string: a.browser_download_url),
                  schemes.contains(url.scheme?.lowercased() ?? ""), url.scheme == "file" || url.host?.isEmpty == false else {
                throw ParseError.missingAsset(name)
            }
            return a
        }
        let image = try asset(ReleaseInfo.diskImageName), sum = try asset(ReleaseInfo.checksumName)
        if let size = image.size, size > UpdateLimits.diskImageBytes { throw ParseError.tooLarge(ReleaseInfo.diskImageName) }
        if let size = sum.size, size > Int64(UpdateLimits.checksumBytes) { throw ParseError.tooLarge(ReleaseInfo.checksumName) }
        return ReleaseInfo(version: version, tag: wire.tag_name,
                           diskImage: URL(string: image.browser_download_url)!,
                           checksum: URL(string: sum.browser_download_url)!,
                           diskImageSize: image.size.flatMap { $0 > 0 ? $0 : nil }, page: page)
    }

    /// `https://github.com/laldinsoft/dayscribe/releases/tag/<tag>` for a tag that is
    /// "v" and a plain version ("v0.5.0"); nil for anything else.
    public static func releasePage(tag: String) -> URL? {
        guard tag.hasPrefix("v"), AppVersion(tag) != nil,
              tag.allSatisfy({ $0 == "v" || $0 == "." || ($0.isASCII && $0.isNumber) }) else { return nil }
        return URL(string: "https://github.com/laldinsoft/dayscribe/releases/tag/\(tag)")
    }

    /// The hex digest from a `shasum -a 256` line ("<64 hex>  DayScribe.dmg"), lower-cased.
    public static func parseChecksum(_ text: String) -> String? {
        guard let first = text.split(whereSeparator: \.isWhitespace).first else { return nil }
        let hex = first.lowercased()
        guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit && $0.isASCII }) else { return nil }
        return hex
    }
}

/// When the updater may check, and when it may put a new version in.
public enum UpdateTiming {
    /// An automatic install waits until DayScribe has had nothing to do for this long,
    /// so it doesn't relaunch just as someone reaches for the shortcut again.
    public static let settle: TimeInterval = 5 * 60

    /// Whether a check is due: none yet, or the last was at least `interval` ago (or in
    /// the future, after a clock change).
    public static func checkIsDue(last: Date?, now: Date, interval: TimeInterval = 24 * 3600) -> Bool {
        guard let last else { return true }
        let elapsed = now.timeIntervalSince(last)
        return elapsed >= interval || elapsed < 0
    }

    /// Whether DayScribe may be replaced and relaunched now. Never while recording,
    /// transcribing or writing a note, or with a recording still waiting in `Pending/`.
    /// An automatic install also needs automatic installs on and `settle` seconds of
    /// quiet; one the user asked for goes as soon as DayScribe is idle.
    public static func mayInstall(idle: Bool, idleFor: TimeInterval, userAsked: Bool, autoInstall: Bool,
                                  settle: TimeInterval = settle) -> Bool {
        guard idle else { return false }
        if userAsked { return true }
        return autoInstall && idleFor >= settle
    }
}

/// Free space for a download this size. The image is downloaded to the temporary
/// folder, then the app inside it is copied beside the installed one; both must fit and
/// still leave `headroom` free, so that notes and recordings can always be written.
public enum UpdateSpace {
    public static let headroom: Int64 = 1_000_000_000   // "1 GB", as Finder counts

    /// The unpacked app is a little larger than its compressed image: 0.3.0's image is
    /// 450 MB and its app takes 493 MB on disk. Half again is a safe estimate before the
    /// image is open.
    public static func unpackedEstimate(imageBytes: Int64) -> Int64 { imageBytes + imageBytes / 2 }

    /// The bytes still missing (0 when there is room). `appFree` is nil when the app's
    /// volume is the temporary folder's, in which case both must fit on that one.
    public static func shortfall(imageBytes: Int64, downloadFree: Int64, appFree: Int64?) -> Int64 {
        let unpacked = unpackedEstimate(imageBytes: imageBytes)
        guard let appFree else {
            return max(0, imageBytes + unpacked + headroom - downloadFree)
        }
        return max(0, imageBytes + headroom - downloadFree) + max(0, unpacked + headroom - appFree)
    }

    /// For messages: "1.2 GB".
    public static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
