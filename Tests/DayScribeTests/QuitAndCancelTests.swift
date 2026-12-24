import Darwin
import DayScribeCore
import Foundation
import XCTest
@testable import DayScribe

/// QA's round-3 reproductions (`qa/work/2026-12-24-dayscribe-updater/QA.swift`), as tests:
/// quitting or cancelling at the worst moment never swaps, never relaunches, and leaves the
/// old copy where it is. Real bundles and the real installer's swap and clean-up, with a
/// stand-in Trash and pause points where the app would wait for slow work.
@MainActor
final class Pause {
    var held = false
    private(set) var waiter: CheckedContinuation<Void, Never>?
    func park() async {
        if held { await withCheckedContinuation { waiter = $0 } }
    }
    func resume() { held = false; let w = waiter; waiter = nil; w?.resume() }
    func reached(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<5000 where waiter == nil { await Task.yield() }
        XCTAssertNotNil(waiter, "pause not reached", file: file, line: line)
    }
}

@MainActor
final class FileBackend: UpdateBackend {
    var feed = FakeBackend.release("0.5.0")
    var fetches = 0, downloads = 0, swaps = 0, relaunches = 0
    let fetch = Pause(), checking = Pause(), final = Pause(), removal = Pause(), trash = Pause()
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("QuitAndCancel-\(UUID().uuidString)")
    var running: URL { base.appendingPathComponent("running/DayScribe.app") }
    var bin: URL { base.appendingPathComponent("Trash", isDirectory: true) }

    var installer: UpdateInstaller {
        var i = UpdateInstaller()
        let bin = self.bin
        i.trash = { u in
            let to = bin.appendingPathComponent(UUID().uuidString + ".app")
            try FileManager.default.moveItem(at: u, to: to)
            return to
        }
        i.appRequirement = "identifier \"\(UpdateInstaller.bundleID)\""
        i.runsGatekeeper = false
        return i
    }

    init() throws {
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try Self.bundle(running, "0.4.0")
    }

    static func bundle(_ app: URL, _ version: String) throws {
        let macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleExecutable": "DayScribe", "CFBundlePackageType": "APPL",
                                    "CFBundleIdentifier": UpdateInstaller.bundleID, "CFBundleShortVersionString": version]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: macos.appendingPathComponent("DayScribe"))
        let r = UpdateInstaller.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path])
        XCTAssertEqual(r.status, 0, r.output)
    }

    /// The version at the running copy's path, and everything in the stand-in Trash.
    var runningVersion: AppVersion? { UpdateInstaller.Found.at(running)?.version }
    var trashed: [AppVersion?] {
        ((try? FileManager.default.contentsOfDirectory(at: bin, includingPropertiesForKeys: nil)) ?? [])
            .map { UpdateInstaller.Found.at($0)?.version }
    }

    func fetchRelease() async throws -> ReleaseInfo {
        fetches += 1
        await fetch.park()
        return feed
    }

    func prepare(_ r: ReleaseInfo, current: AppVersion?, avoidMetered: Bool,
                 progress: @escaping UpdateInstaller.Progress) async throws -> UpdateInstaller.Staged {
        downloads += 1
        let target = try XCTUnwrap(UpdateInstaller.Target.capture(running, version: current))
        let folder = base.appendingPathComponent("stage-\(downloads)")
        let app = folder.appendingPathComponent(UpdateInstaller.appName)
        try Self.bundle(app, r.version.description)
        progress(r.diskImageSize!, r.diskImageSize)
        try Task.checkCancellation()
        // "Checking": the last look at cancellation is behind it, as in the real `prepare`.
        await checking.park()
        try installer.verify(app: app, announced: r.version, current: current)
        return UpdateInstaller.Staged(version: r.version, app: app, folder: folder, target: target, current: current)
    }

    func reverify(_ s: UpdateInstaller.Staged) async throws -> UpdateInstaller.Verified {
        let v = try installer.reverify(s)
        await final.park()
        return v
    }

    func swap(_ s: UpdateInstaller.Staged, verified: UpdateInstaller.Verified) throws {
        try installer.swap(s, verified: verified)
        swaps += 1
    }

    func discard(_ s: UpdateInstaller.Staged, committed: Bool) async -> UpdateInstaller.Cleanup {
        await (committed ? trash : removal).park()
        return installer.discard(s, committed: committed)
    }

    func checkReplaceable() throws {}
    func relaunch() throws { relaunches += 1 }
}

@MainActor
final class QuitAndCancelTests: XCTestCase {
    private var b: FileBackend!
    private let gate = FakeGate(), prompts = FakePrompts(), network = FakeNetwork()
    private let suite = "com.laldinsoft.dayscribe.tests.quit." + UUID().uuidString
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private var automatic = true
    private var u: Updater!

    override func setUp() async throws {
        b = try FileBackend()
        u = Updater(backend: b, prompts: prompts, gate: gate, network: network, current: AppVersion("0.4.0"),
                    defaults: UserDefaults(suiteName: suite)!,
                    autoCheck: { [unowned self] in automatic }, autoInstall: { [unowned self] in automatic })
        u.now = { [unowned self] in clock }
    }

    override func tearDown() async throws {
        UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: b.base)
    }

    private func assertNothingInstalled(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(b.swaps, 0, "no swap", file: file, line: line)
        XCTAssertEqual(b.relaunches, 0, "no relaunch", file: file, line: line)
        XCTAssertEqual(b.runningVersion, AppVersion("0.4.0"), "the old copy is where it was", file: file, line: line)
        XCTAssertNil(u.installed, file: file, line: line)
    }

    /// QA P2: Cancel (or closing the progress window, which calls the same) while the window
    /// says "Checking", after the download's last look at cancellation. The late success is
    /// thrown away: nothing staged, no approval, no swap, and its files are removed.
    func testCancelWhileCheckingInstallsNothing() async {
        automatic = false
        b.checking.held = true
        let click = Task { await self.u.check(userInitiated: true) }
        await b.checking.reached()
        XCTAssertTrue(u.showsProgress)
        u.cancelDownload()
        b.checking.resume()
        await click.value
        assertNothingInstalled()
        XCTAssertNil(u.staged)
        XCTAssertNil(u.approval)
        XCTAssertFalse(u.busy)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.base.appendingPathComponent("stage-1").path), "its files are gone")
        await u.tick()
        XCTAssertEqual(b.swaps, 0, "and nothing later either")
    }

    /// QA P2: quit while the final verification is out; the staging removal is slow and the
    /// verification returns meanwhile. Nothing is swapped, so the removal can't take the old
    /// copy with it.
    func testQuitDuringTheFinalCheckExchangesNothingAndKeepsTheOldCopy() async {
        b.final.held = true
        let click = Task { await self.u.check(userInitiated: true) }
        await b.final.reached()
        b.removal.held = true
        let quit = Task { await self.u.shutdown() }
        await b.removal.reached()
        b.trash.held = true
        b.final.resume()
        for _ in 0..<1000 where u.busy { await Task.yield() }
        b.removal.resume()
        await quit.value
        b.trash.resume()
        await click.value
        assertNothingInstalled()
        XCTAssertEqual(b.trashed, [], "nothing came out of an exchange")
    }

    /// QA P2: a held click waits for a note; the due check finds the release withdrawn and
    /// removes the copy slowly; the note is saved meanwhile. The withdrawn copy never goes in.
    func testAWithdrawnCopyBeingRemovedIsntInstalledByAHeldClick() async {
        gate.isIdle = false
        await u.check(userInitiated: true)       // Install, while a note is in hand: held
        XCTAssertEqual(u.approval, AppVersion("0.5.0"))
        b.feed = FakeBackend.release("0.4.0")     // withdrawn
        b.removal.held = true
        clock += 24 * 3600
        let refresh = Task { await self.u.tick() }
        await b.removal.reached()
        XCTAssertNil(u.staged, "forgotten before its files are removed")
        XCTAssertNil(u.approval)
        gate.isIdle = true
        u.gateChanged()                           // the note is saved
        await u.tick()
        await u.installPending(shown: AppVersion("0.5.0"))
        for _ in 0..<200 { await Task.yield() }
        b.removal.resume()
        await refresh.value
        assertNothingInstalled()
        XCTAssertEqual(u.state, .upToDate)
    }

    /// QA: quit while the feed is being read. The late answer starts nothing.
    func testNothingStartsAfterQuittingDuringAFeedRead() async {
        b.fetch.held = true
        let job = Task { await self.u.check(userInitiated: false) }
        await b.fetch.reached()
        await u.shutdown()
        b.fetch.resume()
        await job.value
        XCTAssertEqual(b.downloads, 0, "no download after quitting began")
        await u.tick()
        await u.check(userInitiated: true)
        await u.installPending()
        XCTAssertEqual(b.fetches, 1)
        assertNothingInstalled()
    }

    /// Quit during a download's "Checking": the late success is thrown away like a cancel.
    func testQuitWhileCheckingTheDownloadInstallsNothing() async {
        b.checking.held = true
        let job = Task { await self.u.check(userInitiated: false) }
        await b.checking.reached()
        let quit = Task { await self.u.shutdown() }
        for _ in 0..<200 { await Task.yield() }
        b.checking.resume()
        await quit.value
        await job.value
        assertNothingInstalled()
        XCTAssertNil(u.staged)
    }

    /// QA round 2, P3: quit while the download is Checking, the download then succeeds and its
    /// removal is slow. Quitting waits until the removal is done.
    func testQuitWaitsForTheRemovalOfALateDownload() async {
        b.checking.held = true
        let job = Task { await self.u.check(userInitiated: false) }
        await b.checking.reached()
        b.removal.held = true
        final class Flag { var done = false }
        let flag = Flag()
        let quit = Task { await self.u.shutdown(); flag.done = true }
        for _ in 0..<200 { await Task.yield() }
        b.checking.resume()
        await b.removal.reached()
        for _ in 0..<200 { await Task.yield() }
        let stage = b.base.appendingPathComponent("stage-1").path
        XCTAssertFalse(flag.done, "still removing: quitting waits")
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage))
        b.removal.resume()
        await quit.value
        await job.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage), "removed before quitting finished")
        assertNothingInstalled()
    }

    /// The same, with a removal that doesn't finish: quitting gives up after `quitWait`.
    func testAQuitNeverHangsOnTheCleanUp() async {
        u.quitWait = 0.2
        b.checking.held = true
        let job = Task { await self.u.check(userInitiated: false) }
        await b.checking.reached()
        b.removal.held = true
        let start = Date()
        let quit = Task { await self.u.shutdown() }
        for _ in 0..<200 { await Task.yield() }
        b.checking.resume()
        await quit.value
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "bounded")
        b.removal.resume()
        await job.value
        assertNothingInstalled()
    }

    // MARK: QA P3

    /// A Pending folder that can't be looked up counts as "there may be a recording".
    func testAPendingFolderThatCantBeLookedUpBlocksTheInstall() async throws {
        let support = b.base.appendingPathComponent("Support")
        let store = RecordingStore(pendingDirectory: support.appendingPathComponent("Pending"),
                                   failedDirectory: b.base.appendingPathComponent("failed"))
        let t = HeldTranscription()
        t.release()
        let m = RecordingManager(transcription: t, writer: NotesWriter(directory: b.base.appendingPathComponent("Notes")),
                                 store: store, notifications: nil)
        m.prepare()
        for _ in 0..<5000 where m.state == .loading { await Task.yield() }
        XCTAssertTrue(m.isIdle, "no Pending folder at all: certainly none")
        _ = try store.newRecording(at: Date())    // makes the folder, empty
        XCTAssertTrue(m.isIdle)
        XCTAssertEqual(chmod(support.path, 0o400), 0)
        defer { chmod(support.path, 0o700) }
        XCTAssertFalse(m.isIdle, "can't look: may hold a recording")
        XCTAssertFalse(m.holdForInstall())
    }

    /// Free space that can't be read counts as not enough, and says so.
    func testUnknownFreeSpaceIsNotEnough() throws {
        var i = b.installer
        i.downloadFolder = b.base
        i.freeSpace = { _ in nil }
        XCTAssertThrowsError(try i.checkSpace(imageBytes: 450_222_832, installed: b.running)) {
            XCTAssertEqual($0 as? UpdateInstaller.Failure, .spaceUnknown(b.base.path))
            XCTAssertTrue($0.localizedDescription.contains("couldn't tell how much free space"), $0.localizedDescription)
        }
    }
}
