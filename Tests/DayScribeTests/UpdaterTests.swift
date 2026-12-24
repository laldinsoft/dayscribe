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
    /// Thrown by every fetch while set: the feed is down.
    var fetchError: Error?
    var prepareError: Error?
    var commitError: Error?
    var reverifyError: Error?
    var relaunchError: Error?
    /// What the next committed discard reports (the Trash refusing, for one test).
    var cleanup: UpdateInstaller.Cleanup = .trashed(nil)
    /// Called by `prepare` while it runs, standing for the download's progress.
    var progressSteps: [Int64] = []

    init(version: String = "0.5.0") {
        release = Self.release(version)
    }

    static func release(_ version: String) -> ReleaseInfo {
        let json = """
        {"tag_name": "v\(version)", "assets": [
          {"name": "DayScribe.dmg", "size": 450222832, "browser_download_url": "https://github.com/laldinsoft/dayscribe/releases/download/v\(version)/DayScribe.dmg"},
          {"name": "DayScribe.dmg.sha256", "browser_download_url": "https://github.com/laldinsoft/dayscribe/releases/download/v\(version)/DayScribe.dmg.sha256"}]}
        """
        return try! UpdateFeed.parse(Data(json.utf8))
    }

    /// What the feed says from now on.
    func publish(_ version: String) { release = Self.release(version) }

    func fetchRelease() async throws -> ReleaseInfo {
        fetches += 1
        if holdFetch { await withCheckedContinuation { fetchHold = $0 } }
        if let fetchError { throw fetchError }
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
        let target = UpdateInstaller.Target(url: URL(fileURLWithPath: "/nonexistent/DayScribe.app"), device: 1, inode: 1,
                                            version: current ?? AppVersion("0.0.1")!)
        return UpdateInstaller.Staged(version: release.version, app: u, folder: u.deletingLastPathComponent(),
                                      target: target, current: current)
    }

    static let verified = UpdateInstaller.Verified(device: 1, inode: 2)

    func reverify(_ staged: UpdateInstaller.Staged) async throws -> UpdateInstaller.Verified {
        reverifies += 1
        if holdReverify { await withCheckedContinuation { reverifyHold = $0 } }
        if let reverifyError { throw reverifyError }
        return Self.verified
    }

    func swap(_ staged: UpdateInstaller.Staged, verified: UpdateInstaller.Verified) throws {
        XCTAssertEqual(verified, Self.verified, "the swap gets what the check returned")
        commits += 1
        if let commitError { throw commitError }
    }

    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) async -> UpdateInstaller.Cleanup {
        discards.append(committed)
        return committed ? cleanup : .removed
    }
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

struct Down: Error {}

@MainActor
final class UpdaterTests: XCTestCase {
    private let suite = "com.laldinsoft.dayscribe.tests.updater"
    private var backend: FakeBackend!
    private var prompts: FakePrompts!
    private var gate: FakeGate!
    private var network: FakeNetwork!
    private var autoInstall = true
    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
        backend = FakeBackend()
        prompts = FakePrompts()
        gate = FakeGate()
        network = FakeNetwork()
        autoInstall = true
        clock = Date(timeIntervalSince1970: 1_800_000_000)
    }

    override func tearDown() async throws { UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite) }

    /// A new updater on the same defaults: also "the updater after a restart".
    private func makeUpdater() -> Updater {
        let u = Updater(backend: backend, prompts: prompts, gate: gate, network: network, current: AppVersion("0.4.0"),
                        defaults: UserDefaults(suiteName: suite)!,
                        autoCheck: { true }, autoInstall: { [unowned self] in self.autoInstall })
        u.now = { [unowned self] in self.clock }
        return u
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
        XCTAssertEqual(backend.discards, [true], "the old copy goes to the Trash")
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
        XCTAssertEqual(u.approval, AppVersion("0.5.0"))
        XCTAssertTrue(u.statusText.contains("once the current note is saved"), u.statusText)

        gate.isIdle = true
        gate.idleFor = 0
        u.gateChanged()
        await until { backend.relaunches == 1 }
        XCTAssertEqual(backend.commits, 1, "the held click, without the five quiet minutes or the switch")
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
        XCTAssertEqual(gate.holds, 0)
        XCTAssertNotNil(u.staged, "still staged")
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

    // MARK: After a swap, no second one

    /// The copy is swapped but the relaunch couldn't start. The updater says so, releases the
    /// hold, isn't left busy, and never checks or exchanges again.
    func testARelaunchThatCannotStartSaysSoAndExchangesNothingMore() async {
        backend.relaunchError = CocoaError(.executableNotLoadable)
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(backend.commits, 1)
        XCTAssertEqual(backend.relaunches, 1)
        XCTAssertFalse(u.busy)
        XCTAssertFalse(gate.held)
        XCTAssertNil(u.pending)
        XCTAssertNil(u.staged)
        XCTAssertEqual(u.state, .installed(AppVersion("0.5.0")!))
        XCTAssertEqual(prompts.informed, ["DayScribe 0.5.0 is installed."])

        backend.publish("0.6.0")
        await u.check(userInitiated: true)
        await u.installPending()
        clock += 3 * 24 * 3600
        await u.tick()
        XCTAssertEqual(backend.fetches, 1, "no more checks: this process is the old copy")
        XCTAssertEqual(backend.commits, 1, "no second exchange")
        XCTAssertEqual(prompts.informed.count, 3)
    }

    /// When the Trash refuses the old copy, the status line says where it is, and keeps
    /// saying so after a restart, until nothing is at that path.
    func testAnOldCopyTheTrashRefusedIsShownUntilItIsGone() async throws {
        let left = FileManager.default.temporaryDirectory.appendingPathComponent("dayscribe-left-\(UUID().uuidString)")
        try Data([1]).write(to: left)
        defer { try? FileManager.default.removeItem(at: left) }
        backend.cleanup = .left(left, "no Trash")
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertEqual(backend.commits, 1)
        XCTAssertTrue(u.statusText.contains(left.path), u.statusText)
        let next = makeUpdater()
        XCTAssertTrue(next.statusText.contains(left.path))
        try FileManager.default.removeItem(at: left)
        XCTAssertFalse(next.statusText.contains(left.path))
        XCTAssertNil(makeUpdater().leftover, "forgotten once it is gone")
    }

    // MARK: Checks

    func testAFailingFeedIsNotRetriedEveryMinute() async {
        backend.fetchError = Down()
        let u = makeUpdater()
        await u.tick()
        await u.tick()
        await u.tick()
        XCTAssertEqual(backend.fetches, 1)
    }

    /// A declined offer stays known; the next automatic check fails. Nothing is installed.
    func testAFailedCheckNeverInstallsAnEarlierOffer() async {
        prompts.accepts = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertNotNil(u.pending)
        backend.fetchError = Down()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.prepares, 0)
        XCTAssertEqual(backend.commits, 0)
        if case .failed = u.state {} else { XCTFail("\(u.state)") }
    }

    /// A copy waiting (here behind a recording) doesn't stop checks. A newer release replaces it.
    func testAWaitingCopyIsReplacedByANewerRelease() async {
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(u.staged?.version, AppVersion("0.5.0"))
        backend.publish("0.6.0")
        prompts.accepts = false
        await u.check(userInitiated: true)
        XCTAssertEqual(backend.fetches, 2, "the feed was read again")
        XCTAssertEqual(backend.discards, [false], "the superseded copy was dropped")
        XCTAssertNil(u.staged)
        XCTAssertEqual(u.pending?.version, AppVersion("0.6.0"))
        XCTAssertEqual(prompts.offers, 1, "0.6.0 was offered")
    }

    func testAWithdrawnReleaseDropsTheWaitingCopy() async {
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertNotNil(u.staged)
        backend.publish("0.4.0")  // 0.5.0 was pulled; the latest is what is running
        await u.check(userInitiated: true)
        XCTAssertNil(u.staged)
        XCTAssertNil(u.pending)
        XCTAssertEqual(u.state, .upToDate)
        gate.isIdle = true
        await u.tick()
        XCTAssertEqual(backend.commits, 0)
    }

    /// A copy waits behind a long recording; a day later the check and the install are due at
    /// the same tick. The check runs first, so a withdrawn or superseded copy never goes in.
    func testADueCheckRunsBeforeAWaitingCopyMayGoIn() async {
        for latest in ["0.4.0", "0.5.0", "0.6.0"] {
            backend = FakeBackend()
            UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
            gate = FakeGate()
            gate.isIdle = false
            let u = makeUpdater()
            await u.check(userInitiated: false)
            XCTAssertEqual(u.staged?.version, AppVersion("0.5.0"))
            backend.publish(latest)
            gate.isIdle = true
            clock += 24 * 3600
            await u.tick()
            XCTAssertEqual(backend.fetches, 2, latest)
            XCTAssertEqual(u.installed, latest == "0.4.0" ? nil : AppVersion(latest), latest)
        }
    }

    /// A check fails while a copy waits: it isn't installed by itself, the check is retried
    /// hourly, and once one succeeds it goes in.
    func testAfterAFailedCheckAWaitingCopyWaitsForASuccessfulOne() async {
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertTrue(u.confirmed)
        backend.fetchError = Down()
        clock += 24 * 3600
        await u.tick()  // due, fails, while recording
        XCTAssertFalse(u.confirmed)
        gate.isIdle = true
        clock += 60
        await u.tick()
        XCTAssertEqual(backend.commits, 0, "not on stale information")
        XCTAssertTrue(u.statusText.contains("waits for the next successful check"), u.statusText)
        XCTAssertEqual(backend.fetches, 2, "no retry within the hour")
        clock += 3600
        await u.tick()
        XCTAssertEqual(backend.fetches, 3, "retried after an hour, not a day")
        XCTAssertEqual(backend.commits, 0)
        backend.fetchError = nil
        clock += 3600
        await u.tick()
        XCTAssertEqual(backend.fetches, 4)
        XCTAssertEqual(backend.commits, 1, "confirmed, then installed")
    }

    func testAFreshClickInstallsAnUnconfirmedCopy() async {
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        backend.fetchError = Down()
        await u.check(userInitiated: true)
        XCTAssertFalse(u.confirmed)
        gate.isIdle = true
        await u.installPending(shown: AppVersion("0.5.0"))
        XCTAssertEqual(backend.commits, 1, "the user's own click")
    }

    /// With automatic installs off: an offer, then a failed check, then a click on the shown
    /// version while a note is being transcribed. The click is held, and a held click waits
    /// for a check that succeeds, although the copy downloaded after the failure.
    func testAHeldClickAfterAFailedCheckWaitsForASuccessfulCheck() async {
        autoInstall = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertNotNil(u.pending)
        backend.fetchError = Down()
        clock += 24 * 3600
        await u.tick()
        XCTAssertFalse(u.confirmed)
        gate.isIdle = false
        await u.installPending(shown: AppVersion("0.5.0"))
        XCTAssertNotNil(u.staged)
        XCTAssertEqual(u.approval, AppVersion("0.5.0"))
        XCTAssertFalse(u.confirmed, "downloading isn't a successful check")
        gate.isIdle = true
        u.gateChanged()
        await u.tick()
        XCTAssertEqual(backend.commits, 0, "held, and the last check failed")
        backend.fetchError = nil
        clock += 3600
        await u.tick()
        XCTAssertEqual(backend.commits, 1, "the hourly retry succeeded")
    }

    /// The daily check falls due while a waiting copy is being verified (at 86,399 s, then two
    /// seconds pass). The check runs first: the release was withdrawn, so nothing goes in.
    /// Both the automatic and the held path.
    func testACheckThatFallsDueDuringVerificationComesFirst() async {
        for held in [false, true] {
            backend = FakeBackend()
            UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
            gate = FakeGate()
            clock = Date(timeIntervalSince1970: 1_800_000_000)
            autoInstall = !held
            gate.isIdle = false
            let u = makeUpdater()
            await u.check(userInitiated: held)       // held: Install clicked while recording
            XCTAssertNotNil(u.staged)
            gate.isIdle = true
            clock += 86_399
            backend.holdReverify = true
            let tick = Task { await u.tick() }
            await until { backend.reverifyHold != nil }
            backend.publish("0.4.0")                 // withdrawn meanwhile
            clock += 2
            await u.tick()                           // busy: does nothing
            backend.holdReverify = false
            backend.resumeReverify()
            await tick.value
            let label = held ? "held" : "automatic"
            XCTAssertEqual(backend.fetches, 2, "\(label): checked before the decision")
            XCTAssertEqual(backend.commits, 0, "\(label): the withdrawn copy didn't go in")
            XCTAssertNil(u.staged, label)
        }
    }

    func testACheckThatFallsDueDuringVerificationThenInstallsTheSameVersion() async {
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: false)
        gate.isIdle = true
        clock += 86_399
        backend.holdReverify = true
        let tick = Task { await u.tick() }
        await until { backend.reverifyHold != nil }
        clock += 2
        backend.holdReverify = false
        backend.resumeReverify()
        await tick.value
        XCTAssertEqual(backend.fetches, 2)
        XCTAssertEqual(backend.commits, 1, "still the latest: installed after the check")
    }

    // MARK: Approval and Not Now

    func testApprovalBelongsToTheVersionApproved() async {
        autoInstall = false
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: true)          // Install, while recording
        XCTAssertEqual(u.approval, AppVersion("0.5.0"))
        backend.publish("0.6.0")
        clock += 25 * 3600
        await u.tick()                               // the due check replaces 0.5.0
        XCTAssertNil(u.staged)
        XCTAssertNil(u.approval, "the click was for 0.5.0")
        gate.isIdle = true
        await u.tick()
        XCTAssertEqual(backend.commits, 0)
    }

    func testNotNowWithdrawsAnEarlierClick() async {
        autoInstall = false
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertNotNil(u.approval)
        prompts.accepts = false
        await u.check(userInitiated: true)
        XCTAssertEqual(prompts.offers, 2)
        XCTAssertNil(u.approval, "Not Now withdrew the click")
        XCTAssertNotNil(u.staged, "the copy stays for a fresh click")
        gate.isIdle = true
        u.gateChanged()
        await u.tick()
        XCTAssertEqual(backend.relaunches, 0)
        await u.installPending()
        XCTAssertEqual(backend.relaunches, 1, "a fresh click still works")
    }

    func testNotNowHoldsBackAnAutomaticInstallForADay() async {
        gate.isIdle = false
        let u = makeUpdater()
        await u.check(userInitiated: false)          // downloaded during a recording
        prompts.accepts = false
        await u.check(userInitiated: true)           // Not Now
        gate.isIdle = true
        await u.tick()
        XCTAssertEqual(backend.commits, 0, "not reversed by the next tick")
        XCTAssertTrue(u.statusText.hasSuffix("is ready to install"), u.statusText)
        clock += 23 * 3600; await u.tick()
        XCTAssertEqual(backend.commits, 0, "23 hours")
        clock += 3600; await u.tick()
        XCTAssertEqual(backend.commits, 1, "a day later (after the check), automatic installs resume")
    }

    func testNotNowSurvivesARestart() async {
        prompts.accepts = false
        let u = makeUpdater()
        await u.check(userInitiated: true)           // Not Now to 0.5.0
        XCTAssertTrue(u.isDeclined(AppVersion("0.5.0")!))
        let next = makeUpdater()
        XCTAssertTrue(next.isDeclined(AppVersion("0.5.0")!), "kept in the defaults")
        await next.check(userInitiated: false)       // the launch check downloads it
        await next.tick()
        XCTAssertNotNil(next.staged)
        XCTAssertEqual(backend.commits, 0, "a day's deferral, across the restart")
    }

    func testNotNowHoldsForEachVersionDeclined() async {
        prompts.accepts = false
        let u = makeUpdater()
        await u.check(userInitiated: true)                          // Not Now to 0.5.0
        backend.publish("0.6.0"); await u.check(userInitiated: true)  // and to 0.6.0
        backend.publish("0.5.0")
        await u.check(userInitiated: false)          // 0.6.0 withdrawn: 0.5.0 is the latest again
        XCTAssertEqual(backend.commits, 0, "both deferrals kept")
        XCTAssertTrue(u.isDeclined(AppVersion("0.5.0")!) && u.isDeclined(AppVersion("0.6.0")!))
        XCTAssertFalse(u.isDeclined(AppVersion("0.7.0")!), "a version never declined")
    }

    func testAClickOverridesNotNowForThatVersion() async {
        prompts.accepts = false
        let u = makeUpdater()
        await u.check(userInitiated: true)
        XCTAssertTrue(u.isDeclined(AppVersion("0.5.0")!))
        prompts.accepts = true
        await u.check(userInitiated: true)
        XCTAssertEqual(backend.commits, 1)
        XCTAssertFalse(u.isDeclined(AppVersion("0.5.0")!))
    }

    /// A copy staged, Not Now, then the feed changes. Just before a day nothing happens; at a
    /// day the check runs first, then whatever is current goes in.
    func testNotNowExpiresAtADayAndTheCheckComesFirst() async {
        for latest in ["0.4.0", "0.5.0", "0.6.0"] {
            backend = FakeBackend()
            UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
            gate = FakeGate()
            prompts = FakePrompts()
            clock = Date(timeIntervalSince1970: 1_800_000_000)
            gate.isIdle = false
            let u = makeUpdater()
            await u.check(userInitiated: false)
            prompts.accepts = false
            await u.check(userInitiated: true)       // Not Now
            gate.isIdle = true
            backend.publish(latest)
            clock += 86_399.99
            await u.tick()
            XCTAssertEqual(backend.commits, 0, latest)
            clock += 0.01
            await u.tick()
            XCTAssertEqual(u.installed, latest == "0.4.0" ? nil : AppVersion(latest), latest)
        }
    }

    /// The menu was drawn for 0.5.0; a background check then found 0.6.0. Choosing the item
    /// offers 0.6.0 in a window instead of installing a version the user didn't see.
    func testTheMenuItemInstallsOnlyTheVersionItShows() async {
        for stagedFirst in [false, true] {
            backend = FakeBackend()
            prompts = FakePrompts()
            gate = FakeGate()
            UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
            autoInstall = stagedFirst
            if stagedFirst { gate.isIdle = false }
            let u = makeUpdater()
            await u.check(userInitiated: false)
            XCTAssertEqual(u.staged?.version ?? u.pending?.version, AppVersion("0.5.0"))
            backend.publish("0.6.0")
            await u.check(userInitiated: false)
            gate.isIdle = true
            autoInstall = false
            prompts.accepts = false
            await u.installPending(shown: AppVersion("0.5.0"))
            XCTAssertEqual(prompts.offers, 1, "asked about 0.6.0")
            XCTAssertEqual(backend.commits, 0, "declined: nothing installed")
            prompts.accepts = true
            await u.installPending(shown: AppVersion("0.5.0"))
            XCTAssertEqual(u.installed, AppVersion("0.6.0"), "accepted in the window: 0.6.0")
        }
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
        autoInstall = true
        await makeUpdater().check(userInitiated: false)
        XCTAssertEqual(auto.avoidMetered, [true])
    }

    func testNoAutomaticDownloadOnAMeteredConnectionAndTheRetryReadsTheFeedFirst() async {
        network.isMeteredOrLowData = true
        let u = makeUpdater()
        await u.check(userInitiated: false)
        XCTAssertEqual(backend.prepares, 0)
        XCTAssertTrue(u.waitingForNetwork)
        await u.tick()
        XCTAssertEqual(backend.prepares, 0, "still metered")
        XCTAssertEqual(backend.fetches, 1, "no feed read while it waits")
        backend.publish("0.6.0")
        network.isMeteredOrLowData = false
        await u.tick()
        XCTAssertEqual(backend.fetches, 2, "the queued download refreshed first")
        XCTAssertEqual(backend.prepares, 1)
        XCTAssertEqual(u.installed, AppVersion("0.6.0"), "the release the feed names now, not the queued one")
        XCTAssertFalse(u.waitingForNetwork)
    }

    func testAQueuedDownloadIsForgottenWhenTheReleaseIsWithdrawnOrTheCheckFails() async {
        for fails in [false, true] {
            backend = FakeBackend()
            UserDefaults(suiteName: suite)!.removePersistentDomain(forName: suite)
            clock = Date(timeIntervalSince1970: 1_800_000_000)
            network.isMeteredOrLowData = true
            let u = makeUpdater()
            await u.check(userInitiated: false)
            XCTAssertTrue(u.waitingForNetwork)
            if fails { backend.fetchError = Down() } else { backend.publish("0.4.0") }
            clock += 24 * 3600
            await u.tick()
            XCTAssertFalse(u.waitingForNetwork, fails ? "failed check" : "withdrawn")
            network.isMeteredOrLowData = false
            await u.tick()
            XCTAssertEqual(backend.prepares, 0, fails ? "failed check" : "withdrawn")
        }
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
        XCTAssertEqual(backend.commits, 1)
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

    func testAQuitDuringTheFinalCheckExchangesNothing() async {
        let u = makeUpdater()
        gate.isIdle = false
        await u.check(userInitiated: false)
        gate.isIdle = true
        backend.holdReverify = true
        let tick = Task { await u.tick() }
        await until { backend.reverifyHold != nil }
        await u.discardStaged()
        backend.resumeReverify()
        await tick.value
        XCTAssertNil(u.staged)
        XCTAssertEqual(backend.commits, 0)
        XCTAssertEqual(gate.holds, 0)
    }

    /// QA round 2, P3: a manual install's re-verification, or a manual check, fails after
    /// quitting has started. No message window appears.
    func testNoErrorWindowOnceQuittingHasStarted() async {
        backend.holdReverify = true
        backend.reverifyError = UpdateInstaller.Failure.untrustedApp("QA")
        let u = makeUpdater()
        let click = Task { await u.check(userInitiated: true) }
        await until { backend.reverifyHold != nil }
        await u.shutdown()
        backend.resumeReverify()
        await click.value
        XCTAssertEqual(prompts.informed, [], "not \"The update wasn't installed.\"")
        XCTAssertEqual(backend.commits, 0)

        let v = makeUpdater()
        backend.holdFetch = true
        backend.fetchError = Down()
        let check = Task { await v.check(userInitiated: true) }
        await until { backend.fetchHold != nil }
        await v.shutdown()
        backend.resumeFetch()
        await check.value
        XCTAssertEqual(prompts.informed, [], "not \"Couldn't check for updates.\"")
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

    /// No launch-time sweep: given a folder with the download prefix, the real updater's
    /// `start()` deletes nothing.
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
