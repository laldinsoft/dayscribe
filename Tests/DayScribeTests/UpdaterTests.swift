import DayScribeCore
import Foundation
import XCTest
@testable import DayScribe

/// The updater's order of operations, with the network, files and relaunch replaced by
/// stand-ins that can be held mid-way.
@MainActor
final class FakeBackend: UpdateBackend {
    var release: ReleaseInfo
    var holdFetch = false, holdPrepare = false, holdReverify = false
    private(set) var fetchHold: CheckedContinuation<Void, Never>?
    private(set) var prepareHold: CheckedContinuation<Void, Never>?
    private(set) var reverifyHold: CheckedContinuation<Void, Never>?
    /// `commits` counts swaps: the moment the installed app changes.
    var fetches = 0, prepares = 0, reverifies = 0, commits = 0, relaunches = 0
    var discards: [Bool] = []
    var avoidMetered: [Bool] = []
    var sawCancel = false
    var prepareError: Error?
    var commitError: Error?
    var reverifyError: Error?
    var relaunchError: Error?
    /// Called by `prepare` while it runs, standing for the download's progress.
    var progressSteps: [Int64] = []

    init(version: String = "0.5.0") {
        let json = """
        {"tag_name": "v\(version)", "assets": [
          {"name": "DayScribe.dmg", "size": 450222832, "browser_download_url": "https://github.com/laldinsoft/dayscribe/releases/download/v\(version)/DayScribe.dmg"},
          {"name": "DayScribe.dmg.sha256", "browser_download_url": "https://github.com/laldinsoft/dayscribe/releases/download/v\(version)/DayScribe.dmg.sha256"}]}
        """
        release = try! UpdateFeed.parse(Data(json.utf8))
    }

    func fetchRelease() async throws -> ReleaseInfo {
        fetches += 1
        if holdFetch { await withCheckedContinuation { fetchHold = $0 } }
        return release
    }

    func prepare(_ release: ReleaseInfo, current: AppVersion?, avoidMetered: Bool,
                 progress: @escaping UpdateInstaller.Progress) async throws -> UpdateInstaller.Staged {
        prepares += 1
        self.avoidMetered.append(avoidMetered)
        for step in progressSteps { progress(step, release.diskImageSize) }
        if holdPrepare {
            await withTaskCancellationHandler {
                await withCheckedContinuation { prepareHold = $0 }
            } onCancel: {
                Task { @MainActor in self.sawCancel = true }
            }
            // Stands for the download noticing its task was cancelled.
            try Task.checkCancellation()
        }
        if let prepareError { throw prepareError }
        let u = URL(fileURLWithPath: "/nonexistent/staging/DayScribe.app")
        return UpdateInstaller.Staged(version: release.version, app: u, folder: u.deletingLastPathComponent(),
                                      installed: URL(fileURLWithPath: "/nonexistent/DayScribe.app"), current: current)
    }

    func reverify(_ staged: UpdateInstaller.Staged) async throws {
        reverifies += 1
        if holdReverify { await withCheckedContinuation { reverifyHold = $0 } }
        if let reverifyError { throw reverifyError }
    }

    func swap(_ staged: UpdateInstaller.Staged) throws {
        commits += 1
        if let commitError { throw commitError }
    }

    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) { discards.append(committed) }
    func checkReplaceable() throws {}
    func relaunch() throws {
        relaunches += 1
        if let relaunchError { throw relaunchError }
    }

    func resumeFetch() { let c = fetchHold; fetchHold = nil; c?.resume() }
    func resumePrepare() { let c = prepareHold; prepareHold = nil; c?.resume() }
    func resumeReverify() { let c = reverifyHold; reverifyHold = nil; c?.resume() }
}

@MainActor
final class FakePrompts: UpdatePrompts {
    var accepts = true
    var informed: [String] = []
    var offers = 0
    var offeredMetered: [Bool] = []
    func inform(_ title: String, _ text: String) { informed.append(title) }
    func offer(_ release: ReleaseInfo, current: AppVersion?, metered: Bool) -> Bool {
        offers += 1
        offeredMetered.append(metered)
        return accepts
    }
}

/// Stands for the recording manager: idle or not, for how long, and the hold.
@MainActor
final class FakeGate: InstallGate {
    var isIdle = true
    var idleFor: TimeInterval = 3600
    private(set) var held = false
    private(set) var holds = 0
    /// What the gate said at the moment of each swap.
    var idleAtSwap: [Bool] = []

    func holdForInstall() -> Bool {
        guard isIdle, !held else { return false }
        held = true
        holds += 1
        return true
    }

    func releaseHold() { held = false }
}

final class FakeNetwork: NetworkConditions, @unchecked Sendable {
    var isMeteredOrLowData = false
}

@MainActor
final class UpdaterTests: XCTestCase {
    private let suite = "com.laldinsoft.dayscribe.tests.updater"
    private var backend: FakeBackend!
    private var prompts: FakePrompts!
    private var gate: FakeGate!
    private var network: FakeNetwork!
    private var autoInstall = true

    override func setUp() async throws {
        UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
        backend = FakeBackend()
        prompts = FakePrompts()
        gate = FakeGate()
        network = FakeNetwork()
        autoInstall = true
    }

    override func tearDown() async throws { UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite) }

    private func makeUpdater() -> Updater {
        Updater(backend: backend, prompts: prompts, gate: gate, network: network, current: AppVersion("0.4.0"),
                defaults: UserDefaults(suiteName: suite)!,
                autoCheck: { true }, autoInstall: { [unowned self] in self.autoInstall })
    }

    /// Lets suspended tasks run until `condition` holds.
    private func until(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    // MARK: Never while a note is in hand

    func testAnAutomaticInstallWaitsWhileRecordingAndGoesInOnceIdle() async {
        gate.isIdle = false  // recording, transcribing or writing
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.prepares, 1, "downloading doesn't disturb a recording")
        XCTAssertNotNil(u.staged)
        XCTAssertEqual(backend.reverifies, 0, "a busy minute costs no verification")
        XCTAssertEqual(backend.commits, 0)
        XCTAssertEqual(u.state, .ready(AppVersion("0.5.0")!))

        await u.tick()
        XCTAssertEqual(backend.commits, 0, "still busy")
        gate.isIdle = true
        gate.idleFor = UpdateTiming.settle - 1
        await u.tick()
        XCTAssertEqual(backend.commits, 0, "idle, but not for five minutes yet")
        gate.idleFor = UpdateTiming.settle
        await u.tick()
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
        XCTAssertEqual(backend.discards, [true])
        XCTAssertTrue(gate.held, "no recording can start between the swap and the relaunch")
    }

    func testAManualInstallAlsoWaitsForTheNoteThenGoesInAtOnce() async {
        gate.isIdle = false
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(prompts.offers, 1)
        XCTAssertEqual(backend.prepares, 1)
        XCTAssertEqual(backend.commits, 0, "never while a note is in hand, even when asked")
        XCTAssertTrue(prompts.informed.contains("DayScribe 0.5.0 will install once the current note is saved."))
        XCTAssertTrue(u.userAsked)
        XCTAssertTrue(u.statusText.contains("once the current note is saved"), u.statusText)

        // The note is saved: the manager reports the change, and the install goes in
        // without waiting for the five quiet minutes or the automatic switch.
        gate.isIdle = true
        gate.idleFor = 0
        u.gateChanged()
        await until { backend.relaunches == 1 }
        XCTAssertEqual(backend.commits, 1)
    }

    /// The note starts *while the staged app is re-verified*: the final go-ahead comes
    /// after that, so nothing is swapped.
    func testARecordingStartedDuringVerificationKeepsItStaged() async {
        let u = makeUpdater()
        gate.isIdle = false
        await u.check(userInitiated: false)
        gate.isIdle = true
        backend.holdReverify = true
        let tick = Task { await u.tick() }
        await until { backend.reverifyHold != nil }
        gate.isIdle = false   // Control–Option–N pressed while spctl ran
        backend.resumeReverify()
        await tick.value
        XCTAssertEqual(backend.reverifies, 1)
        XCTAssertEqual(backend.commits, 0, "no swap after a recording started")
        XCTAssertEqual(backend.relaunches, 0)
        XCTAssertEqual(gate.holds, 0)
        XCTAssertNotNil(u.staged, "still staged")
        XCTAssertEqual(u.state, .ready(AppVersion("0.5.0")!))
        XCTAssertFalse(u.busy)

        backend.holdReverify = false
        gate.isIdle = true
        await u.tick()
        XCTAssertEqual(backend.reverifies, 2, "verified again before the later swap")
        XCTAssertEqual(backend.commits, 1)
    }

    func testAFailedSwapReleasesTheHold() async {
        backend.commitError = UpdateInstaller.Failure.swapUnsupported("/Applications")
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 0)
        XCTAssertFalse(gate.held, "recording works again")
        XCTAssertEqual(backend.discards, [false])
        XCTAssertNil(u.staged)
        XCTAssertEqual(prompts.informed, ["The update wasn't installed."])
    }

    func testARelaunchThatCantStartReleasesTheHoldAndSaysSo() async {
        backend.relaunchError = CocoaError(.executableNotLoadable)
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(backend.commits, 1)
        XCTAssertFalse(gate.held)
        XCTAssertEqual(prompts.informed, ["DayScribe 0.5.0 is installed."])
        if case .failed = u.state {} else { XCTFail("\(u.state)") }
    }

    // MARK: One operation at a time

    func testInstallIsRefusedWhileACheckIsRunning() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertNotNil(u.pending)
        backend.holdFetch = true
        let check = Task { await u.check(userInitiated: false) }
        await until { backend.fetchHold != nil }
        XCTAssertTrue(u.busy)
        await u.installPending()
        XCTAssertEqual(backend.prepares, 0, "no install starts while the check owns the updater")
        backend.resumeFetch()
        await check.value
        XCTAssertEqual(backend.prepares, 0)
        XCTAssertEqual(u.state, .available(AppVersion("0.5.0")!))
    }

    func testAManualCheckDuringADownloadShowsThatDownload() async {
        let u = makeUpdater()
        backend.holdPrepare = true
        let check = Task { await u.check(userInitiated: false) }
        await until { backend.prepareHold != nil }
        XCTAssertFalse(u.showsProgress, "an automatic download shows no window")
        await u.check(userInitiated: true)
        XCTAssertTrue(u.showsProgress, "the running download is shown, not refused")
        XCTAssertEqual(backend.fetches, 1)
        XCTAssertTrue(prompts.informed.isEmpty)
        backend.resumePrepare()
        await check.value
    }

    // MARK: The download

    func testAUserDownloadShowsProgressAndAutomaticOnesAvoidMeteredConnections() async {
        autoInstall = false
        gate.isIdle = false
        backend.holdPrepare = true
        backend.progressSteps = [0, 225_000_000, 450_222_832]
        let u = makeUpdater()
        let check = Task { await u.check(userInitiated: true) }
        await until { backend.prepareHold != nil }
        XCTAssertTrue(u.showsProgress)
        await until { if case .downloading(_, let r, _) = u.state { return r == 450_222_832 } else { return false } }
        XCTAssertTrue(u.statusText.contains("(100%)"), u.statusText)
        backend.resumePrepare()
        await check.value
        XCTAssertFalse(u.showsProgress, "the window closes when the download is checked")
        XCTAssertEqual(backend.avoidMetered, [false], "the user chose to download")

        let auto = FakeBackend()
        backend = auto
        let a = makeUpdater()
        autoInstall = true
        await a.check(userInitiated: false)
        XCTAssertEqual(auto.avoidMetered, [true])
    }

    func testNoAutomaticDownloadOnAMeteredOrLowDataConnection() async {
        network.isMeteredOrLowData = true
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.prepares, 0)
        XCTAssertTrue(u.waitingForNetwork)
        XCTAssertEqual(u.state, .available(AppVersion("0.5.0")!))
        await u.tick()
        XCTAssertEqual(backend.prepares, 0, "still metered")
        network.isMeteredOrLowData = false
        await u.tick()
        XCTAssertEqual(backend.prepares, 1, "resumed on an ordinary connection")
        XCTAssertFalse(u.waitingForNetwork)
    }

    func testAConnectionThatTurnsMeteredMidDownloadWaitsInsteadOfFailing() async {
        backend.prepareError = UpdateInstaller.Failure.meteredNetwork
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertTrue(u.waitingForNetwork)
        XCTAssertNotNil(u.pending, "not dropped as a failure")
        XCTAssertTrue(prompts.informed.isEmpty)
        backend.prepareError = nil
        await u.tick()
        XCTAssertEqual(backend.prepares, 2)
    }

    func testTheUserMayDownloadOnAMeteredConnection() async {
        network.isMeteredOrLowData = true
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(prompts.offeredMetered, [true], "the offer says so")
        XCTAssertEqual(backend.prepares, 1)
        XCTAssertEqual(backend.commits, 1)
    }

    func testCancellingADownloadLeavesNothingAndNoError() async {
        backend.holdPrepare = true
        let u = makeUpdater()
        let check = Task { await u.check(userInitiated: true) }
        await until { backend.prepareHold != nil }
        u.cancelDownload()
        await until { backend.sawCancel }
        backend.resumePrepare()
        await check.value
        XCTAssertNil(u.staged)
        XCTAssertEqual(backend.commits, 0)
        XCTAssertFalse(u.showsProgress)
        XCTAssertFalse(u.busy)
        XCTAssertTrue(prompts.informed.isEmpty, "a cancel isn't a failure")
        XCTAssertEqual(u.state, .available(AppVersion("0.5.0")!))
        XCTAssertNotNil(u.pending, "still offered from the menu")
    }

    func testQuittingMidDownloadStopsItAndQuittingStagedDiscards() async {
        backend.holdPrepare = true
        let u = makeUpdater()
        let check = Task { await u.check(userInitiated: false) }
        await until { backend.prepareHold != nil }
        let quit = Task { await u.shutdown() }
        await until { backend.sawCancel }
        backend.resumePrepare()
        await quit.value
        await check.value
        XCTAssertNil(u.staged)
        XCTAssertEqual(backend.commits, 0)

        backend.holdPrepare = false
        gate.isIdle = false
        let v = makeUpdater()
        await v.check(userInitiated: false)
        XCTAssertNotNil(v.staged)
        await v.shutdown()
        XCTAssertNil(v.staged)
        XCTAssertEqual(backend.discards, [false])
    }

    func testAFailedPrepareDropsThePendingRelease() async {
        backend.prepareError = UpdateInstaller.Failure.notEnoughSpace(needed: 1 << 30, folder: "/Applications")
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertNil(u.pending)
        if case .failed(let why) = u.state { XCTAssertTrue(why.contains("free space"), why) } else { XCTFail("\(u.state)") }
        XCTAssertTrue(prompts.informed.isEmpty, "automatic failures don't interrupt")
    }

    func testAFailedReverificationDropsTheStagedUpdate() async {
        backend.reverifyError = UpdateInstaller.Failure.untrustedApp("changed")
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.commits, 0)
        XCTAssertEqual(backend.discards, [false])
        XCTAssertNil(u.staged)
        XCTAssertEqual(gate.holds, 0)
    }

    func testSwitchingAutomaticInstallsOffKeepsItStagedUntilAsked() async {
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        autoInstall = false
        gate.isIdle = true
        await u.tick()
        XCTAssertEqual(backend.commits, 0)
        XCTAssertNotNil(u.staged)
        await u.installPending()
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
    }

    func testUpToDate() async {
        backend = FakeBackend(version: "0.4.0")
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(u.state, .upToDate)
        XCTAssertEqual(prompts.informed, ["DayScribe is up to date."])
        XCTAssertEqual(backend.prepares, 0)
    }

    /// Trading Clock's QA round 3 (U2, P1): no launch-time sweep. Given a folder with the
    /// download prefix, the real updater's `start()` deletes nothing.
    func testStartDeletesNothing() throws {
        let fm = FileManager.default
        let prefixed = fm.temporaryDirectory.appendingPathComponent("\(UpdateInstaller.workPrefix)QA-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: prefixed, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: prefixed.appendingPathComponent("marker"))
        defer { try? fm.removeItem(at: prefixed) }
        let u = makeUpdater()
        u.start()
        XCTAssertTrue(fm.fileExists(atPath: prefixed.appendingPathComponent("marker").path))
    }
}
