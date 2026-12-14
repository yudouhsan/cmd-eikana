import Foundation

enum SwitchMethod: String, CaseIterable {
    case virtualKey = "virtualKey"   // Send kVK_JIS_Eisu (102) / kVK_JIS_Kana (104) - Recommended
    case tisDirect  = "tisDirect"    // Use TISSelectInputSource directly
}

enum KeyMappingMode: String, CaseIterable {
    case toggle = "toggle"           // Either Left or Right Cmd toggles English <-> Japanese
    case split  = "split"            // Left Cmd -> English, Right Cmd -> Japanese
}

final class Settings {
    static let shared = Settings()

    private let defaults = UserDefaults.standard

    private enum Keys {
        static let isEnabled = "isEnabled"
        static let maxHoldDuration = "maxHoldDuration"
        static let excludedBundleIDs = "excludedBundleIDs"
        static let switchMethod = "switchMethod"
        static let keyMappingMode = "keyMappingMode"
    }

    var onChange: (() -> Void)?

    private init() {
        defaults.register(defaults: [
            Keys.isEnabled: true,
            Keys.maxHoldDuration: 0.8, // 0.8s prevents accidental switch when holding Cmd thinking of a shortcut (0 = unlimited)
            Keys.excludedBundleIDs: [String](),
            Keys.switchMethod: SwitchMethod.virtualKey.rawValue,
            Keys.keyMappingMode: KeyMappingMode.toggle.rawValue
        ])
    }

    var isEnabled: Bool {
        get { defaults.bool(forKey: Keys.isEnabled) }
        set {
            defaults.set(newValue, forKey: Keys.isEnabled)
            onChange?()
        }
    }

    /// Maximum hold duration in seconds for a solo Command tap to trigger switching.
    /// `0` means unlimited (any hold duration triggers as long as no other key/click occurred).
    var maxHoldDuration: Double {
        get { defaults.double(forKey: Keys.maxHoldDuration) }
        set {
            defaults.set(newValue, forKey: Keys.maxHoldDuration)
            onChange?()
        }
    }

    var excludedBundleIDs: Set<String> {
        get {
            let list = defaults.stringArray(forKey: Keys.excludedBundleIDs) ?? []
            return Set(list)
        }
        set {
            defaults.set(Array(newValue).sorted(), forKey: Keys.excludedBundleIDs)
            onChange?()
        }
    }

    var switchMethod: SwitchMethod {
        get {
            guard let raw = defaults.string(forKey: Keys.switchMethod),
                  let method = SwitchMethod(rawValue: raw) else {
                return .virtualKey
            }
            return method
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.switchMethod)
            onChange?()
        }
    }

    var keyMappingMode: KeyMappingMode {
        get {
            guard let raw = defaults.string(forKey: Keys.keyMappingMode),
                  let mode = KeyMappingMode(rawValue: raw) else {
                return .toggle
            }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Keys.keyMappingMode)
            onChange?()
        }
    }

    func toggleExcluded(bundleID: String) {
        var current = excludedBundleIDs
        if current.contains(bundleID) {
            current.remove(bundleID)
        } else {
            current.insert(bundleID)
        }
        excludedBundleIDs = current
    }
}
