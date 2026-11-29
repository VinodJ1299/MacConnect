import Foundation
import Observation

/// Persistent local preferences for MacConnect on macOS.
@MainActor
@Observable
public final class SettingsStore {
    private enum Keys {
        static let autoDiscovery = "macconnect.autoDiscoveryEnabled"
        static let adbPath = "macconnect.adbExecutablePath"
        static let scrcpyPath = "macconnect.scrcpyExecutablePath"
        static let launchAtLogin = "macconnect.launchAtLoginHint"
    }

    private let defaults: UserDefaults

    public var autoDiscoveryEnabled: Bool {
        didSet { defaults.set(autoDiscoveryEnabled, forKey: Keys.autoDiscovery) }
    }

    public var adbExecutablePath: String {
        didSet { defaults.set(adbExecutablePath, forKey: Keys.adbPath) }
    }

    public var scrcpyExecutablePath: String {
        didSet { defaults.set(scrcpyExecutablePath, forKey: Keys.scrcpyPath) }
    }

    public var launchAtLoginHint: Bool {
        didSet { defaults.set(launchAtLoginHint, forKey: Keys.launchAtLogin) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if defaults.object(forKey: Keys.autoDiscovery) == nil {
            self.autoDiscoveryEnabled = true
        } else {
            self.autoDiscoveryEnabled = defaults.bool(forKey: Keys.autoDiscovery)
        }
        self.adbExecutablePath = defaults.string(forKey: Keys.adbPath) ?? "/opt/homebrew/bin/adb"
        self.scrcpyExecutablePath = defaults.string(forKey: Keys.scrcpyPath) ?? "/opt/homebrew/bin/scrcpy"
        self.launchAtLoginHint = defaults.bool(forKey: Keys.launchAtLogin)
    }

    public var adbExists: Bool {
        FileManager.default.isExecutableFile(atPath: adbExecutablePath)
    }

    public var scrcpyExists: Bool {
        FileManager.default.isExecutableFile(atPath: scrcpyExecutablePath)
    }
}
