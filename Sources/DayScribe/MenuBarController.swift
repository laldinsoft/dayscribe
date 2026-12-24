import AppKit
import DayScribeCore

@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let title = NSMenuItem(title: "DayScribe", action: nil, keyEquivalent: "")
    private let record = NSMenuItem(title: "Start Recording", action: nil, keyEquivalent: "")
    private let errorItem = NSMenuItem(title: "Show Last Error…", action: nil, keyEquivalent: "")
    private let quit = NSMenuItem(title: "Quit DayScribe", action: nil, keyEquivalent: "q")
    private let login = NSMenuItem(title: "Launch at Login", action: nil, keyEquivalent: "")
    private let checkUpdates = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")
    private let installUpdate = NSMenuItem(title: "Install Update", action: nil, keyEquivalent: "")
    private let updates = NSMenuItem(title: "Updates", action: nil, keyEquivalent: "")
    private let updateStatus = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let autoCheck = NSMenuItem(title: "Check Automatically", action: nil, keyEquivalent: "")
    private let autoInstall = NSMenuItem(title: "Install Automatically", action: nil, keyEquivalent: "")
    private var installing = false
    var onToggle: (() -> Void)?
    var onOpenToday: (() -> Void)?
    var onOpenFolder: (() -> Void)?
    var onShowError: (() -> Void)?
    var onQuit: (() -> Void)?
    var onToggleLogin: (() -> Void)?
    var onOpenMenu: (() -> Void)?
    var onCheckForUpdates: (() -> Void)?
    /// Called with the version the item showed when it was chosen.
    var onInstallUpdate: ((AppVersion?) -> Void)?
    var onToggleAutoCheck: (() -> Void)?
    var onToggleAutoInstall: (() -> Void)?

    /// The words beside the update check: update checks and downloads are the only thing
    /// that goes online; DayScribe sends no audio or notes, and transcription never does.
    static let localNote = "DayScribe sends no audio or notes. Transcription stays on this Mac."
    static let onlineNote = "Update checks and downloads use only DayScribe’s releases on GitHub."

    override init() {
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())
        record.target = self
        record.action = #selector(toggle)
        // The Carbon registration handles the shortcut, including when this menu is closed.
        record.title = "Start Recording  ⌃⌥N"
        menu.addItem(record)
        let today = NSMenuItem(title: "Open Today’s Notes", action: #selector(openToday), keyEquivalent: "")
        today.target = self
        menu.addItem(today)
        let folder = NSMenuItem(title: "Open Notes Folder", action: #selector(openFolder), keyEquivalent: "")
        folder.target = self
        menu.addItem(folder)
        errorItem.target = self
        errorItem.action = #selector(showError)
        errorItem.isHidden = true
        menu.addItem(errorItem)
        menu.addItem(.separator())
        login.target = self
        login.action = #selector(toggleLogin)
        menu.addItem(login)
        checkUpdates.target = self
        checkUpdates.action = #selector(checkForUpdates)
        checkUpdates.toolTip = "\(Self.onlineNote) \(Self.localNote)"
        menu.addItem(checkUpdates)
        installUpdate.target = self
        installUpdate.action = #selector(installUpdateClicked(_:))
        installUpdate.isHidden = true
        menu.addItem(installUpdate)
        let sub = NSMenu()
        sub.autoenablesItems = false
        updateStatus.isEnabled = false
        sub.addItem(updateStatus)
        sub.addItem(.separator())
        autoCheck.target = self
        autoCheck.action = #selector(toggleAutoCheck)
        sub.addItem(autoCheck)
        autoInstall.target = self
        autoInstall.action = #selector(toggleAutoInstall)
        sub.addItem(autoInstall)
        sub.addItem(.separator())
        for line in [Self.onlineNote, Self.localNote] {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            sub.addItem(item)
        }
        updates.submenu = sub
        menu.addItem(updates)
        menu.addItem(.separator())
        quit.target = self
        quit.action = #selector(quitApp)
        menu.addItem(quit)
        item.menu = menu
        update(state: .loading, hasError: false)
    }

    func updateLoginItem(enabled: Bool, requiresApproval: Bool) {
        login.state = enabled ? .on : (requiresApproval ? .mixed : .off)
        login.title = requiresApproval ? "Launch at Login — Approval Needed…" : "Launch at Login"
    }

    func menuWillOpen(_ menu: NSMenu) { onOpenMenu?() }

    func update(state: RecordingState, hasError: Bool, installing: Bool = false) {
        let label: String
        let symbol: String
        switch state {
        case _ where installing: label = "Installing update…"; symbol = "arrow.down.circle"
        case .loading: label = "Loading local model…"; symbol = "hourglass"
        case .idle: label = "Ready"; symbol = "mic"
        case .requestingPermission: label = "Waiting for microphone…"; symbol = "mic.badge.plus"
        case .recording: label = "Recording…"; symbol = "record.circle.fill"
        case .transcribing: label = "Transcribing…"; symbol = "ellipsis.circle"
        case .error: label = "Needs attention"; symbol = "exclamationmark.triangle"
        }
        self.installing = installing
        title.title = "DayScribe — \(label)"
        item.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "DayScribe: \(label)")
        item.button?.contentTintColor = state == .recording ? .systemRed : nil
        item.button?.toolTip = "DayScribe: \(label) · Control–Option–N"
        item.button?.setAccessibilityLabel("DayScribe: \(label)")
        record.title = state == .recording ? "Stop Recording  ⌃⌥N" : "Start Recording  ⌃⌥N"
        record.isEnabled = !installing && [.idle, .error, .recording].contains(state)
        quit.isEnabled = !installing && [.idle, .error].contains(state)
        quit.toolTip = quit.isEnabled ? nil : "Finish recording and transcription before quitting."
        errorItem.isHidden = !hasError
    }

    /// The update items: the status line, the two switches, and "Install X and
    /// Relaunch" when a newer version is known.
    func updateUpdates(status: String, autoCheck: Bool, autoInstall: Bool, installable: String?, busy: Bool) {
        updateStatus.title = status
        self.autoCheck.state = autoCheck ? .on : .off
        self.autoInstall.state = autoCheck && autoInstall ? .on : .off
        self.autoInstall.isEnabled = autoCheck
        installUpdate.representedObject = installable
        if let installable {
            installUpdate.title = "Install \(installable) and Relaunch"
            installUpdate.isHidden = false
            installUpdate.isEnabled = !busy && !installing
        } else {
            installUpdate.isHidden = true
        }
    }

    @objc private func toggle() { onToggle?() }
    @objc private func openToday() { onOpenToday?() }
    @objc private func openFolder() { onOpenFolder?() }
    @objc private func showError() { onShowError?() }
    @objc private func quitApp() { onQuit?() }
    @objc private func toggleLogin() { onToggleLogin?() }
    @objc private func checkForUpdates() { onCheckForUpdates?() }
    @objc private func installUpdateClicked(_ sender: NSMenuItem) {
        onInstallUpdate?((sender.representedObject as? String).flatMap(AppVersion.init))
    }
    @objc private func toggleAutoCheck() { onToggleAutoCheck?() }
    @objc private func toggleAutoInstall() { onToggleAutoInstall?() }
}
