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
    /// Check the staged app again. Slow (signature and Gatekeeper), so it runs before
    /// the final go-ahead.
    func reverify(_ staged: UpdateInstaller.Staged) async throws
    /// Only the exchange. Quick and synchronous: called straight after the final go-ahead.
    func swap(_ staged: UpdateInstaller.Staged) throws
    func discard(_ staged: UpdateInstaller.Staged, committed: Bool)
    func checkReplaceable() throws
    /// Starts the new copy once this one has quit, then quits.
    func relaunch() throws
}

/// Asks before anything visible happens; replaced in tests.
@MainActor
protocol UpdatePrompts: AnyObject {
    func inform(_ title: String, _ text: String)
    /// True to install now.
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
/// One operation at a time: a check or an install holds `busy`, and the other waits
/// its turn (it is refused, not queued).
///
/// An automatic install downloads in the background, but not on a metered or Low Data
/// Mode connection. It goes in only when automatic installs are on and DayScribe has
/// been idle for `UpdateTiming.settle`. An install the user asked for goes in as soon as
/// DayScribe is idle. Either way it waits, staged and verified, while a note is being
/// recorded, transcribed or written, or while a recording waits in `Pending/`. The last
/// look at the gate, and the hold that stops a new recording, happen on the main actor
/// with nothing awaited between them and the swap.
@MainActor
final class Updater {
    enum State: Equatable {
        case idle, checking, upToDate, available(AppVersion)
        case downloading(AppVersion, received: Int64, total: Int64?)
        case ready(AppVersion), installing(AppVersion), failed(String)
    }

    private(set) var state: State = .idle { didSet { if state != oldValue { onChange?() } } }
    private(set) var lastChecked: Date? { didSet { defaults.set(lastChecked, forKey: Self.lastCheckKey) } }
    /// A newer release found by the last check.
    private(set) var pending: ReleaseInfo?
    /// A newer release downloaded and verified, waiting for its moment (or a click).
    private(set) var staged: UpdateInstaller.Staged?
    /// A check or an install is running.
    private(set) var busy = false
    /// The user asked for the staged update: it goes in as soon as DayScribe is idle,
    /// whatever the automatic setting says.
    private(set) var userAsked = false
    /// A download the user started is running: the progress window is up.
    private(set) var showsProgress = false { didSet { if showsProgress != oldValue { onChange?() } } }
    /// An automatic download held back by a metered or Low Data Mode connection.
    private(set) var waitingForNetwork = false

    static let lastCheckKey = "lastUpdateCheck"
    let current: AppVersion?
    var onChange: (() -> Void)?
    private let defaults: UserDefaults
    private let backend: UpdateBackend
    private let prompts: UpdatePrompts
    private let gate: InstallGate
    private let network: NetworkConditions
    var autoCheck: () -> Bool
    var autoInstall: () -> Bool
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
    }

    /// The app's own updater: GitHub, the real installer, alerts, the recording manager.
    static func live(settings: UpdateSettings, gate: InstallGate) -> Updater {
        let current = AppVersion(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
        return Updater(backend: LiveUpdateBackend(current: current), prompts: AlertPrompts(), gate: gate,
                       network: NetworkWatcher.shared, current: current,
                       autoCheck: { settings.autoCheck },
                       autoInstall: { settings.autoCheck && settings.autoInstall })
    }

    var statusText: String {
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
            if userAsked { return "Version \(v) installs once the current note is saved" }
            return autoInstall() ? "Version \(v) installs after five idle minutes" : "Version \(v) is ready to install"
        case .failed(let why): return "Update failed: \(why)"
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
        // Every minute: put a staged update in if the moment allows; resume a download
        // held back by the connection; otherwise, is a daily check due?
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.tick() }
        }
        // At launch, once the model has had time to load.
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in
            guard let self, self.autoCheck() else { return }
            Task { await self.check(userInitiated: false) }
        }
    }

    func tick() async {
        guard !busy else { return }
        if staged != nil {
            await commitIfAllowed(userInitiated: false)
        } else if waitingForNetwork, let release = pending, autoInstall() {
            await install(release, userInitiated: false)
        } else if autoCheck(), UpdateTiming.checkIsDue(last: lastChecked, now: Date()) {
            await check(userInitiated: false)
        }
    }

    /// The recording manager changed state. An install the user asked for goes in as
    /// soon as the note in hand is saved, rather than at the next minute.
    func gateChanged() {
        guard staged != nil, userAsked, !busy, gate.isIdle else { return }
        Task { await commitIfAllowed(userInitiated: false) }
    }

    // MARK: Check

    /// "Check for Updates…" passes `userInitiated` and gets an answer either way.
    func check(userInitiated: Bool) async {
        if staged != nil {
            // Already downloaded and verified: offer it rather than fetch again.
            if userInitiated, !busy, let release = pending,
               prompts.offer(release, current: current, metered: false) {
                await commitIfAllowed(userInitiated: true)
            }
            return
        }
        guard !busy else {
            if userInitiated {
                if case .downloading = state {
                    showsProgress = true   // show the download already running
                } else {
                    prompts.inform("An update check or install is already running.", "Try again in a moment.")
                }
            }
            return
        }
        busy = true
        state = .checking
        var offerNow: ReleaseInfo?
        do {
            let release = try await backend.fetchRelease()
            lastChecked = Date()
            if let current, release.version > current {
                pending = release
                state = .available(release.version)
                if userInitiated { offerNow = release }
            } else {
                pending = nil
                state = .upToDate
                if userInitiated {
                    prompts.inform("DayScribe is up to date.",
                                   "You have \(current?.description ?? "this version"), and there is no newer release.")
                }
            }
        } catch {
            if !userInitiated { lastChecked = Date() }  // don't retry a failing feed every minute
            state = .failed(error.localizedDescription)
            if userInitiated { prompts.inform("Couldn't check for updates.", error.localizedDescription) }
        }
        busy = false

        if let release = offerNow {
            if prompts.offer(release, current: current, metered: network.isMeteredOrLowData) {
                await install(release, userInitiated: true)
            }
        } else if let release = pending, !userInitiated, autoInstall() {
            // Download and verify now; the swap waits for its moment.
            await install(release, userInitiated: false)
        }
    }

    // MARK: Install

    /// "Install … and Relaunch" from the menu.
    func installPending() async {
        if staged != nil { await commitIfAllowed(userInitiated: true); return }
        guard let pending else { return }
        await install(pending, userInitiated: true)
    }

    /// Downloads, verifies and stages `release`, then commits it if allowed.
    func install(_ release: ReleaseInfo, userInitiated: Bool) async {
        guard !busy, staged == nil else { return }
        if !userInitiated, network.isMeteredOrLowData {
            waitingForNetwork = true
            state = .available(release.version)
            return
        }
        busy = true
        waitingForNetwork = false
        if userInitiated { showsProgress = true }
        let s: UpdateInstaller.Staged
        do {
            try backend.checkReplaceable()
            state = .downloading(release.version, received: 0, total: release.diskImageSize)
            let backend = self.backend, current = self.current, version = release.version
            let task = Task { @MainActor [weak self] in
                try await backend.prepare(release, current: current, avoidMetered: !userInitiated) { received, total in
                    Task { @MainActor in self?.progressed(version, received, total) }
                }
            }
            preparing = task
            s = try await task.value
            preparing = nil
        } catch {
            preparing = nil
            busy = false
            showsProgress = false
            if error is CancellationError {
                // The user cancelled, or DayScribe is quitting: nothing is left behind.
                state = .available(release.version)
                return
            }
            if (error as? UpdateInstaller.Failure) == .meteredNetwork, !userInitiated {
                waitingForNetwork = true
                state = .available(release.version)
                return
            }
            fail(error, userInitiated: userInitiated)
            return
        }
        staged = s
        state = .ready(s.version)
        busy = false
        showsProgress = false
        await commitIfAllowed(userInitiated: userInitiated)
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

    /// Puts the staged update in, in this order:
    /// 1. a first look at the gate, so a busy minute costs nothing;
    /// 2. the slow re-verification of the staged app;
    /// 3. the final go-ahead on the main actor: idle (and, for an automatic install,
    ///    automatic installs on and settled), and new recordings held off. Nothing slow
    ///    comes after it;
    /// 4. the exchange, then the relaunch.
    /// If the final go-ahead refuses, the verified update stays staged for later.
    func commitIfAllowed(userInitiated: Bool) async {
        guard let s = staged, !busy else { return }
        if userInitiated { userAsked = true }
        func allowed() -> Bool {
            UpdateTiming.mayInstall(idle: gate.isIdle, idleFor: gate.idleFor, userAsked: userAsked, autoInstall: autoInstall())
        }
        guard allowed() else {
            state = .ready(s.version)
            if userInitiated {
                prompts.inform("DayScribe \(s.version) will install once the current note is saved.",
                               "Nothing is replaced while a note is being recorded, transcribed or written. DayScribe reopens by itself afterwards.")
            }
            return
        }
        busy = true
        state = .installing(s.version)
        do {
            try await backend.reverify(s)
        } catch {
            busy = false
            backend.discard(s, committed: false)
            staged = nil
            fail(error, userInitiated: userAsked)
            userAsked = false
            return
        }
        guard staged == s else { busy = false; return }  // discarded meanwhile (quitting)
        guard allowed(), gate.holdForInstall() else {
            busy = false
            state = .ready(s.version)
            return
        }
        do {
            try backend.swap(s)
        } catch {
            gate.releaseHold()
            busy = false
            backend.discard(s, committed: false)
            staged = nil
            fail(error, userInitiated: userAsked)
            userAsked = false
            return
        }
        backend.discard(s, committed: true)
        staged = nil
        NSLog("DayScribe: installed %@, relaunching", s.version.description)
        do {
            try backend.relaunch()
        } catch {
            // The new version is in place; this process is still the old one.
            gate.releaseHold()
            busy = false
            userAsked = false
            pending = nil
            state = .failed("Version \(s.version) is installed, but DayScribe couldn't reopen itself. Quit DayScribe and open it again.")
            prompts.inform("DayScribe \(s.version) is installed.", "DayScribe couldn't reopen itself: quit it from the menu and open it again. (\(error.localizedDescription))")
        }
    }

    private func fail(_ error: Error, userInitiated: Bool) {
        state = .failed(error.localizedDescription)
        NSLog("DayScribe: update failed: %@", error.localizedDescription)
        // An automatic install that can't happen stops trying until the next check.
        pending = nil
        if userInitiated { prompts.inform("The update wasn't installed.", error.localizedDescription) }
    }

    /// At quit: stops a download (its files are removed) and removes a staged update
    /// that never went in. A downloaded update is not kept between launches.
    func shutdown() async {
        timer?.invalidate()
        if let preparing {
            preparing.cancel()
            _ = await preparing.result
        }
        if let staged { backend.discard(staged, committed: false) }
        staged = nil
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
        let installer = self.installer, app = self.app
        return try await Self.cancellable {
            try await installer.prepare(release, over: app, current: current, avoidMetered: avoidMetered, progress: progress)
        }
    }

    func reverify(_ staged: UpdateInstaller.Staged) async throws {
        let installer = self.installer
        try await Self.cancellable { try installer.reverify(staged) }
    }

    func swap(_ staged: UpdateInstaller.Staged) throws { try installer.swap(staged) }

    func discard(_ staged: UpdateInstaller.Staged, committed: Bool) {
        UpdateInstaller.discard(staged, committed: committed)
    }

    func checkReplaceable() throws { try UpdateInstaller.checkReplaceable(app) }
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

    func offer(_ release: ReleaseInfo, current: AppVersion?, metered: Bool) -> Bool {
        let a = NSAlert()
        a.messageText = "DayScribe \(release.version) is available."
        let size = release.diskImageSize.map { " The download is about \(UpdateSpace.format($0))." } ?? ""
        let connection = metered ? " You're on a metered or Low Data Mode connection." : ""
        a.informativeText = "You have \(current?.description ?? "an older version").\(size)\(connection)"
            + " Installing replaces this copy and reopens DayScribe, once no note is being recorded or transcribed."
            + " Your notes and recordings stay where they are, and transcription stays on this Mac."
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
