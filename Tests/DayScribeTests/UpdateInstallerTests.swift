import DayScribeCore
import Foundation
import XCTest
@testable import DayScribe

/// The installer's refusals and its swap. The end-to-end tests need a real signed,
/// notarized release image, which isn't in the repository: put `DayScribe.dmg` and
/// `DayScribe.dmg.sha256` from any published release in `tmp/update-fixture/` at the
/// package root to run them. Without it they are skipped.
extension UpdateInstaller {
    /// Prepare, then commit straight away, as an install with an idle gate does.
    func install(_ release: ReleaseInfo, over installed: URL, current: AppVersion?) async throws -> AppVersion {
        let s = try await prepare(release, over: installed, current: current)
        do { try commit(s) } catch { UpdateInstaller.discard(s, committed: false); throw error }
        UpdateInstaller.discard(s, committed: true)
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

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("UpdateInstallerTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        // Undo the read-only test's permissions before removing.
        _ = UpdateInstaller.run("/bin/chmod", ["-R", "u+w", dir.path])
        try? fm.removeItem(at: dir)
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

    /// Everything inside `folder`, as relative paths, so a test can prove nothing changed.
    private func listing(_ folder: URL) -> [String] {
        (fm.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted()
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
        let before = listing(dir)
        let image = dir.appendingPathComponent("never-read.dmg")
        let r = try localRelease(image: image, checksum: image, size: 450_000_000)
        var i = UpdateInstaller()
        i.downloadFolder = dir
        i.freeSpace = { _ in 900_000_000 }   // 0.9 GB free: less than image + app + 1 GB
        let installer = i
        XCTAssertThrowsError(try awaitResult { try await installer.prepare(r, over: installed, current: AppVersion("0.4.0")) }) {
            guard case .notEnoughSpace(let needed, _) = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
            XCTAssertEqual(needed, 450_000_000 + 675_000_000 + UpdateSpace.headroom - 900_000_000)
            XCTAssertTrue($0.localizedDescription.contains("free space"), $0.localizedDescription)
        }
        XCTAssertEqual(listing(dir), before, "nothing downloaded, nothing written, installed app untouched")
        XCTAssertEqual(version(of: installed), "0.4.0")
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
        XCTAssertThrowsError(try UpdateInstaller().verify(app: app, announced: AppVersion("9.9.9")!, current: AppVersion("0.4.0"))) {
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
        let dmg = try awaitResult { try await UpdateInstaller().download(r, into: out) { log.add($0, $1) } }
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
        XCTAssertThrowsError(try awaitResult { try await UpdateInstaller().download(r, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
        XCTAssertEqual(listing(out), [], "the refused image is removed")
    }

    func testAnOversizedFeedChecksumOrImageIsCutOffAndRemoved() throws {
        let feed = dir.appendingPathComponent("latest.json")
        try Data(repeating: 0x20, count: UpdateLimits.feedBytes + 1).write(to: feed)
        XCTAssertThrowsError(try awaitResult { try await UpdateInstaller().fetchRelease(from: feed) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("latest.json"))
        }

        let small = dir.appendingPathComponent("small.dmg")
        try Data("x".utf8).write(to: small)
        let bigSum = dir.appendingPathComponent("big.sha256")
        try Data(repeating: 0x61, count: UpdateLimits.checksumBytes + 1).write(to: bigSum)
        let out = dir.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: out, withIntermediateDirectories: true)
        let r1 = try localRelease(image: small, checksum: bigSum)
        XCTAssertThrowsError(try awaitResult { try await UpdateInstaller().download(r1, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("big.sha256"))
        }

        // An image one byte over the cap (a sparse file), whatever the feed declares.
        let big = dir.appendingPathComponent("big.dmg")
        fm.createFile(atPath: big.path, contents: nil)
        let h = try FileHandle(forWritingTo: big)
        try h.truncate(atOffset: UInt64(UpdateLimits.diskImageBytes + 1)); try h.close()
        let sum = dir.appendingPathComponent("ok.sha256")
        try Data((String(repeating: "0", count: 64) + "  DayScribe.dmg\n").utf8).write(to: sum)
        let r2 = try localRelease(image: big, checksum: sum)
        XCTAssertThrowsError(try awaitResult { try await UpdateInstaller().download(r2, into: out) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .tooLarge("big.dmg"))
        }
        XCTAssertEqual(listing(out), [], "partial image removed")
    }

    func testCancellingMidDownloadRemovesEverything() throws {
        let installed = try makeApp(in: "Applications", version: "0.4.0")
        // Large enough to still be downloading when cancelled.
        let image = dir.appendingPathComponent("slow.dmg")
        fm.createFile(atPath: image.path, contents: nil)
        let h = try FileHandle(forWritingTo: image)
        try h.truncate(atOffset: UInt64(800 << 20)); try h.close()
        let sum = dir.appendingPathComponent("slow.sha256")
        try Data((String(repeating: "0", count: 64) + "  DayScribe.dmg\n").utf8).write(to: sum)
        let r = try localRelease(image: image, checksum: sum, size: 800 << 20)
        let work = dir.appendingPathComponent("tmp", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        var i = UpdateInstaller()
        i.downloadFolder = work
        i.freeSpace = { _ in Int64.max / 4 }
        let installer = i
        let log = ProgressLog()
        let started = expectation(description: "first bytes")
        started.assertForOverFulfill = false
        let task = Task {
            try await installer.prepare(r, over: installed, current: AppVersion("0.4.0")) { received, total in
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
        var i = UpdateInstaller()
        i.appRequirement = "identifier \"\(UpdateInstaller.bundleID)\""
        i.runsGatekeeper = false
        return i
    }

    private func stage(_ newVersion: String, over installed: URL) throws -> UpdateInstaller.Staged {
        let app = try makeApp(in: "staging", version: newVersion)
        return UpdateInstaller.Staged(version: AppVersion(newVersion)!, app: app, folder: app.deletingLastPathComponent(),
                                      installed: installed, current: AppVersion(version(of: installed) ?? ""))
    }

    func testCommitExchangesTheTwoCopiesThenDiscardsTheOld() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        try lenient.commit(s)
        XCTAssertEqual(version(of: installed), "0.5.0")
        XCTAssertEqual(version(of: s.app), "0.4.0", "the old copy sits in staging until the new one is confirmed")
        UpdateInstaller.discard(s, committed: true)
        XCTAssertFalse(fm.fileExists(atPath: s.folder.path))
        XCTAssertEqual(version(of: installed), "0.5.0")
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
            UpdateInstaller.discard(s, committed: false)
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

    func testOldCopyIsKeptWhenTheNewOneIsntConfirmedInPlace() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        var i = lenient
        i.exchange = { _, _ in 0 }  // "succeeds" without moving anything
        try i.commit(s)
        UpdateInstaller.discard(s, committed: true)
        XCTAssertTrue(fm.fileExists(atPath: s.app.path), "staging kept: the installed app isn't the new version")
    }

    func testCommitChecksTheStagedAppAgain() throws {
        let installed = try makeApp(in: "installed", version: "0.4.0")
        let s = try stage("0.5.0", over: installed)
        let plist = s.app.appendingPathComponent("Contents/Info.plist")
        let d = NSMutableDictionary(contentsOf: plist)!
        d["CFBundleShortVersionString"] = "0.5.1"
        d.write(to: plist, atomically: true)
        XCTAssertThrowsError(try lenient.commit(s))
        XCTAssertEqual(version(of: installed), "0.4.0")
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
        let app = try UpdateInstaller().extractApp(from: dmg, into: probe)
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
        let release = try awaitResult { try await UpdateInstaller().fetchRelease(from: feedFile) }
        return (release, real)
    }

    func testInstallsAVerifiedReleaseOverTheOldCopy() throws {
        let (release, real) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = UpdateInstaller()
        let got = try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }
        XCTAssertEqual(got, real)
        XCTAssertEqual(version(of: installed), real.description)
        XCTAssertNil(UpdateInstaller.codeProblem(at: installed, requirement: UpdateInstaller.appRequirement(), nested: true))
        XCTAssertTrue(fm.fileExists(atPath: installed.appendingPathComponent("Contents/Resources/ggml-small.en.bin").path),
                      "the speech model came with it")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName])
    }

    /// The microphone permission follows the designated requirement. A published release
    /// must carry the one every later release will have: this bundle id, Laldinsoft's
    /// Developer ID team, no per-build detail.
    func testTheReleasesDesignatedRequirementIsStable() throws {
        let dmg = fixture.appendingPathComponent("DayScribe.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image") }
        let app = try UpdateInstaller().extractApp(from: dmg, into: dir)
        let dr = UpdateInstaller.run("/usr/bin/codesign", ["-d", "-r-", app.path]).output
        XCTAssertTrue(dr.contains("designated => identifier \"com.laldinsoft.dayscribe\" and anchor apple generic"), dr)
        XCTAssertTrue(dr.contains("certificate leaf[subject.OU] = A8F2K75G7M"), dr)
        XCTAssertFalse(dr.contains("cdhash"), "a cdhash in the requirement would change with every build")
    }

    func testRefusesAWrongChecksumAndKeepsTheOldCopy() throws {
        let (release, _) = try fixtureRelease(checksum: String(repeating: "0", count: 64))
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        let installer = UpdateInstaller()
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .checksumMismatch)
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName],
                       "nothing left beside the installed app")
        XCTAssertEqual(UpdateInstaller.run("/usr/bin/codesign", ["--verify", "--strict", installed.path]).status, 0,
                       "the installed copy is intact")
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
        let installer = UpdateInstaller()
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .untrustedDiskImage = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testRefusesAnAppWhoseModelWasChanged() throws {
        let dmg = fixture.appendingPathComponent("DayScribe.dmg")
        guard fm.fileExists(atPath: dmg.path) else { throw XCTSkip("no release image") }
        let app = try UpdateInstaller().extractApp(from: dmg, into: dir)
        let real = AppVersion(version(of: app) ?? "")!
        XCTAssertNoThrow(try UpdateInstaller().verify(app: app, announced: real, current: AppVersion("0.0.1")))
        let handle = try FileHandle(forWritingTo: app.appendingPathComponent("Contents/Resources/ggml-small.en.bin"))
        try handle.seekToEnd(); try handle.write(contentsOf: Data([0])); try handle.close()
        XCTAssertThrowsError(try UpdateInstaller().verify(app: app, announced: real, current: AppVersion("0.0.1"))) {
            guard case .untrustedApp = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
    }

    func testRefusesAnotherTeamsSignature() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        var otherTeam = UpdateInstaller()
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
        var other = UpdateInstaller()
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
        let installer = UpdateInstaller()
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: AppVersion("0.0.1")) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .versionMismatch(expected: "99.0.0", found: real.description))
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
    }

    func testDoesNothingWhenNotNewer() throws {
        let (release, real) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: real.description)
        let installer = UpdateInstaller()
        XCTAssertThrowsError(try awaitResult { try await installer.install(release, over: installed, current: real) }) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .notNewer(real.description))
        }
    }

    func testRefusesToUnpackWhenTheAppWouldFillTheDisk() throws {
        let (release, _) = try fixtureRelease()
        let installed = try makeApp(in: "Applications", version: "0.0.1")
        var i = UpdateInstaller()
        // Room for the download, then not for the 500 MB app plus the headroom.
        let calls = ProgressLog()
        i.freeSpace = { _ in
            calls.add(0, nil)
            return calls.all.count <= 1 ? Int64.max / 4 : UpdateSpace.headroom + 100_000_000
        }
        let installer = i
        XCTAssertThrowsError(try awaitResult { try await installer.prepare(release, over: installed, current: AppVersion("0.0.1")) }) {
            guard case .notEnoughSpace = $0 as? UpdateInstaller.Failure else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(version(of: installed), "0.0.1")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: installed.deletingLastPathComponent().path), [UpdateInstaller.appName])
    }
}
