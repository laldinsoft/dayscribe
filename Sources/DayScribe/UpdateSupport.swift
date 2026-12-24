import Foundation
import Network

/// The two update switches, kept in the app's preferences
/// (`~/Library/Preferences/com.laldinsoft.dayscribe.plist`) with the time of the last
/// check. Both are on until the user turns them off in the menu.
@MainActor
final class UpdateSettings {
    static let autoCheckKey = "autoCheckUpdates"
    static let autoInstallKey = "autoInstallUpdates"
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        defaults.register(defaults: [Self.autoCheckKey: true, Self.autoInstallKey: true])
    }

    var autoCheck: Bool {
        get { defaults.bool(forKey: Self.autoCheckKey) }
        set { defaults.set(newValue, forKey: Self.autoCheckKey) }
    }

    /// Only acts while `autoCheck` is on.
    var autoInstall: Bool {
        get { defaults.bool(forKey: Self.autoInstallKey) }
        set { defaults.set(newValue, forKey: Self.autoInstallKey) }
    }
}

/// Watches the current network path, so automatic downloads can skip metered and Low
/// Data Mode connections. Reading it never touches the network.
final class NetworkWatcher: NetworkConditions, @unchecked Sendable {
    static let shared = NetworkWatcher()
    private let monitor = NWPathMonitor()
    private let lock = NSLock()
    private var metered = false

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let m = path.isExpensive || path.isConstrained
            self.lock.withLock { self.metered = m }
        }
        monitor.start(queue: DispatchQueue(label: "com.laldinsoft.dayscribe.network-path"))
    }

    var isMeteredOrLowData: Bool { lock.withLock { metered } }
}
