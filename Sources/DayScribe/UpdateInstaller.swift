import CryptoKit
import DayScribeCore
import Foundation
import Security

/// Downloads a release, proves it is ours, and swaps it in for the running copy, in
/// two steps:
/// - `prepare` checks free space, streams the disk image to disk, checks it, and stages
///   the new app beside nothing the user has. It can take as long as it likes, can be
///   cancelled, and leaves the installed app untouched.
/// - `reverify` re-checks the staged app (slow, off the main actor) and `swap` exchanges it
///   with the installed one in a single atomic rename: only the folder that was verified,
///   only over the copy this process was started from. If the volume can't do that, it
///   refuses and changes nothing.
/// - `discard` then moves what came out of the exchange (the old copy, about 500 MB) to
///   the Trash. Nothing that could be the user's is ever deleted.
///
/// What must hold before anything is installed:
/// - the disk image matches the published SHA-256 and is signed by our team;
/// - the app inside is signed with Laldinsoft's Developer ID (team A8F2K75G7M), carries
///   a notarization ticket, has this bundle id, and is sealed intact (every file,
///   the speech model included);
/// - Gatekeeper accepts it (`spctl --assess`);
/// - its version is the one the release announced, and newer than the running one.
///
/// The same bundle id and the same Developer ID team give the new copy the same
/// designated requirement as a published release, which is what macOS keys the
/// microphone permission to.
struct UpdateInstaller: Sendable {
    static let teamID = "A8F2K75G7M"
    static let bundleID = "com.laldinsoft.dayscribe"
    static let appName = "DayScribe.app"

    /// The code requirement every installed build must meet.
    static func appRequirement(team: String = teamID, bundleID: String = bundleID) -> String {
        // Developer ID: an Apple-anchored chain whose intermediate is the Developer ID CA
        // (…6.2.6) and whose leaf is a Developer ID Application certificate (…6.1.13).
        "identifier \"\(bundleID)\" and anchor apple generic"
            + " and certificate 1[field.1.2.840.113635.100.6.2.6] exists"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"
            + " and certificate leaf[subject.OU] = \"\(team)\""
            + " and notarized"
    }

    static func diskImageRequirement(team: String = teamID) -> String {
        "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    enum Failure: LocalizedError, Equatable {
        case notAnAppBundle(String)
        case translocated
        case notWritable(String)
        case notEnoughSpace(needed: Int64, folder: String)
        case spaceUnknown(String)
        case meteredNetwork
        case download(String)
        case tooLarge(String)
        case badChecksumFile
        case checksumMismatch
        case untrustedDiskImage(String)
        case mountFailed(String)
        case noAppInDiskImage
        case untrustedApp(String)
        case gatekeeperRejected(String)
        case wrongBundle(String)
        case versionMismatch(expected: String, found: String)
        case notNewer(String)
        case swapUnsupported(String)
        case replaceFailed(String)
        case notTheRunningCopy
        case targetChanged(String)
        case newerInPlace(String)

        var errorDescription: String? {
            switch self {
            case .notAnAppBundle(let p): return "This copy isn't an app bundle (\(p)), so it can't update itself."
            case .translocated:
                return "macOS is running DayScribe from a temporary read-only copy. Move it to Applications (or any folder), open it from there, and check again."
            case .notWritable(let folder): return "DayScribe can't replace itself in \(folder): you don't have permission to change that folder."
            case .notEnoughSpace(let needed, let folder):
                return "There isn't enough free space for the update: it needs about \(UpdateSpace.format(needed)) more on the disk holding \(folder), so that \(UpdateSpace.format(UpdateSpace.headroom)) stays free for your notes and recordings. Free some space and try again."
            case .spaceUnknown(let folder):
                return "DayScribe couldn't tell how much free space there is on the disk holding \(folder), so the update wasn't installed: it needs room for itself with \(UpdateSpace.format(UpdateSpace.headroom)) to spare for your notes and recordings."
            case .meteredNetwork:
                return "DayScribe doesn't download updates by itself on a metered or Low Data Mode connection. It will try again on another connection, or choose Check for Updates… to download now."
            case .download(let why): return "The download failed: \(why)"
            case .tooLarge(let what): return "The download was larger than an update can be (\(what)), so it was stopped."
            case .badChecksumFile: return "The release's checksum file couldn't be read."
            case .checksumMismatch: return "The download doesn't match the release's checksum, so it wasn't installed."
            case .untrustedDiskImage(let why): return "The disk image isn't signed by Laldinsoft, so it wasn't opened (\(why))."
            case .mountFailed(let why): return "The disk image couldn't be opened: \(why)"
            case .noAppInDiskImage: return "The disk image has no DayScribe app in it."
            case .untrustedApp(let why): return "The new version isn't signed by Laldinsoft and notarized by Apple, so it wasn't installed (\(why))."
            case .gatekeeperRejected(let why): return "Gatekeeper rejected the new version, so it wasn't installed (\(why))."
            case .wrongBundle(let id): return "The disk image holds a different app (\(id)), so it wasn't installed."
            case .versionMismatch(let e, let f): return "The release says \(e) but the app inside is \(f), so it wasn't installed."
            case .notNewer(let v): return "The release (\(v)) isn't newer than this copy."
            case .swapUnsupported(let folder):
                return "The disk holding \(folder) can't swap apps in one step, so DayScribe left this copy as it was. Download the new version from GitHub and replace the app by hand."
            case .replaceFailed(let why): return "The new version couldn't be put in place, so this copy was left as it was: \(why)"
            case .notTheRunningCopy:
                return "The DayScribe app on disk isn't the one that is running, so it wasn't updated. Quit DayScribe and open it again, or download the new version from GitHub and replace the app by hand."
            case .targetChanged(let p):
                return "The DayScribe app at \(p) was moved or replaced after DayScribe started, so it was left as it is. Quit DayScribe and open it again, or download the new version from GitHub and replace the app by hand."
            case .newerInPlace(let v):
                return "DayScribe \(v) is already in place, so nothing was installed. Quit DayScribe and open it again to use it."
            }
        }
    }

    /// The copy an update replaces: the bundle this process was started from, as it was at
    /// launch. A cheap check, not a fingerprint: nothing is ever deleted on the strength of
    /// it (whatever comes out of the exchange goes to the Trash), so it only has to catch a
    /// copy that was moved, replaced or updated by hand since launch.
    struct Target: Sendable, Equatable {
        let url: URL
        /// Volume and inode of the bundle directory.
        let device: UInt64
        let inode: UInt64
        /// The version this process is running.
        let version: AppVersion

        /// The bundle at `url`, if it is a directory with our bundle id and `version`.
        static func capture(_ url: URL, version: AppVersion?) -> Target? {
            guard let version, let found = Found.at(url), found.bundleID == UpdateInstaller.bundleID,
                  found.version == version else { return nil }
            return Target(url: url, device: found.device, inode: found.inode, version: version)
        }

        /// The running app's own bundle.
        static func running(_ bundle: Bundle = .main) -> Target? {
            capture(bundle.bundleURL, version: AppVersion(bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""))
        }
    }

    /// What is at a path now: a stat and the Info.plist, nothing more.
    struct Found {
        let device: UInt64
        let inode: UInt64
        let bundleID: String?
        let version: AppVersion?

        static func at(_ url: URL) -> Found? {
            var st = stat()
            guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return nil }
            let info = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
            return Found(device: UInt64(bitPattern: Int64(st.st_dev)), inode: UInt64(st.st_ino),
                         bundleID: info?["CFBundleIdentifier"] as? String,
                         version: (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init))
        }
    }

    /// A verified new version waiting beside the installed app.
    struct Staged: Sendable, Equatable {
        let version: AppVersion
        /// The verified app, on the installed app's own volume.
        let app: URL
        /// The private folder holding it, made by `prepare`.
        let folder: URL
        /// The copy it replaces.
        let target: Target
        let current: AppVersion?

        var installed: URL { target.url }
    }

    /// The staged folder as verified: its volume and inode.
    struct Verified: Sendable, Equatable {
        let device: UInt64
        let inode: UInt64

        /// Nil unless `url` is a directory (not a link).
        static func of(_ url: URL) -> Verified? {
            Found.at(url).map { Verified(device: $0.device, inode: $0.inode) }
        }
    }

    /// What `discard` did.
    enum Cleanup: Equatable, Sendable {
        /// The staging folder is gone (nothing had been exchanged).
        case removed
        /// What came out of the exchange is in the Trash, at this path if macOS said.
        case trashed(URL?)
        /// Something couldn't be moved or removed and is still at this path.
        case left(URL, String)
    }

    var appRequirement = Self.appRequirement()
    var diskImageRequirement = Self.diskImageRequirement()
    var runsGatekeeper = true
    var userAgent = "DayScribe"
    /// Where the image is downloaded; a test can point it elsewhere.
    var downloadFolder = FileManager.default.temporaryDirectory
    /// Free bytes on the volume holding a folder, nil when unknown; replaced in tests.
    var freeSpace: @Sendable (URL) -> Int64? = { UpdateInstaller.availableCapacity(at: $0) }
    /// `file:` asset URLs are for tests and debug builds pointed at a local feed.
    var allowsFileURLs: Bool = {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }()
    /// The atomic exchange; swapped out in tests to stand for a volume without it.
    /// Returns 0 or an errno.
    var exchange: @Sendable (String, String) -> Int32 = { a, b in
        renamex_np(a, b, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
    }
    /// Moves an item to the user's Trash; tests replace it with a folder of their own.
    var trash: @Sendable (URL) throws -> URL? = { url in
        var out: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &out)
        return out as URL?
    }

    /// Bytes received so far and the total, when known.
    typealias Progress = @Sendable (Int64, Int64?) -> Void

    // MARK: Steps

    /// The copy at the target's path must still be the one that is running: the same
    /// directory (volume and inode), our bundle id and the version we run. A stat and a plist
    /// read, so it is quick enough to run straight before the exchange.
    static func checkTarget(_ target: Target?) throws {
        guard let target else { throw Failure.notTheRunningCopy }
        guard let now = Found.at(target.url) else { throw Failure.targetChanged(target.url.path) }
        if let v = now.version, v > target.version, now.bundleID == bundleID {
            throw Failure.newerInPlace(v.description)
        }
        guard now.device == target.device, now.inode == target.inode, now.bundleID == bundleID,
              now.version == target.version else { throw Failure.targetChanged(target.url.path) }
        try checkReplaceable(target.url)
    }

    /// Fails early, before any download, when the running copy can't be replaced.
    static func checkReplaceable(_ app: URL) throws {
        guard app.pathExtension == "app" else { throw Failure.notAnAppBundle(app.path) }
        if app.path.contains("/AppTranslocation/") { throw Failure.translocated }
        let folder = app.deletingLastPathComponent()
        // Swapping a bundle renames entries in its folder, and the bundle's own ".." entry.
        guard access(folder.path, W_OK) == 0, access(app.path, W_OK) == 0 else {
            throw Failure.notWritable(folder.path)
        }
    }

    /// Fetches the latest release's description.
    func fetchRelease(from feed: URL) async throws -> ReleaseInfo {
        let data = try await fetch(feed, limit: UpdateLimits.feedBytes, accept: "application/vnd.github+json")
        return try UpdateFeed.parse(data, allowFileAssets: allowsFileURLs)
    }

    /// Refuses before downloading when the image and the unpacked app wouldn't both fit
    /// with `UpdateSpace.headroom` to spare. Free space that can't be read counts as not enough.
    func checkSpace(imageBytes: Int64, installed: URL) throws {
        let target = installed.deletingLastPathComponent()
        guard let downloadFree = freeSpace(downloadFolder) else { throw Failure.spaceUnknown(downloadFolder.path) }
        let same = Self.sameVolume(downloadFolder, target)
        var appFree: Int64?
        if !same {
            guard let free = freeSpace(target) else { throw Failure.spaceUnknown(target.path) }
            appFree = free
        }
        let short = UpdateSpace.shortfall(imageBytes: imageBytes, downloadFree: downloadFree, appFree: appFree)
        if short > 0 { throw Failure.notEnoughSpace(needed: short, folder: same ? downloadFolder.path : target.path) }
    }

    /// Downloads the disk image into `folder` and checks it against the published SHA-256.
    /// A partial or refused image is removed before this returns.
    func download(_ release: ReleaseInfo, into folder: URL, avoidMetered: Bool = false,
                  progress: @escaping Progress = { _, _ in }) async throws -> URL {
        guard let sumText = String(data: try await fetch(release.checksum, limit: UpdateLimits.checksumBytes), encoding: .utf8),
              let expected = UpdateFeed.parseChecksum(sumText) else { throw Failure.badChecksumFile }
        let dmg = folder.appendingPathComponent(ReleaseInfo.diskImageName)
        do {
            try await stream(release.diskImage, to: dmg, limit: UpdateLimits.diskImageBytes,
                             avoidMetered: avoidMetered, progress: progress)
            try Task.checkCancellation()
            try Self.verifyChecksum(of: dmg, expected: expected)
        } catch {
            try? FileManager.default.removeItem(at: dmg)
            throw error
        }
        return dmg
    }

    static func verifyChecksum(of file: URL, expected: String) throws {
        guard let handle = try? FileHandle(forReadingFrom: file) else { throw Failure.checksumMismatch }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == expected.lowercased() else { throw Failure.checksumMismatch }
    }

    /// Copies the app out of the disk image into `folder` and returns the copy. The image
    /// is checked before it is mounted and is detached before returning. The copy is
    /// refused when it wouldn't leave `UpdateSpace.headroom` free.
    func extractApp(from dmg: URL, into folder: URL) throws -> URL {
        if let why = Self.codeProblem(at: dmg, requirement: diskImageRequirement, nested: false) {
            throw Failure.untrustedDiskImage(why)
        }
        let mount = folder.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let attach = Self.run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-noautoopen", "-readonly",
                                                    "-mountpoint", mount.path, "-quiet"])
        guard attach.status == 0 else { throw Failure.mountFailed(attach.output) }
        defer {
            _ = Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force", "-quiet"])
            try? FileManager.default.removeItem(at: mount)
        }
        let source = mount.appendingPathComponent(Self.appName)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: source.path, isDirectory: &isDir), isDir.boolValue else {
            throw Failure.noAppInDiskImage
        }
        guard let free = freeSpace(folder) else { throw Failure.spaceUnknown(folder.path) }
        let needed = Self.size(of: source) + UpdateSpace.headroom
        if free < needed { throw Failure.notEnoughSpace(needed: needed - free, folder: folder.path) }
        let copy = folder.appendingPathComponent(Self.appName)
        try? FileManager.default.removeItem(at: copy)
        let ditto = Self.run("/usr/bin/ditto", [source.path, copy.path])
        guard ditto.status == 0 else {
            try? FileManager.default.removeItem(at: copy)
            throw Failure.mountFailed("copying the app failed: \(ditto.output)")
        }
        return copy
    }

    /// Checks the signature, notarization, Gatekeeper's verdict, bundle id and version.
    func verify(app: URL, announced: AppVersion, current: AppVersion?) throws {
        if let why = Self.codeProblem(at: app, requirement: appRequirement, nested: true) {
            throw Failure.untrustedApp(why)
        }
        if runsGatekeeper {
            let spctl = Self.run("/usr/sbin/spctl", ["--assess", "--type", "execute", app.path])
            guard spctl.status == 0 else { throw Failure.gatekeeperRejected(spctl.output) }
        }
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
        let id = info["CFBundleIdentifier"] as? String ?? "none"
        guard id == Self.bundleID else { throw Failure.wrongBundle(id) }
        let text = info["CFBundleShortVersionString"] as? String ?? "none"
        guard let found = AppVersion(text), found == announced else {
            throw Failure.versionMismatch(expected: announced.description, found: text)
        }
        if let current, !(found > current) { throw Failure.notNewer(found.description) }
    }

    /// Space check, download, check and stage. The installed app is not touched. On
    /// failure or cancellation nothing is left behind; on success the caller must
    /// `swap` or `discard` the result. `avoidMetered` (automatic downloads) refuses
    /// a metered or Low Data Mode connection, even one that appears mid-download.
    ///
    /// The space check needs no allowance for the old copy: it is already on the disk, and
    /// moving it to the Trash on the same disk neither frees nor takes space.
    func prepare(_ release: ReleaseInfo, over target: Target, current: AppVersion?, avoidMetered: Bool = false,
                 progress: @escaping Progress = { _, _ in }) async throws -> Staged {
        if let current, !(release.version > current) { throw Failure.notNewer(release.version.description) }
        try Self.checkTarget(target)
        let installed = target.url
        try checkSpace(imageBytes: release.diskImageSize ?? UpdateLimits.assumedDiskImageBytes, installed: installed)
        let fm = FileManager.default
        let work = downloadFolder.appendingPathComponent("\(Self.workPrefix)\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let dmg = try await download(release, into: work, avoidMetered: avoidMetered, progress: progress)
        try Task.checkCancellation()
        // Stage on the installed copy's own volume, so the exchange is a rename.
        let folder: URL
        do {
            folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: installed, create: true)
        } catch {
            throw Failure.notWritable(installed.deletingLastPathComponent().path)
        }
        do {
            let app = try extractApp(from: dmg, into: folder)
            try Task.checkCancellation()
            try verify(app: app, announced: release.version, current: current)
            return Staged(version: release.version, app: app, folder: folder, target: target, current: current)
        } catch {
            do { try fm.removeItem(at: folder) } catch {
                NSLog("DayScribe: couldn't remove the update's staging folder %@: %@", folder.path, error.localizedDescription)
            }
            throw error
        }
    }

    /// Checks the staged app again: time has passed since `prepare`. This takes a few
    /// seconds (the whole bundle, the speech model included, is hashed, and `spctl`
    /// runs), so it runs off the main actor *before* the final go-ahead, and `swap` after
    /// it does nothing slow. Returns the staged folder's volume and inode, the same before
    /// and after the check, so `swap` can refuse any other folder.
    func reverify(_ staged: Staged) throws -> Verified {
        guard let before = Verified.of(staged.app) else { throw Failure.untrustedApp("the staged copy is missing") }
        try verify(app: staged.app, announced: staged.version, current: staged.current)
        guard Verified.of(staged.app) == before else { throw Failure.untrustedApp("the staged copy changed") }
        return before
    }

    /// Re-verify, then swap, with no gate in between. Only tests use it.
    func commit(_ staged: Staged) throws {
        try swap(staged, verified: try reverify(staged))
    }

    /// Exchanges the staged app with the installed one in a single rename. Quick: the staged
    /// folder must still be the one `reverify` checked (a stat), the target passes the cheap
    /// check (a stat and a plist read), then one system call. Anything else is refused untouched.
    func swap(_ staged: Staged, verified: Verified) throws {
        guard Verified.of(staged.app) == verified else { throw Failure.untrustedApp("the staged copy changed") }
        try Self.checkTarget(staged.target)
        let status = exchange(staged.app.path, staged.installed.path)
        guard status == 0 else {
            // A failed exchange moved nothing: the installed app is where it was.
            if status == ENOTSUP || status == EINVAL {
                throw Failure.swapUnsupported(staged.installed.deletingLastPathComponent().path)
            }
            throw Failure.replaceFailed(String(cString: strerror(status)))
        }
    }

    /// Cleans up after an update:
    /// - after a successful exchange, whatever came out of it (normally the old copy, about
    ///   500 MB with its speech model) goes to the Trash, never deleted, then the emptied
    ///   staging folder is removed. If the Trash refuses, or the item can't be looked up, it
    ///   stays where it is and `.left` says where;
    /// - otherwise nothing was exchanged: the staging folder is ours (`prepare` made it in
    ///   the system's item-replacement directory) and is removed whole. A failure is `.left`.
    @discardableResult
    func discard(_ staged: Staged, committed: Bool) -> Cleanup {
        let fm = FileManager.default
        guard committed else {
            do { try fm.removeItem(at: staged.folder); return .removed } catch {
                NSLog("DayScribe: couldn't remove the update's staging folder %@: %@", staged.folder.path, error.localizedDescription)
                return .left(staged.folder, error.localizedDescription)
            }
        }
        var outcome = Cleanup.removed
        var st = stat()
        if lstat(staged.app.path, &st) == 0 {
            do { outcome = .trashed(try trash(staged.app)) } catch {
                NSLog("DayScribe: the previous copy is still at %@: %@", staged.app.path, error.localizedDescription)
                return .left(staged.app, error.localizedDescription)
            }
        } else if errno != ENOENT {
            // Can't tell whether it is there: keep the path rather than call it clean.
            let why = String(cString: strerror(errno))
            NSLog("DayScribe: the previous copy may still be at %@: %@", staged.app.path, why)
            return .left(staged.app, why)
        }
        rmdir(staged.folder.path)  // only if empty
        return outcome
    }

    /// The prefix of the download folders `prepare` makes in the temporary directory.
    ///
    /// There is deliberately no sweep of leftovers at launch (Trading Clock's QA round 3,
    /// P1: a stored path or a name prefix is never enough proof that a folder is safe to
    /// delete). A cancelled or failed download removes its own folder; only a crash or a
    /// forced quit mid-download can leave one, in the user's temporary folder, which
    /// macOS clears on its own.
    static let workPrefix = "DayScribeUpdate-"

    // MARK: Transfers

    /// The feed and checksum: at most `limit` bytes, or the transfer stops.
    private func fetch(_ url: URL, limit: Int, accept: String? = nil) async throws -> Data {
        guard Self.allowed(url, files: allowsFileURLs) else { throw Failure.download("refused \(url.scheme ?? "?") address") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: UpdateLimits.smallRequestTimeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        let name = url.lastPathComponent
        do {
            let (bytes, response) = try await Self.smallSession.bytes(for: request, delegate: RedirectPolicy())
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                throw Failure.download("\(name): HTTP \(http.statusCode)")
            }
            if response.expectedContentLength > Int64(limit) { throw Failure.tooLarge(name) }
            var out = Data()
            for try await byte in bytes {
                out.append(byte)
                if out.count > limit { throw Failure.tooLarge(name) }
            }
            return out
        } catch let f as Failure {
            throw f
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw Failure.download(error.localizedDescription)
        }
    }

    /// The image, written to `file` by the system as it arrives, at most `limit` bytes.
    private func stream(_ url: URL, to file: URL, limit: Int64, avoidMetered: Bool, progress: @escaping Progress) async throws {
        guard Self.allowed(url, files: allowsFileURLs) else { throw Failure.download("refused \(url.scheme ?? "?") address") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData,
                                 timeoutInterval: UpdateLimits.imageRequestTimeout)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = UpdateLimits.imageRequestTimeout
        c.timeoutIntervalForResource = UpdateLimits.imageResourceTimeout
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.waitsForConnectivity = false
        if avoidMetered {
            c.allowsConstrainedNetworkAccess = false
            c.allowsExpensiveNetworkAccess = false
        }
        try await FileDownload.run(request, configuration: c, to: file, limit: limit, avoidMetered: avoidMetered,
                                   progress: progress)
    }

    static func allowed(_ url: URL?, files: Bool) -> Bool {
        guard let url else { return false }
        switch url.scheme?.lowercased() {
        case "https": return url.host?.isEmpty == false
        case "file": return files
        default: return false
        }
    }

    /// No cookies, no cache, and a ceiling on the whole transfer.
    private static let smallSession: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = UpdateLimits.smallRequestTimeout
        c.timeoutIntervalForResource = UpdateLimits.smallResourceTimeout
        c.httpShouldSetCookies = false
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    /// GitHub's asset links redirect to its download host; any redirect must stay `https`.
    private final class RedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            UpdateInstaller.allowed(request.url, files: false) ? request : nil
        }
    }

    // MARK: Helpers

    /// Nil when the code at `url` is validly signed and meets `requirement`; otherwise why not.
    static func codeProblem(at url: URL, requirement: String, nested: Bool) -> String? {
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else { return message(status) }
        var req: SecRequirement?
        status = SecRequirementCreateWithString(requirement as CFString, [], &req)
        guard status == errSecSuccess, let req else { return "bad requirement: \(message(status))" }
        var flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        if nested { flags.insert(SecCSFlags(rawValue: kSecCSCheckNestedCode)) }
        status = SecStaticCodeCheckValidity(code, flags, req)
        return status == errSecSuccess ? nil : message(status)
    }

    private static func message(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
    }

    static func availableCapacity(at url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        func id(_ u: URL) -> NSObject? { (try? u.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject }
        guard let x = id(a), let y = id(b) else { return false }
        return x.isEqual(y)
    }

    /// The bytes a folder's files take, for the space check before copying the app.
    static func size(of folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        guard let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in e {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            total += Int64(v.totalFileAllocatedSize ?? v.fileSize ?? 0)
        }
        return total
    }

    struct Output { let status: Int32; let output: String }

    static func run(_ tool: String, _ args: [String]) -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return Output(status: -1, output: error.localizedDescription) }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return Output(status: p.terminationStatus, output: text)
    }
}

/// One file streamed to disk by a URLSession download task, so the 430 MB image never
/// sits in memory. Progress is reported as bytes arrive; more than `limit` bytes (or a
/// declared length over it) cancels the transfer, a redirect must stay `https`, and the
/// answer must be HTTP 200. Cancelling the calling task cancels the transfer, and the
/// system removes its partial file.
private final class FileDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destination: URL
    private let limit: Int64
    private let avoidMetered: Bool
    private let progress: UpdateInstaller.Progress
    private let name: String
    private var failure: Error?
    private var continuation: CheckedContinuation<Void, Error>?
    private var reported: Int64 = 0

    private init(destination: URL, limit: Int64, avoidMetered: Bool, name: String, progress: @escaping UpdateInstaller.Progress) {
        self.destination = destination
        self.limit = limit
        self.avoidMetered = avoidMetered
        self.name = name
        self.progress = progress
    }

    static func run(_ request: URLRequest, configuration: URLSessionConfiguration, to destination: URL, limit: Int64,
                    avoidMetered: Bool, progress: @escaping UpdateInstaller.Progress) async throws {
        let d = FileDownload(destination: destination, limit: limit, avoidMetered: avoidMetered,
                             name: request.url?.lastPathComponent ?? "download", progress: progress)
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: configuration, delegate: d, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: request)
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                    d.lock.withLock { d.continuation = c }
                    task.resume()
                }
            } onCancel: {
                task.cancel()
            }
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func fail(_ error: Error) {
        lock.withLock { if failure == nil { failure = error } }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
            fail(UpdateInstaller.Failure.tooLarge(name))
            downloadTask.cancel()
            return
        }
        // About once a megabyte, and always at the end: the window needs no more.
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        let report: Bool = lock.withLock {
            guard totalBytesWritten - reported >= 1 << 20 || totalBytesWritten == total else { return false }
            reported = totalBytesWritten
            return true
        }
        if report { progress(totalBytesWritten, total) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 {
            fail(UpdateInstaller.Failure.download("\(name): HTTP \(http.statusCode)"))
            return
        }
        let size = (try? location.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard Int64(size) <= limit else { fail(UpdateInstaller.Failure.tooLarge(name)); return }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            fail(UpdateInstaller.Failure.download(error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if UpdateInstaller.allowed(request.url, files: false) {
            completionHandler(request)
        } else {
            fail(UpdateInstaller.Failure.download("refused a redirect to \(request.url?.scheme ?? "?")"))
            completionHandler(nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let result: Error? = lock.withLock {
            if let failure { return failure }
            guard let error else { return nil }
            if avoidMetered, let u = error as? URLError, u.networkUnavailableReason != nil {
                return UpdateInstaller.Failure.meteredNetwork
            }
            return UpdateInstaller.Failure.download(error.localizedDescription)
        }
        let c = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { continuation = nil }
            return continuation
        }
        if let result { c?.resume(throwing: result) } else { c?.resume() }
    }
}
