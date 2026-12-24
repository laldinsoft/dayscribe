import AppKit
import DayScribeCore
import Foundation

/// What the updater needs from the outside, so its order of operations can be tested
/// with stand-ins.
@MainActor
protocol UpdateBackend: AnyObject {
    func fetchRelease() async throws -> ReleaseInfo
    /// Check space, download, verify and stage; the installed app is untouched.
    /// Cancelling the calling task stops the download and removes what it wrote.
    func prepare(_ release: ReleaseInfo, current: AppVersion?, avoidMetered: Bool,
                 progress: @escaping UpdateInstaller.Progress) async throws -> UpdateInstaller.Staged
    /// Check the staged app again. Slow (signature and Gatekeeper), so it runs off the main
    /// actor before the final go-ahead. Returns the staged folder as verified.
    func reverify(_ staged: UpdateInstaller.Staged) async throws -> UpdateInstaller.Verified
    /// Only the exchange. Quick and synchronous: called straight after the final go-ahead.
    /// Refuses a staged folder other than the one `reverify` checked.
    func swap(_ staged: UpdateInstaller.Staged, verified: UpdateInstaller.Verified) throws
    /// After an exchange, moves what came out to the Trash; otherwise removes the staging.
    /// Off the main actor.
    @discardableResult
    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) async -> UpdateInstaller.Cleanup
    func checkReplaceable() throws
    /// Starts the new copy once this one has quit, then quits.
    func relaunch() throws
}

/// Asks before anything visible happens; replaced in tests.
@MainActor
protocol UpdatePrompts: AnyObject {
    func inform(_ title: String, _ text: String)
    /// True to install now; false for Not Now or Release Notes.
    func offer(_ release: ReleaseInfo, current: AppVersion?, metered: Bool) -> Bool
}

/// Whether DayScribe has a note in hand. Recording, transcribing, writing, loading the
/// model and a recording still waiting in `Pending/` all count as busy.
@MainActor
protocol InstallGate: AnyObject {
    var isIdle: Bool { get }
    /// How long DayScribe has been idle, by the monotonic clock.
    var idleFor: TimeInterval { get }
    /// If idle, stop new recordings from starting and return true. Checked and set in
    /// one step on the main actor, so nothing can start between the check and the swap.
    func holdForInstall() -> Bool
    /// Undo `holdForInstall` when the swap fails.
    func releaseHold()
}

/// Whether the current connection is metered (a phone's hotspot, cellular) or in Low
/// Data Mode.
protocol NetworkConditions: AnyObject, Sendable {
    var isMeteredOrLowData: Bool { get }
}

/// Checks GitHub Releases for a newer DayScribe at launch and about once a day, and
/// with "Check for Updates…".
///
/// One operation at a time: a check, an offer or an install holds `busy`, and the other
/// waits its turn (it is refused, not queued).
///
/// - Nothing goes in while a note is in hand (`InstallGate`). The last look at the gate,
///   and the hold that stops a new recording, happen on the main actor with nothing
///   awaited between them and the swap.
/// - A click on Install goes in as soon as DayScribe is idle. If it has to wait, it is held
///   as approval for the version clicked, and a held click, like an automatic install,
///   goes in only after a successful check. Not Now withdraws it.
/// - An automatic install also needs automatic installs on, five idle minutes, and no Not
///   Now for that version within a day (kept across restarts).
/// - A due check always runs before a waiting copy may go in, also when it falls due during
///   the final verification, so a withdrawn or superseded release never goes in. After a
///   failed check it is retried hourly.
/// - Automatic downloads skip metered and Low Data Mode connections; when the connection
///   allows again, the feed is read again first.
/// - After a swap nothing more is checked or exchanged: the app relaunches, or must be
///   reopened by hand.
@MainActor
final class Updater {
    enum State: Equatable {
        case idle, checking, upToDate, available(AppVersion)
        case downloading(AppVersion, received: Int64, total: Int64?)
        case ready(AppVersion), installing(AppVersion), failed(String)
        /// Swapped in; this process is still the old copy until it restarts.
        case installed(AppVersion)
    }

    private(set) var state: State = .idle { didSet { if state != oldValue { onChange?() } } }
    private(set) var lastChecked: Date? { didSet { defaults.set(lastChecked, forKey: Self.lastCheckKey) } }
    /// A newer release found by the last check.
    private(set) var pending: ReleaseInfo?
    /// A newer release downloaded and verified, waiting for its moment (or a click).
    private(set) var staged: UpdateInstaller.Staged?
    /// The last check succeeded (a waiting copy is then always that check's release). False
    /// after a failed check, whatever is downloaded later: a waiting copy then goes in only
    /// on a fresh click, until a check succeeds.
    private(set) var confirmed = false
    /// The version the user clicked Install for, held while a note was in hand. It goes in
    /// as soon as DayScribe is idle, even with automatic installs off.
    private(set) var approval: AppVersion?
    /// A check, an offer or an install is running.
    private(set) var busy = false
    /// A download the user started is running: the progress window is up.
    private(set) var showsProgress = false { didSet { if showsProgress != oldValue { onChange?() } } }
    /// An automatic download held back by a metered or Low Data Mode connection.
    private(set) var waitingForNetwork = false
    /// The version swapped in on disk. Once set, nothing else is checked or exchanged.
    private(set) var installed: AppVersion?
    /// DayScribe is quitting: nothing new starts, and results that arrive late are refused.
    private(set) var shuttingDown = false
    /// Where the copy an update replaced was left, when the Trash refused it. Kept across the
    /// restart, and shown until nothing is at that path any more.
    private(set) var leftover: String? { didSet { defaults.set(leftover, forKey: Self.leftoverKey) } }

    static let lastCheckKey = "lastUpdateCheck"
    static let leftoverKey = "updateLeftover"
    static let declinesKey = "declinedUpdates"
    /// How long Not Now holds back an automatic install of that version.
    static let declineHold: TimeInterval = 24 * 3600
    /// How soon a failed check is retried while a copy waits.
    static let unconfirmedRetry: TimeInterval = 3600

    let current: AppVersion?
    var onChange: (() -> Void)?
    private let defaults: UserDefaults
    private let backend: UpdateBackend
    private let prompts: UpdatePrompts
    private let gate: InstallGate
    private let network: NetworkConditions
    var autoCheck: () -> Bool
    var autoInstall: () -> Bool
    /// The wall clock, for the daily check and Not Now; tests move it.
    var now: () -> Date = Date.init
    private var preparing: Task<UpdateInstaller.Staged, Error>?
    private var timer: Timer?

    init(backend: UpdateBackend, prompts: UpdatePrompts, gate: InstallGate, network: NetworkConditions,
         current: AppVersion?, defaults: UserDefaults = .standard,
         autoCheck: @escaping () -> Bool, autoInstall: @escaping () -> Bool) {
        self.backend = backend
        self.prompts = prompts
        self.gate = gate
        self.network = network
        self.current = current
        self.defaults = defaults
        self.autoCheck = autoCheck
        self.autoInstall = autoInstall
        lastChecked = defaults.object(forKey: Self.lastCheckKey) as? Date
        leftover = defaults.string(forKey: Self.leftoverKey).flatMap { Self.mayExist($0) ? $0 : nil }
    }

    /// The app's own updater: GitHub, the real installer, alerts, the recording manager.
    static func live(settings: UpdateSettings, gate: InstallGate) -> Updater {
        let current = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        return Updater(backend: LiveUpdateBackend(current: current), prompts: AlertPrompts(), gate: gate,
                       network: NetworkWatcher.shared, current: current,
                       autoCheck: { settings.autoCheck },
                       autoInstall: { settings.autoCheck && settings.autoInstall })
    }

    // MARK: Not Now

    /// When each version was declined (UserDefaults, so it outlasts a restart).
    private var declines: [String: Date] {
        get { defaults.dictionary(forKey: Self.declinesKey) as? [String: Date] ?? [:] }
        set { defaults.set(newValue.filter { isWithinHold($0.value) }, forKey: Self.declinesKey) }
    }
    private func isWithinHold(_ at: Date) -> Bool { now().timeIntervalSince(at) < Self.declineHold }
    /// Whether the user said Not Now to `version` within the last day.
    func isDeclined(_ version: AppVersion) -> Bool { declines[version.description].map(isWithinHold) ?? false }

    // MARK: Status

    var statusText: String {
        guard let leftover, Self.mayExist(leftover) else { return stateText }
        return "\(stateText) · the previous version didn't go to the Trash and may still be at \(leftover)"
    }

    /// False only when nothing is certainly at `path`; a lookup that fails otherwise counts as there.
    nonisolated static func mayExist(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0 || errno != ENOENT
    }

    private var stateText: String {
        let version = current?.description ?? "?"
        let checked = lastChecked.map { " · checked \($0.formatted(date: .abbreviated, time: .shortened))" } ?? ""
        switch state {
        case .idle: return autoCheck() ? "Version \(version)\(checked)" : "Automatic checks are off\(checked)"
        case .checking: return "Checking for updates…"
        case .upToDate: return "Up to date (\(version))\(checked)"
        case .available(let v):
            return waitingForNetwork
                ? "Version \(v) is available; it downloads off metered and Low Data Mode connections"
                : "Version \(v) is available\(checked)"
        case .downloading(let v, let received, let total): return "Downloading \(v)… \(Self.amount(received, of: total))"
        case .installing(let v): return "Installing \(v)…"
        case .ready(let v):
            if !confirmed { return "Version \(v) is ready · waits for the next successful check, or install it now" }
            if approval == v { return "Version \(v) installs once the current note is saved" }
            return autoInstall() && !isDeclined(v) ? "Version \(v) installs after five idle minutes" : "Version \(v) is ready to install"
        case .failed(let why): return "Update failed: \(why)"
        case .installed(let v): return "Version \(v) is installed · quit and reopen DayScribe to use it"
        }
    }

    /// "120 MB of 430 MB (28%)", or "120 MB" when the size isn't known.
    static func amount(_ received: Int64, of total: Int64?) -> String {
        guard let total, total > 0 else { return UpdateSpace.format(received) }
        let percent = Int((Double(received) / Double(total) * 100).rounded(.down))
        return "\(UpdateSpace.format(received)) of \(UpdateSpace.format(total)) (\(min(percent, 100))%)"
    }

    // MARK: Schedule

    func start() {
        // No cleanup of earlier runs here: see UpdateInstaller.workPrefix.
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        // At launch, once the model has had time to load.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.autoCheck() else { return }
            Task { await self.check(userInitiated: false) }
        }
    }

    /// Every minute. A due check runs first, so a copy that has waited past a check can't go
    /// in on stale information; then a waiting copy goes in if it may. A download held back by
    /// the connection starts again with a fresh check once the connection allows.
    func tick() async {
        guard !busy, installed == nil, !shuttingDown else { return }
        if checkIsDue { await check(userInitiated: false) }
        guard !busy, installed == nil, !shuttingDown else { return }
        if staged != nil {
            await commitIfAllowed(click: false)
        } else if waitingForNetwork, !network.isMeteredOrLowData, autoInstall() {
            await check(userInitiated: false)
        }
    }

    /// An automatic check is due: daily, or hourly while a waiting copy is unconfirmed.
    private var checkIsDue: Bool {
        let interval: TimeInterval = staged != nil && !confirmed ? Self.unconfirmedRetry : 24 * 3600
        return autoCheck() && UpdateTiming.checkIsDue(last: lastChecked, now: now(), interval: interval)
    }

    /// The recording manager changed state. A held click goes in as soon as the note in
    /// hand is saved, rather than at the next minute.
    func gateChanged() {
        guard let s = staged, approval == s.version, confirmed, !busy, installed == nil, !shuttingDown, gate.isIdle else { return }
        Task { await commitIfAllowed(click: false) }
    }

    // MARK: Check

    /// Offers `release`. Holds `busy` while the window is up. Not Now withdraws any earlier
    /// click and, for a day, holds back an automatic install of that version.
    private func offer(_ release: ReleaseInfo) -> Bool {
        busy = true
        let yes = prompts.offer(release, current: current, metered: network.isMeteredOrLowData)
        busy = false
        if !yes {
            approval = nil
            declines[release.version.description] = now()
        }
        return yes
    }

    /// "Check for Updates…" passes `userInitiated` and gets an answer either way.
    ///
    /// The feed is read even when a copy is already waiting: if the latest release is that
    /// copy, it is offered again; if it is newer (superseded) or no longer the latest
    /// (withdrawn), the waiting copy is removed and the latest release takes its place.
    func check(userInitiated: Bool) async {
        if let installed {
            if userInitiated { informRestart(installed) }
            return
        }
        guard !shuttingDown else { return }
        guard !busy else {
            if userInitiated {
                if case .downloading = state {
                    showsProgress = true   // show the download already running
                } else {
                    inform("An update check or install is already running.", "Try again in a moment.")
                }
            }
            return
        }
        busy = true
        state = .checking
        let release: ReleaseInfo
        do {
            release = try await backend.fetchRelease()
            lastChecked = now()
            confirmed = true
        } catch {
            if !userInitiated { lastChecked = now() }  // don't retry a failing feed every minute
            busy = false
            // Nothing from an earlier check goes in by itself on the strength of a failed one.
            confirmed = false
            waitingForNetwork = false
            state = .failed(error.localizedDescription)
            if userInitiated { inform("Couldn't check for updates.", error.localizedDescription) }
            return
        }
        busy = false
        guard !shuttingDown else { return }  // the answer came after quitting began
        // A download held back by the connection was for an earlier answer; this one decides.
        waitingForNetwork = false

        if let s = staged {
            if s.version == release.version {
                pending = release
                state = .ready(s.version)
                if userInitiated, offer(release) { await commitIfAllowed(click: true) }
                return
            }
            // Superseded or withdrawn: the waiting copy is ours to remove, and any go-ahead was for it.
            await dropStaged()
            guard !shuttingDown else { return }
        }

        if let current, release.version > current {
            pending = release
            state = .available(release.version)
            if userInitiated {
                if offer(release) { await install(release, click: true) }
            } else if autoInstall() {
                // Download and verify now; the swap waits for its moment.
                await install(release, click: false)
            }
        } else {
            pending = nil
            approval = nil
            state = .upToDate
            if userInitiated {
                inform("DayScribe is up to date.",
                               "You have \(current?.description ?? "this version"), and there is no newer release.")
            }
        }
    }

    /// Forgets the waiting copy and any go-ahead for it at once, on the main actor, and only
    /// then removes its files. `busy` is held meanwhile, so nothing else starts.
    private func dropStaged() async {
        guard let s = staged else { return }
        staged = nil
        approval = nil
        let wasBusy = busy
        busy = true
        await backend.discard(s, committed: false)
        busy = wasBusy
    }

    // MARK: Install

    /// "Install X and Relaunch" from the menu, where `shown` is the X on the item. If the
    /// offer has changed since the menu was drawn, the current one is offered in a window
    /// instead, so a click never installs a version the user didn't see.
    func installPending(shown: AppVersion? = nil) async {
        if let installed { informRestart(installed); return }
        guard !busy, !shuttingDown else { return }
        let offered = staged?.version ?? pending?.version
        if let shown, shown != offered {
            guard let release = pending, release.version == offered, offer(release) else { return }
        }
        if staged != nil { await commitIfAllowed(click: true); return }
        guard let pending else { return }
        await install(pending, click: true)
    }

    /// Downloads, verifies and stages `release`, then commits it if allowed. `click` is the
    /// user's own Install.
    func install(_ release: ReleaseInfo, click: Bool) async {
        guard !busy, staged == nil, installed == nil, !shuttingDown else { return }
        if !click, network.isMeteredOrLowData {
            waitingForNetwork = true
            state = .available(release.version)
            return
        }
        busy = true
        waitingForNetwork = false
        if click { showsProgress = true }
        let s: UpdateInstaller.Staged
        do {
            try backend.checkReplaceable()
            state = .downloading(release.version, received: 0, total: release.diskImageSize)
            let backend = self.backend, current = self.current, version = release.version
            let task = Task { @MainActor [weak self] in
                try await backend.prepare(release, current: current, avoidMetered: !click) { received, total in
                    Task { @MainActor in self?.progressed(version, received, total) }
                }
            }
            preparing = task
            s = try await task.value
            preparing = nil
            // Quitting came after the download's last look at it: `shutdown` removes the copy.
            if shuttingDown { throw CancellationError() }
            if task.isCancelled {
                // Cancel came after the download's last look at it: the copy is thrown away,
                // never staged, and no approval is kept. Quitting meanwhile waits for this.
                let cleanup = Task { @MainActor in _ = await backend.discard(s, committed: false) }
                lateCleanup = cleanup
                await cleanup.value
                lateCleanup = nil
                throw CancellationError()
            }
        } catch {
            preparing = nil
            busy = false
            showsProgress = false
            if error is CancellationError {
                // The user cancelled, or DayScribe is quitting: nothing is left behind.
                state = .available(release.version)
                return
            }
            if (error as? UpdateInstaller.Failure) == .meteredNetwork, !click {
                waitingForNetwork = true
                state = .available(release.version)
                return
            }
            fail(error, userInitiated: click)
            return
        }
        staged = s
        state = .ready(s.version)
        busy = false
        showsProgress = false
        await commitIfAllowed(click: click)
    }

    private func progressed(_ version: AppVersion, _ received: Int64, _ total: Int64?) {
        guard case .downloading(let v, let before, _) = state, v == version, received >= before else { return }
        // Redraw at most once per percent (or per 4 MB when the size isn't known).
        let step = max((total ?? 0) / 100, 4 << 20)
        guard received / step != before / step || received == total else { return }
        state = .downloading(version, received: received, total: total)
    }

    /// The progress window's Cancel: stops the download and removes what it wrote.
    func cancelDownload() {
        preparing?.cancel()
    }

    /// Whether the staged `s` may go in now. Never while a note is in hand. A fresh click
    /// needs nothing more; anything else (a held click, or an automatic install) needs the
    /// last check to have confirmed this version, and either the user's click for it or
    /// automatic installs, no Not Now within the day, and five idle minutes.
    private func allowed(_ s: UpdateInstaller.Staged, fresh: Bool) -> Bool {
        guard fresh || confirmed else { return false }
        return UpdateTiming.mayInstall(idle: gate.isIdle, idleFor: gate.idleFor,
                                       userAsked: fresh || approval == s.version,
                                       autoInstall: autoInstall() && !isDeclined(s.version))
    }

    /// Puts the staged update in, in this order:
    /// 1. a first look at the gate, so a busy minute costs nothing;
    /// 2. the slow re-verification of the staged app, off the main actor;
    /// 3. if a check fell due meanwhile (automatic or held), the check first, then all again;
    /// 4. the final go-ahead on the main actor, and the hold on new recordings;
    /// 5. the exchange (a stat of each side, then one system call), then the old copy to
    ///    the Trash, then the relaunch.
    /// If the final go-ahead refuses, the verified update stays staged for later. A click
    /// that is refused counts as the user's go-ahead for later, for this version.
    func commitIfAllowed(click: Bool) async {
        guard let s = staged, !busy, installed == nil, !shuttingDown else { return }
        if click {
            approval = s.version
            declines[s.version.description] = nil
        }
        guard allowed(s, fresh: click) else {
            state = .ready(s.version)
            if click {
                inform("DayScribe \(s.version) will install once the current note is saved.",
                               "Nothing is replaced while a note is being recorded, transcribed or written. DayScribe reopens by itself afterwards.")
            }
            return
        }
        let asked = click || approval == s.version
        busy = true
        state = .installing(s.version)
        let verified: UpdateInstaller.Verified
        do {
            verified = try await backend.reverify(s)
        } catch {
            busy = false
            await dropStaged()
            fail(error, userInitiated: asked)
            return
        }
        guard staged == s, !shuttingDown else { busy = false; return }  // dropped meanwhile (quitting, superseded)
        if !click, checkIsDue {
            // The check fell due while this copy was being verified: check first, install after.
            busy = false
            state = .ready(s.version)
            await check(userInitiated: false)
            await commitIfAllowed(click: false)
            return
        }
        guard allowed(s, fresh: click), gate.holdForInstall() else {
            busy = false
            state = .ready(s.version)
            return
        }
        do {
            try backend.swap(s, verified: verified)
        } catch {
            gate.releaseHold()
            busy = false
            await dropStaged()
            fail(error, userInitiated: asked)
            return
        }
        // The copy on disk is now the new version: nothing more is exchanged from here on.
        installed = s.version
        staged = nil
        pending = nil
        approval = nil
        state = .installed(s.version)
        // What came out goes to the Trash; if it couldn't, say where it is (here and after the restart).
        if case .left(let url, _) = await backend.discard(s, committed: true) { leftover = url.path }
        busy = false
        NSLog("DayScribe: installed %@, relaunching", s.version.description)
        do {
            try backend.relaunch()
        } catch {
            // The new version is in place; this process is still the old one.
            gate.releaseHold()
            informRestart(s.version, error)
        }
    }

    private func informRestart(_ version: AppVersion, _ error: Error? = nil) {
        let why = error.map { " (\($0.localizedDescription))" } ?? ""
        inform("DayScribe \(version) is installed.",
                       "DayScribe couldn't reopen itself: quit it from the menu and open it again to use the new version.\(why)")
    }

    private func fail(_ error: Error, userInitiated: Bool) {
        state = .failed(error.localizedDescription)
        NSLog("DayScribe: update failed: %@", error.localizedDescription)
        // An install that can't happen stops trying until the next check.
        pending = nil
        approval = nil
        if userInitiated { inform("The update wasn't installed.", error.localizedDescription) }
    }

    /// Every message window goes through here: none once quitting has started.
    private func inform(_ title: String, _ text: String) {
        guard !shuttingDown else { return }
        prompts.inform(title, text)
    }

    /// At quit: stops a download (its files are removed) and removes a staged update
    /// that never went in. A downloaded update is not kept between launches.
    /// From the first line, nothing new starts and late results are refused; the staged copy
    /// and its approval are forgotten before any file is touched, so a verification that
    /// returns meanwhile finds nothing to swap.
    ///
    /// It waits for that clean-up, including a download that finished just as it was cancelled
    /// and one being removed after Cancel, but never longer than `quitWait`: past that, the
    /// app quits and anything left is in the temporary folders, which macOS clears.
    func shutdown() async {
        shuttingDown = true
        timer?.invalidate()
        let s = staged, preparing = self.preparing, late = lateCleanup, backend = self.backend
        staged = nil
        approval = nil
        preparing?.cancel()
        let work = Task { @MainActor in
            if let preparing, case .success(let download) = await preparing.result {
                _ = await backend.discard(download, committed: false)
            }
            await late?.value
            if let s { _ = await backend.discard(s, committed: false) }
        }
        await wait(atMost: quitWait, for: work)
    }

    /// How long quitting waits for the clean-up.
    var quitWait: TimeInterval = 10
    /// The removal of a download thrown away after Cancel, which quitting waits for.
    private var lateCleanup: Task<Void, Never>?

    /// Returns when `work` finishes or after `seconds`, whichever is first. (A task group
    /// would not do: it waits for every child, and awaiting a task's value ignores
    /// cancellation, so the time limit would never cut it short.)
    private func wait(atMost seconds: TimeInterval, for work: Task<Void, Never>) async {
        final class Once { var continuation: CheckedContinuation<Void, Never>? }
        let once = Once()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            once.continuation = c
            let finish: @MainActor () -> Void = {
                let c = once.continuation
                once.continuation = nil
                c?.resume()
            }
            Task { @MainActor in await work.value; finish() }
            Task { @MainActor in try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); finish() }
        }
    }

    /// Removes a staged update that never went in: forgotten first, then its files.
    func discardStaged() async {
        await dropStaged()
    }

    // MARK: Relaunch

    /// Opens the app at `url` once this process has exited, then quits.
    static func relaunch(_ url: URL) throws {
        try startRelauncher(waitingFor: ProcessInfo.processInfo.processIdentifier, open: url)
        NSApp.terminate(nil)
    }

    /// Starts a shell that waits for `pid` to exit, then runs `opener` on `url`. It
    /// outlives this process. The path is passed as an argument, never spliced into the script.
    @discardableResult
    nonisolated static func startRelauncher(waitingFor pid: Int32, open url: URL, opener: String = "/usr/bin/open") throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; exec \"$1\" \"$0\"", url.path, opener]
        try p.run()
        return p
    }
}

// MARK: The real thing

@MainActor
final class LiveUpdateBackend: UpdateBackend {
    private var installer = UpdateInstaller()
    private let feed: URL
    private let app = Bundle.main.bundleURL
    /// The copy this process was started from, as it was at launch. Only this is ever replaced.
    private let target = UpdateInstaller.Target.running()

    init(current: AppVersion?) {
        installer.userAgent = "DayScribe/\(current?.description ?? "unknown")"
        feed = Self.feedURL()
    }

    /// `--update-feed <url>` points a debug build at a local feed (a file URL to JSON in
    /// the shape of GitHub's `releases/latest`). Release builds always use GitHub.
    private static func feedURL() -> URL {
        #if DEBUG
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--update-feed"), i + 1 < args.count {
            let s = args[i + 1]
            return URL(string: s).flatMap { $0.scheme == nil ? nil : $0 } ?? URL(fileURLWithPath: s)
        }
        #endif
        return UpdateFeed.latestURL
    }

    func fetchRelease() async throws -> ReleaseInfo {
        let installer = self.installer, feed = self.feed
        return try await Self.cancellable { try await installer.fetchRelease(from: feed) }
    }

    func prepare(_ release: ReleaseInfo, current: AppVersion?, avoidMetered: Bool,
                 progress: @escaping UpdateInstaller.Progress) async throws -> UpdateInstaller.Staged {
        guard let target else { throw UpdateInstaller.Failure.notTheRunningCopy }
        let installer = self.installer
        return try await Self.cancellable {
            try await installer.prepare(release, over: target, current: current, avoidMetered: avoidMetered, progress: progress)
        }
    }

    func reverify(_ staged: UpdateInstaller.Staged) async throws -> UpdateInstaller.Verified {
        let installer = self.installer
        return try await Self.cancellable { try installer.reverify(staged) }
    }

    func swap(_ staged: UpdateInstaller.Staged, verified: UpdateInstaller.Verified) throws {
        try installer.swap(staged, verified: verified)
    }

    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) async -> UpdateInstaller.Cleanup {
        let installer = self.installer
        return await Task.detached { installer.discard(staged, committed: committed) }.value
    }

    func checkReplaceable() throws { try UpdateInstaller.checkTarget(target) }
    func relaunch() throws { try Updater.relaunch(app) }

    /// Runs `body` off the main actor, and passes a cancellation of the caller on to it.
    private static func cancellable<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let task = Task.detached(operation: body)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
}

@MainActor
final class AlertPrompts: UpdatePrompts {
    func inform(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }

    /// Install and Relaunch answers true; Not Now and Release Notes answer false.
    func offer(_ release: ReleaseInfo, current: AppVersion?, metered: Bool) -> Bool {
        let a = NSAlert()
        a.messageText = "DayScribe \(release.version) is available."
        let size = release.diskImageSize.map { " The download is about \(UpdateSpace.format($0))." } ?? ""
        let connection = metered ? " You're on a metered or Low Data Mode connection." : ""
        a.informativeText = "You have \(current?.description ?? "an older version").\(size)\(connection)"
            + " Installing replaces this copy and reopens DayScribe, once no note is being recorded or transcribed."
            + " The previous version goes to the Trash. Your notes and recordings stay where they are, and transcription stays on this Mac."
        a.addButton(withTitle: "Install and Relaunch")
        a.addButton(withTitle: "Not Now")
        a.addButton(withTitle: "Release Notes")
        NSApp.activate(ignoringOtherApps: true)
        switch a.runModal() {
        case .alertFirstButtonReturn: return true
        case .alertThirdButtonReturn:
            // Built from the repository and the validated tag; never a URL from the feed.
            NSWorkspace.shared.open(release.page)
            return false
        default: return false
        }
    }
}
