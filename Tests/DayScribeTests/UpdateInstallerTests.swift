import DayScribeCore
import Foundation
import XCTest
@testable import DayScribe

/// The installer's refusals, its swap and its clean-up. The end-to-end tests need a real
/// signed, notarized release image, which isn't in the repository: put `DayScribe.dmg` and
/// `DayScribe.dmg.sha256` from any published release in `tmp/update-fixture/` at the
/// package root to run them. Without it they are skipped. Nothing here touches
/// /Applications: every "installed" copy is a bundle in a temporary folder. The Trash is
/// never the user's: every installer here is `testInstaller`, which moves "trashed" items
/// into the test's own `Trash` folder.
extension UpdateInstaller {
    /// Prepare, then commit straight away, as an install with an idle gate does.
    func install(_ release: ReleaseInfo, over installed: URL, current: AppVersion?) async throws -> AppVersion {
        guard let target = Target.capture(installed, version: current) else { throw Failure.notTheRunningCopy }
        let s = try await prepare(release, over: target, current: current)
        do { try commit(s) } catch { discard(s, committed: false); throw error }
        discard(s, committed: true)
        return s.version
    }
}

/// Collects progress callbacks from the download's own queue.
final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Int64, Int64?)] = []
    func add(_ r: Int64, _ t: Int64?) { lock.withLock { values.append((r, t)) } }
    var all: [(Int64, Int64?)] { lock.withLock { values } }
}

final class UpdateInstallerTests: XCTestCase {
    private var dir: URL!
    private let fm = FileManager.default
    /// Stands for the user's Trash.
    private var trashFolder: URL { dir.appendingPathComponent("Trash", isDirectory: true) }

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: trashFolder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Undo the read-only tests' permissions before removing.
        _ = UpdateInstaller.run("/bin/chmod", ["-R", "u+rwx", dir.path])
        try? fm.removeItem(at: dir)
    }

    /// An installer whose Trash is `trashFolder`, and whose downloads go under `dir`.
    private var testInstaller: UpdateInstaller {
        var i = UpdateInstaller()
        let bin = trashFolder
        i.trash = { url in
            let to = bin.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        return i
    }

    /// What is in the stand-in Trash.
    private func trashed() throws -> [URL] {
        try fm.contentsOfDirectory(at: trashFolder, includingPropertiesForKeys: nil)
    }

    // MARK: Helpers

    /// A minimal app bundle, ad-hoc signed, at `dir/<folder>/DayScribe.app`.
    private func makeApp(in folder: String, version: String, id: String = UpdateInstaller.bundleID, sign: Bool = true) throws -> URL {
        let app = dir.appendingPathComponent(folder).appendingPathComponent(UpdateInstaller.appName)
        let macos = app.appendingPathComponent("Contents/MacOS")
        try fm.createDirectory(at: macos, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": id, "CFBundleShortVersionString": version,
                                    "CFBundleExecutable": "DayScribe", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        // Any Mach-O will do as the executable.
        try fm.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macos.appendingPathComponent("DayScribe"))
        if sign {
            let r = UpdateInstaller.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
            XCTAssertEqual(r.status, 0, r.output)
        }
        return app
    }

    private func version(of app: URL) -> String? {
        (NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleShortVersionString"] as? String
    }

    private func setVersion(_ v: String, of app: URL) {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        let d = NSMutableDictionary(contentsOf: plist)!
        d["CFBundleShortVersionString"] = v
        d.write(to: plist, atomically: true)
    }

    /// Everything inside `folder`, as relative paths, so a test can prove nothing changed.
    private func listing(_ folder: URL) -> [String] {
        (fm.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted()
    }

    private func target(_ installed: URL) throws -> UpdateInstaller.Target {
        try XCTUnwrap(UpdateInstaller.Target.capture(installed, version: AppVersion(version(of: installed) ?? "")))
    }

    private func awaitResult<T>(timeout: TimeInterval = 300, _ body: @escaping @Sendable () async throws -> T) throws -> T {
        let done = expectation(description: "async")
        nonisolated(unsafe) var result: Result<T, Error>!
        Task {
            do { result = .success(try await body()) } catch { result = .failure(error) }
            done.fulfill()
        }
        wait(for: [done], timeout: timeout)
        return try result.get()
    }

    private func localRelease(image: URL, checksum: URL, tag: String = "v9.0.0", size: Int64? = nil) throws -> ReleaseInfo {
        let sizeField = size.map { #", "size": \#($0)"# } ?? ""
        let json = """
        {"tag_name": "\(tag)", "assets": [{"name": "DayScribe.dmg", "browser_download_url": "\(image.absoluteString)"\(sizeField)},
         {"name": "DayScribe.dmg.sha256", "browser_download_url": "\(checksum.absoluteString)"}]}
        """
        return try UpdateFeed.parse(Data(json.utf8), allowFileAssets: true)
    }

    private func sha256(_ file: URL) -> String {
        UpdateFeed.parseChecksum(UpdateInstaller.run("/usr/bin/shasum", ["-a", "256", file.path]).output)!
    }

    /// A sparse file of `bytes`, standing for the speech model.
    private func sparse(_ url: URL, bytes: Int64) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: url.path, contents: nil)
        let h = try FileHandle(forWritingTo: url)
        try h.truncate(atOffset: UInt64(bytes)); try h.close()
    }

    // MARK: Before downloading

    func testRefusesWhatIsntAnAppBundle() {
        XCTAssertThrowsError(try UpdateInstaller.checkReplaceable(URL(fileURLWithPath: "/usr/local/bin/DayScribe"))) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notAnAppBundle("/usr/local/bin/DayScribe"))
        }
    }

    func testRefusesATranslocatedCopy() {
        let p = URL(fileURLWithPath: "/private/var/folders/xy/AppTranslocation/1234/d/DayScribe.app")
        XCTAssertThrowsError(try UpdateInstaller.checkReplaceable(p)) { XCTAssertEqual($0 as? UpdateInstaller.Failure, .translocated) }
    }

    func testRefusesAFolderItCantWrite() throws {
        let app = try makeApp(in: "locked", version: "0.4.0")
        XCTAssertNoThrow(try UpdateInstaller.checkReplaceable(app))
        XCTAssertEqual(UpdateInstaller.run("/bin/chmod", ["a-w", app.deletingLastPathComponent().path]).status, 0)
        XCTAssertThrowsError(try UpdateInstaller.checkReplaceable(app)) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notWritable(app.deletingLastPathComponent().path))
        }
    }

    func testRefusesBeforeDownloadingWhenThereIsntRoom() throws {
        let installed = try makeApp(in: "Applications", version: "0.4.0")
        let t = try target(installed)
        let before = listing(dir)
        let image = dir.appendingPathComponent("never-read.dmg")
        let r = try localRelease(image: image, checksum: image, size: 450_000_000)
        var i = testInstaller
        i.downloadFolder = dir
        i.freeSpace = { _ in 900_000_000 }   // 0.9 GB free: less than image + app + 1 GB
        let installer = i
        XCTAssertThrowsError(try awaitResult { try await installer.prepare(r, over: t, current: AppVersion("0.4.0")) }) {
            guard case .notEnoughSpace(let needed, _) = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
            XCTAssertEqual(needed, 450_000_000 + 675_000_000 + UpdateSpace.headroom - 900_000_000)
            XCTAssertTrue($0.localizedDescription.contains("free space"), $0.localizedDescription)
        }
        XCTAssertEqual(listing(dir), before, "nothing downloaded, nothing written, installed app untouched")
    }

    // MARK: Checks

    func testChecksumMustMatch() throws {
        let file = dir.appendingPathComponent("x.dmg")
        try Data("hello\n".utf8).write(to: file)
        let good = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"  // shasum -a 256 of "hello\n"
        XCTAssertNoThrow(try UpdateInstaller.verifyChecksum(of: file, expected: good))
        XCTAssertNoThrow(try UpdateInstaller.verifyChecksum(of: file, expected: good.uppercased()))
        XCTAssertThrowsError(try UpdateInstaller.verifyChecksum(of: file, expected: String(good.reversed()))) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
    }

    func testAdHocSignedAppIsRefused() throws {
        let app = try makeApp(in: "adhoc", version: "9.9.9")
        XCTAssertThrowsError(try testInstaller.verify(app: app, announced: AppVersion("9.9.9")!, current: AppVersion("0.4.0"))) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
    }

    func testUnsignedAppIsRefused() throws {
        let app = try makeApp(in: "unsigned", version: "9.9.9", sign: false)
        XCTAssertNotNil(UpdateInstaller.codeProblem(at: app, requirement: UpdateInstaller.appRequirement(), nested: true))
    }

    func testRequirementsParse() {
        let app = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        for req in [UpdateInstaller.appRequirement(), UpdateInstaller.diskImageRequirement()] {
            let problem = UpdateInstaller.codeProblem(at: app, requirement: req, nested: false) ?? ""
            XCTAssertFalse(problem.hasPrefix("bad requirement"), problem)
        }
        XCTAssertNotNil(UpdateInstaller.codeProblem(at: app, requirement: UpdateInstaller.appRequirement(), nested: false))
    }

    func testTheIdentityIsDayScribes() {
        XCTAssertEqual(UpdateInstaller.bundleID, "com.laldinsoft.dayscribe")
        XCTAssertEqual(UpdateInstaller.appName, "DayScribe.app")
        XCTAssertEqual(UpdateInstaller.teamID, "A8F2K75G7M")
        let plist = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Resources/Info.plist")
        let info = NSDictionary(contentsOf: plist) as? [String: Any]
        XCTAssertEqual(info?["CFBundleIdentifier"] as? String, UpdateInstaller.bundleID, "the updater checks the id the app ships with")
    }

    // MARK: Streaming the image

    func testTheImageIsStreamedToDiskWithProgressAndChecked() throws {
        let image = dir.appendingPathComponent("source.dmg")
        try Data(repeating: 0x5A, count: 3 << 20).write(to: image)
        let sum = dir.appendingPathComponent("source.sha256")
        try Data("\(sha256(image))  DayScribe.dmg\n".utf8).write(to: sum)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let r = try localRelease(image: image, checksum: sum)
        let log = ProgressLog()
        let dmg = try awaitResult { [i = testInstaller] in try await i.download(r, into: out) { log.add($0, $1) } }
        XCTAssertEqual(dmg.lastPathComponent, "DayScribe.dmg")
        XCTAssertEqual(try Data(contentsOf: dmg), try Data(contentsOf: image))
        XCTAssertEqual(log.all.last?.0, 3 << 20, "progress reaches the full size")
    }

    func testAWrongChecksumRemovesTheDownload() throws {
        let image = dir.appendingPathComponent("source.dmg")
        try Data(repeating: 0x5A, count: 1 << 20).write(to: image)
        let sum = dir.appendingPathComponent("source.sha256")
        try Data((String(repeating: "0", count: 64) + "  DayScribe.dmg\n").utf8).write(to: sum)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let r = try localRelease(image: image, checksum: sum)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.download(r, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
        XCTAssertEqual(listing(out), [], "the refused image is removed")
    }

    func testAnOversizedFeedChecksumOrImageIsCutOffAndRemoved() throws {
        let feed = dir.appendingPathComponent("latest.json")
        try Data(repeating: 0x20, count: UpdateLimits.feedBytes + 1).write(to: feed)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.fetchRelease(from: feed) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("latest.json"))
        }

        let small = dir.appendingPathComponent("small.dmg")
        try Data("x".utf8).write(to: small)
        let bigSum = dir.appendingPathComponent("big.sha256")
        try Data(repeating: 0x61, count: UpdateLimits.checksumBytes + 1).write(to: bigSum)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let r1 = try localRelease(image: small, checksum: bigSum)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.download(r1, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("big.sha256"))
        }

        // An image one byte over the cap, whatever the feed declares.
        let big = dir.appendingPathComponent("big.dmg")
        try sparse(big, bytes: UpdateLimits.diskImageBytes + 1)
        let sum = dir.appendingPathComponent("ok.sha256")
        try Data((String(repeating: "0", count: 64) + "  DayScribe.dmg\n").utf8).write(to: sum)
        let r2 = try localRelease(image: big, checksum: sum)
        XCTAssertThrowsError(try awaitResult { [i = testInstaller] in try await i.download(r2, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("big.dmg"))
        }
        XCTAssertEqual(listing(out), [], "partial image removed")
    }

    func testCancellingMidDownloadRemovesEverything() throws {
        let installed = try makeApp(in: "Applications", version: "0.4.0")
        let t = try target(installed)
        let image = dir.appendingPathComponent("slow.dmg")
        try sparse(image, bytes: 800 << 20)
        let sum = dir.appendingPathComponent("slow.sha256")
        try Data((String(repeating: "0", count: 64) + "  DayScribe.dmg\n").utf8).write(to: sum)
        let r = try localRelease(image: image, checksum: sum, size: 800 << 20)
        let work = dir.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        var i = testInstaller
        i.downloadFolder = work
        i.freeSpace = { _ in Int64.max / 4 }
        let installer = i
        let log = ProgressLog()
        let started = expectation(description: "first bytes")
        started.assertForOverFulfill = false
        let task = Task {
            try await installer.prepare(r, over: t, current: AppVersion("0.4.0")) { received, total in
                log.add(received, total)
                if received > 0 { started.fulfill() }
            }
        }
        wait(for: [started], timeout: 60)
        task.cancel()
        let done = expectation(description: "ended")
        nonisolated(unsafe) var outcome: Error?
        Task { do { _ = try await task.value } catch { outcome = error }; done.fulfill() }
        wait(for: [done], timeout: 60)
        XCTAssertTrue(outcome is CancellationError, "\(String(describing: outcome))")
        XCTAssertEqual(listing(work), [], "the download folder and its partial image are gone")
        XCTAssertEqual(version(of: installed), "0.4.0")
        XCTAssertLessThan(log.all.last?.0 ?? 0, 800 << 20, "stopped before the end")
    }

    func testOnlyHTTPSAndAllowedFileAddresses() {
        XCTAssertTrue(UpdateInstaller.allowed(URL(string: "https://github.com/x")!, files: false))
        XCTAssertFalse(UpdateInstaller.allowed(URL(string: "http://github.com/x")!, files: true))
        XCTAssertFalse(UpdateInstaller.allowed(URL(string: "file:///tmp/x")!, files: false))
        XCTAssertTrue(UpdateInstaller.allowed(URL(string: "file:///tmp/x")!, files: true))
        XCTAssertFalse(UpdateInstaller.allowed(URL(string: "https:///nohost")!, files: false))
        XCTAssertFalse(UpdateInstaller.allowed(nil, files: true))
    }

    // MARK: Swap

    /// An installer that accepts the ad-hoc test bundles, so commit's own re-check passes.
    private var lenient: UpdateInstaller {
        var i = testInstaller
        i.appRequirement = "identifier \"\(UpdateInstaller.bundleID)\""
        i.runsGatekeeper = false
        return i
    }

    private func stage(_ newVersion: String, over installed: URL, folder: String = "staging") throws -> UpdateInstaller.Staged {
        let app = try makeApp(in: folder, version: newVersion)
        let t = try target(installed)
        return UpdateInstaller.Staged(version: AppVersion(newVersion)!, app: app, folder: app.deletingLastPathComponent(),
                                      target: t, current: t.version)
    }

    // MARK: Only the running copy is replaced

    /// While 0.5.0 waits, the running 0.4.0 is moved aside and another bundle (a newer
    /// DayScribe, or another app) is put at its path. The update refuses, both bundles stay
    /// exactly as they are, and nothing is deleted.
    func testAReplacedCopyAtThePathIsRefusedAndKept() throws {
        for newer in [true, false] {
            let installed = try makeApp(in: "old-\(newer)", version: "0.4.0")
            let s = try stage("0.5.0", over: installed, folder: "staging-\(newer)")
            let fresh = try makeApp(in: "fresh-\(newer)", version: "0.6.0", id: newer ? UpdateInstaller.bundleID : "qa.other")
            let moved = dir.appendingPathComponent("moved-\(newer).app")
            try fm.moveItem(at: installed, to: moved)
            try fm.moveItem(at: fresh, to: installed)
            let before = listing(installed), movedBefore = listing(moved)
            XCTAssertThrowsError(try lenient.commit(s)) {
                XCTAssertEqual($0 as? UpdateInstaller.Failure, newer ? .newerInPlace("0.6.0") : .targetChanged(installed.path))
            }
            XCTAssertEqual(testInstaller.discard(s, committed: false), .removed)
            XCTAssertEqual(listing(installed), before, "the bundle now at the path is untouched")
            XCTAssertEqual(version(of: installed), "0.6.0")
            XCTAssertEqual(listing(moved), movedBefore, "the moved original is untouched")
            XCTAssertFalse(fm.fileExists(atPath: s.folder.path), "only our own staging was removed")
        }
    }

    func testAMovedCopyIsRefused() throws {
        let installed = try makeApp(in: "moved", version: "0.4.0")
        let s = try stage("0.5.0", over: installed, folder: "staging-moved")
        try fm.moveItem(at: installed, to: dir.appendingPathComponent("elsewhere.app"))
        XCTAssertThrowsError(try lenient.commit(s)) { XCTAssertEqual($0 as? UpdateInstaller.Failure, .targetChanged(installed.path)) }
        XCTAssertFalse(fm.fileExists(atPath: installed.path), "nothing was put there either")
    }

    func testCaptureNeedsOurIDAndTheRunningVersion() throws {
        let app = try makeApp(in: "capture", version: "0.4.0")
        XCTAssertNotNil(UpdateInstaller.Target.capture(app, version: AppVersion("0.4.0")))
        XCTAssertNotNil(UpdateInstaller.Target.capture(app, version: AppVersion("0.4")), "the same version, written short")
        XCTAssertNil(UpdateInstaller.Target.capture(app, version: AppVersion("0.3.0")), "not the version running")
        XCTAssertNil(UpdateInstaller.Target.capture(app, version: nil))
        let other = try makeApp(in: "other", version: "0.4.0", id: "qa.other")
        XCTAssertNil(UpdateInstaller.Target.capture(other, version: AppVersion("0.4.0")), "another app")
        XCTAssertNil(UpdateInstaller.Target.capture(dir.appendingPathComponent("none.app"), version: AppVersion("0.4.0")))
    }

    func testTheRunningCopyIsOnlyTakenWhenItMatchesTheProcess() {
        // The test runner is no app bundle with our id, so there is no target, and a backend
        // without one refuses before downloading.
        XCTAssertNil(UpdateInstaller.Target.running())
        XCTAssertThrowsError(try UpdateInstaller.checkTarget(nil)) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notTheRunningCopy)
        }
    }

    // MARK: The old copy goes to the Trash

    func testCommitExchangesTheTwoCopiesThenTrashesTheOld() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        try lenient.commit(s)
        XCTAssertEqual(version(of: installed), "0.5.0")
        XCTAssertEqual(version(of: s.app), "0.4.0", "the old copy came out into staging")
        guard case .trashed = lenient.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path))
        XCTAssertEqual(try trashed().map { version(of: $0) }, ["0.4.0"])
        XCTAssertEqual(version(of: installed), "0.5.0")
    }

    /// A file made unreadable before launch and another added after it: the cheap check
    /// doesn't look at contents, so the exchange goes ahead, but the changed old copy goes to
    /// the Trash whole, the added file included. Nothing is deleted.
    func testAChangedOldCopyGoesToTheTrashWhole() throws {
        let old = try makeApp(in: "old", version: "0.4.0")
        let unreadable = old.appendingPathComponent("Contents/unreadable")
        try Data([1]).write(to: unreadable)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: unreadable.path)
        let s = try stage("0.5.0", over: old)
        try Data([2]).write(to: old.appendingPathComponent("Contents/changed"))
        try lenient.commit(s)
        XCTAssertEqual(version(of: old), "0.5.0")
        guard case .trashed(let where_?) = lenient.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertEqual(version(of: where_), "0.4.0")
        XCTAssertTrue(fm.fileExists(atPath: where_.appendingPathComponent("Contents/changed").path), "the change survives, in the Trash")
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path), "the emptied staging folder is gone")
    }

    func testWhenTheTrashRefusesTheOldCopyStaysAndSaysWhere() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        var i = lenient
        struct NoTrash: Error {}
        i.trash = { _ in throw NoTrash() }
        try i.commit(s)
        guard case .left(let url, _) = i.discard(s, committed: true) else { return XCTFail("said it was clean") }
        XCTAssertEqual(url, s.app)
        XCTAssertEqual(version(of: s.app), "0.4.0", "still there")
    }

    /// After the exchange the staging folder can't be searched, so there's no telling
    /// whether the old copy is in it. It is reported as left, at its path, and the Trash
    /// isn't tried; once access is back it is there, intact.
    func testAnOldCopyThatCantBeLookedUpIsReportedAsLeft() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed, folder: "staging-unsearchable")
        try lenient.commit(s)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: s.folder.path)
        let result = lenient.discard(s, committed: true)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: s.folder.path)
        guard case .left(let url, _) = result else { return XCTFail("called clean: \(result)") }
        XCTAssertEqual(url, s.app)
        XCTAssertEqual(version(of: s.app), "0.4.0", "the old copy is there")
        XCTAssertEqual(try trashed(), [])
        XCTAssertTrue(Updater.mayExist(s.app.path))
    }

    /// Staging that never went in is our own private folder and goes whole, whatever is in
    /// it. A removal that fails says so.
    func testStagingThatNeverWentInIsRemovedWholeOrReported() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed, folder: "staging-odd")
        try Data([1]).write(to: s.folder.appendingPathComponent("extra"))
        XCTAssertEqual(testInstaller.discard(s, committed: false), .removed)
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path))

        let t = try stage("0.5.0", over: installed, folder: "staging-locked")
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: t.folder.path)
        guard case .left(let url, _) = testInstaller.discard(t, committed: false) else { return XCTFail("said it was removed") }
        XCTAssertEqual(url, t.folder)
        XCTAssertTrue(fm.fileExists(atPath: t.folder.path))
        XCTAssertEqual(version(of: installed), "0.4.0", "never the installed app")
    }

    /// If another bundle takes the target's place between the last check and the exchange,
    /// whatever comes out of the exchange goes to the Trash: it is never deleted.
    func testWhatComesOutOfTheExchangeGoesToTheTrash() throws {
        let installed = try makeApp(in: "race", version: "0.4.0")
        let s = try stage("0.5.0", over: installed, folder: "staging-race")
        let intruder = try makeApp(in: "intruder", version: "0.4.0", id: "qa.other")
        var i = lenient
        let path = installed.path, intruderPath = intruder.path, aside = dir.appendingPathComponent("aside.app").path
        i.exchange = { a, b in
            _ = rename(path, aside)
            _ = rename(intruderPath, path)
            return renamex_np(a, b, UInt32(RENAME_SWAP)) == 0 ? 0 : errno
        }
        try i.commit(s)
        XCTAssertEqual(version(of: installed), "0.5.0")
        guard case .trashed(let where_?) = i.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertEqual((NSDictionary(contentsOf: where_.appendingPathComponent("Contents/Info.plist")) as? [String: Any])?["CFBundleIdentifier"] as? String,
                       "qa.other", "the displaced bundle is in the Trash, not deleted")
        XCTAssertEqual(version(of: dir.appendingPathComponent("aside.app")), "0.4.0", "the original, moved aside, is untouched")
    }

    /// The exchange takes only the staged folder that was verified. The same folder goes
    /// in; a different folder at the staging path, or none, is refused before the exchange,
    /// which is never called.
    func testTheExchangeTakesOnlyTheFolderThatWasVerified() throws {
        final class Calls: @unchecked Sendable { var count = 0 }
        for different in [false, true] {
            let installed = try makeApp(in: "installed-\(different)", version: "0.4.0")
            let s = try stage("0.5.0", over: installed, folder: "staging-\(different)")
            var i = lenient
            let calls = Calls()
            i.exchange = { _, _ in calls.count += 1; return ENOTSUP }  // records, moves nothing
            let verified = try i.reverify(s)
            if different {
                try fm.moveItem(at: s.app, to: s.folder.appendingPathComponent("verified-aside.app"))
                try fm.createDirectory(at: s.app, withIntermediateDirectories: false)
            }
            XCTAssertThrowsError(try i.swap(s, verified: verified)) {
                XCTAssertEqual($0 as? UpdateInstaller.Failure,
                               different ? .untrustedApp("the staged copy changed") : .swapUnsupported(installed.deletingLastPathComponent().path))
            }
            XCTAssertEqual(calls.count, different ? 0 : 1)
            XCTAssertEqual(version(of: installed), "0.4.0")
        }
        let installed = try makeApp(in: "installed-gone", version: "0.4.0")
        let s = try stage("0.5.0", over: installed, folder: "staging-gone")
        let verified = try lenient.reverify(s)
        try fm.removeItem(at: s.app)
        XCTAssertThrowsError(try lenient.swap(s, verified: verified))
    }

    func testAVolumeWithoutAtomicSwapIsRefusedAndNothingMoves() throws {
        for code in [ENOTSUP, EINVAL] {
            let installed = try makeApp(in: "installed-\(code)", version: "0.4.0")
            let s = try stage("0.5.0", over: installed)
            var i = lenient
            i.exchange = { _, _ in code }
            XCTAssertThrowsError(try i.commit(s)) {
                XCTAssertEqual($0 as? UpdateInstaller.Failure, .swapUnsupported(installed.deletingLastPathComponent().path))
            }
            XCTAssertEqual(version(of: installed), "0.4.0")
            XCTAssertEqual(i.discard(s, committed: false), .removed)
            XCTAssertEqual(version(of: installed), "0.4.0", "discarding staging never touches the installed app")
            XCTAssertFalse(fm.fileExists(atPath: s.folder.path))
        }
    }

    func testAFailedSwapLeavesTheInstalledCopy() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        var i = lenient
        i.exchange = { _, _ in EACCES }
        XCTAssertThrowsError(try i.commit(s)) {
            guard case .replaceFailed = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.4.0")
    }

    /// An exchange that "succeeds" without moving anything: what is in staging goes to the
    /// Trash (here the new copy), and the installed app is untouched. Nothing is deleted.
    func testAnExchangeThatMovedNothingStillDeletesNothing() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        var i = lenient
        i.exchange = { _, _ in 0 }
        try i.commit(s)
        guard case .trashed = i.discard(s, committed: true) else { return XCTFail("not trashed") }
        XCTAssertEqual(version(of: installed), "0.4.0")
        XCTAssertEqual(try trashed().map { version(of: $0) }, ["0.5.0"])
    }

    func testCommitChecksTheStagedAppAgain() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        setVersion("0.5.1", of: s.app)
        XCTAssertThrowsError(try lenient.commit(s))
        XCTAssertEqual(version(of: installed), "0.4.0")
    }

    // MARK: A large bundle

    /// DayScribe's real size: both copies carry a 500 MiB speech model. The steps that run on
    /// the main actor between the final go-ahead and the relaunch (the swap's stats and plist
    /// read, the exchange) don't read the bundle, so they stay quick; the old copy goes to the
    /// Trash on the same disk as a move, which frees and takes no space.
    func testALargeBundleSwapsQuicklyAndItsOldCopyGoesToTheTrashWhole() throws {
        let installed = try makeApp(in: "large-installed", version: "0.4.0")
        try sparse(installed.appendingPathComponent("Contents/Resources/ggml-small.en.bin"), bytes: 500 << 20)
        let s = try stage("0.5.0", over: installed, folder: "large-staging")
        try sparse(s.app.appendingPathComponent("Contents/Resources/ggml-small.en.bin"), bytes: 500 << 20)
        _ = UpdateInstaller.run("/usr/bin/codesign", ["--force", "--sign", "-", s.app.path])
        let i = lenient
        let verified = try i.reverify(s)   // the slow part, which the app runs off the main actor
        let start = Date()
        try i.swap(s, verified: verified)
        let swapTime = Date().timeIntervalSince(start)
        print(String(format: "Large bundle: swap took %.2f ms", swapTime * 1000))
        XCTAssertLessThan(swapTime, 0.05, "the swap reads no bundle: \(swapTime) s")
        let free = UpdateInstaller.availableCapacity(at: dir)
        guard case .trashed(let where_?) = i.discard(s, committed: true) else { return XCTFail("not trashed") }
        let after = UpdateInstaller.availableCapacity(at: dir)
        XCTAssertEqual(version(of: installed), "0.5.0")
        XCTAssertEqual(version(of: where_), "0.4.0")
        let size = try where_.appendingPathComponent("Contents/Resources/ggml-small.en.bin").resourceValues(forKeys: [.fileSizeKey]).fileSize
        XCTAssertEqual(size, 500 << 20, "the old model is in the Trash, whole")
        if let free, let after {
            XCTAssertLessThan(abs(after - free), 100 << 20, "moving to the Trash neither freed nor took the 500 MB")
        }
    }

    // MARK: Relaunch

    func testRelauncherWaitsForTheOldProcessThenOpens() throws {
        let old = Process()
        old.executableURL = URL(fileURLWithPath: "/bin/sleep")
        old.arguments = ["1.5"]
        try old.run()
        let marker = dir.appendingPathComponent("DayScribe \"quoted\" $HOME.app")
        let relauncher = try Updater.startRelauncher(waitingFor: old.processIdentifier, open: marker, opener: "/usr/bin/touch")
        Thread.sleep(forTimeInterval: 0.6)
        XCTAssertTrue(old.isRunning)
        XCTAssertFalse(fm.fileExists(atPath: marker.path), "opened before the old copy quit")
        relauncher.waitUntilExit()
        XCTAssertFalse(old.isRunning)
        XCTAssertTrue(fm.fileExists(atPath: marker.path), "the path reaches the opener unchanged")
    }

    // MARK: End to end, with a real release image

    private var fixture: URL {
        // Tests/DayScribeTests/<this file> → package root.
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tmp/update-fixture", isDirectory: true)
    }

    /// The fixture's app version, read by extracting it once, and a local feed for it.
    private func fixtureRelease(tag: String? = nil, checksum: String? = nil, image: URL? = nil) throws -> (ReleaseInfo, AppVersion) {
        let dmg = fixture.appendingPathComponent("DayScribe.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image in \(fixture.path)") }
        let probe = dir.appendingPathComponent("probe", isDirectory: true)
        try fm.createDirectory(at: probe, withIntermediateDirectories: true)
        let app = try testInstaller.extractApp(from: dmg, into: probe)
        let real = AppVersion(version(of: app) ?? "")!
        try fm.removeItem(at: probe)

        let feedDir = dir.appendingPathComponent("feed", isDirectory: true)
        try fm.createDirectory(at: feedDir, withIntermediateDirectories: true)
        let sum = feedDir.appendingPathComponent("DayScribe.dmg.sha256")
        if let checksum { try Data("\(checksum)  DayScribe.dmg\n".utf8).write(to: sum) } else {
            try fm.copyItem(at: fixture.appendingPathComponent("DayScribe.dmg.sha256"), to: sum)
        }
        let t = tag ?? "v\(real)"
        let size = (try? (image ?? dmg).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let json = """
        {"tag_name": "\(t)", "draft": false, "prerelease": false, "html_url": "https://example.invalid/\(t)",
         "assets": [{"name": "DayScribe.dmg", "size": \(size), "browser_download_url": "\((image ?? dmg).absoluteString)"},
                    {"name": "DayScribe.dmg.sha256", "browser_download_url": "\(sum.absoluteString)"}]}
        """
        let feedFile = feedDir.appendingPathComponent("latest.json")
        try Data(json.utf8).write(to: feedFile)
        let release = try awaitResult { [i = testInstaller] in try await i.fetchRelease(from: feedFile) }
        return (release, real)
    }

    /// The real case: the published 0.3.0 app (502 MB, its model included) replaces a copy
    /// as large as itself, and that old copy goes to the Trash whole.
    func testInstallsAVerifiedReleaseOverALargeOldCopyAndTrashesIt() throws {
        let (release, real) = try fixtureRelease()
        let folder = dir.appendingPathComponent("Applications", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let installed = folder.appendingPathComponent(UpdateInstaller.appName)
        let probe = dir.appendingPathComponent("old", isDirectory: true)
        try fm.createDirectory(at: probe, withIntermediateDirectories: true)
        try fm.moveItem(at: try testInstaller.extractApp(from: fixture.appendingPathComponent("DayScribe.dmg"), into: probe), to: installed)
        setVersion("0.0.1", of: installed)  // the "running" older copy, as large as a release
        let oldSize = UpdateInstaller.size(of: installed)
        print("Released app on disk: \(oldSize) bytes")
        XCTAssertGreaterThan(oldSize, 400_000_000)
        let installer = testInstaller
        let got = try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }
        XCTAssertEqual(got, real)
        XCTAssertEqual(version(of: installed), real.description)
        XCTAssertNil(UpdateInstaller.codeProblem(at: installed, requirement: UpdateInstaller.appRequirement(), nested: true))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: folder.path), [UpdateInstaller.appName], "nothing left beside it")
        let inTrash = try trashed()
        XCTAssertEqual(inTrash.map { version(of: $0) }, ["0.0.1"], "the old copy is in the Trash")
        XCTAssertEqual(inTrash.first.map(UpdateInstaller.size(of:)), oldSize, "whole")
    }

    /// The microphone permission follows the designated requirement. A published release
    /// must carry the one every later release will have: this bundle id, Laldinsoft's
    /// Developer ID team, no per-build detail.
    func testTheReleasesDesignatedRequirementIsStable() throws {
        let dmg = fixture.appendingPathComponent("DayScribe.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image") }
        let app = try testInstaller.extractApp(from: dmg, into: dir)
        let dr = UpdateInstaller.run("/usr/bin/codesign", ["-d", "-r-", app.path]).output
        XCTAssertTrue(dr.contains("designated => identifier \"com.laldinsoft.dayscribe\" and anchor apple generic"), dr)
        XCTAssertTrue(dr.contains("certificate leaf[subject.OU] = A8F2K75G7M"), dr)
        XCTAssertFalse(dr.contains("cdhash"), "a cdhash in the requirement would change with every build")
    }

    func testRefusesAWrongChecksumAndKeepsTheOldCopy() throws {
        let (release, _) = try fixtureRelease(checksum: String(repeating: "0", count: 64))
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName],
                       "nothing left beside the installed app")
        XCTAssertEqual(UpdateInstaller.run("/usr/bin/codesign", ["--verify", "--strict", installed.path]).status, 0,
                       "the installed copy is intact")
        XCTAssertEqual(try trashed(), [])
    }

    func testRefusesATamperedImageEvenWithAMatchingChecksum() throws {
        let original = fixture.appendingPathComponent("DayScribe.dmg")
        guard fm.fileExists(atPath: original.path) else { throw XCTSkip("no release image") }
        var bytes = try Data(contentsOf: original)
        bytes[bytes.count / 2] ^= 0xFF
        let tampered = dir.appendingPathComponent("tampered.dmg")
        try bytes.write(to: tampered)
        bytes = Data()
        let (release, _) = try fixtureRelease(checksum: sha256(tampered), image: tampered)
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedDiskImage = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesAnAppWhoseModelWasChanged() throws {
        let dmg = fixture.appendingPathComponent("DayScribe.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image") }
        let app = try testInstaller.extractApp(from: dmg, into: dir)
        let real = AppVersion(version(of: app) ?? "")!
        XCTAssertNoThrow(try testInstaller.verify(app: app, announced: real, current: AppVersion("0.0.1")))
        let handle = try FileHandle(forWritingTo: app.appendingPathComponent("Contents/Resources/ggml-small.en.bin"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        XCTAssertThrowsError(try testInstaller.verify(app: app, announced: real, current: AppVersion("0.0.1"))) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
    }

    func testRefusesAnotherTeamsSignature() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        var otherTeam = testInstaller
        otherTeam.appRequirement = UpdateInstaller.appRequirement(team: "ZZZZZZZZZZ")
        let installer = otherTeam
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesAnotherBundleID() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        var other = testInstaller
        other.appRequirement = UpdateInstaller.appRequirement(bundleID: "com.laldinsoft.trading-clock")
        let installer = other
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesWhenTheAppIsntTheAnnouncedVersion() throws {
        let (release, real) = try fixtureRelease(tag: "v99.0.0")
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .versionMismatch(expected: "99.0.0", found: real.description))
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testDoesNothingWhenNotNewer() throws {
        let (release, real) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: real.description)
        let installer = testInstaller
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: real) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notNewer(real.description))
        }
    }

    func testRefusesToUnpackWhenTheAppWouldFillTheDisk() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let t = try target(installed)
        var i = testInstaller
        // Room for the download, then not for the 500 MB app plus the headroom.
        let calls = ProgressLog()
        i.freeSpace = { _ in
            calls.add(0, nil)
            return calls.all.count <= 1 ? Int64.max / 4 : UpdateSpace.headroom + 100_000_000
        }
        let installer = i
        XCTAssertThrowsError(try awaitResult { try await installer.prepare(release, over: t, current: AppVersion("0.0.1")) }) {
            guard case .notEnoughSpace = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName])
    }
}
