import Cocoa
import Carbon

enum TargetInputMode {
    case english
    case japanese
}

final class InputSwitcher {
    static let shared = InputSwitcher()

    /// Magic tag so our CGEventTap immediately recognizes and ignores synthetic events we posted.
    static let syntheticEventTag: Int64 = 0x4549_4B4E // "EIKN"

    private static let keyCodeJISEisu: CGKeyCode = 0x66 // 102 (kVK_JIS_Eisu)
    private static let keyCodeJISKana: CGKeyCode = 0x68 // 104 (kVK_JIS_Kana)

    private let postQueue = DispatchQueue(
        label: "com.local.cmdeikana.keypost",
        qos: .userInteractive
    )

    private init() {}

    func switchInput(to mode: TargetInputMode, method: SwitchMethod) {
        switch method {
        case .virtualKey:
            let virtualKey: CGKeyCode = (mode == .english) ? Self.keyCodeJISEisu : Self.keyCodeJISKana
            postQueue.async {
                Self.postCleanKeyTap(virtualKey: virtualKey)
            }
        case .tisDirect:
            // Carbon TIS APIs strictly require execution on the main thread on modern macOS.
            DispatchQueue.main.async {
                Self.selectTISInputSource(mode: mode)
            }
        }
    }

    func toggleInput(method: SwitchMethod, completion: ((TargetInputMode) -> Void)? = nil) {
        // Carbon TIS APIs strictly require execution on the main thread.
        DispatchQueue.main.async { [weak self] in
            let target: TargetInputMode = Self.isCurrentInputJapanese() ? .english : .japanese
            self?.switchInput(to: target, method: method)
            completion?(target)
        }
    }

    static func isCurrentInputJapanese() -> Bool {
        guard let current = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else {
            return false
        }
        let sourceID = TISGetInputSourceProperty(current, kTISPropertyInputSourceID)
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""
        let modeID = TISGetInputSourceProperty(current, kTISPropertyInputModeID)
            .map { Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String } ?? ""

        if sourceID.localizedCaseInsensitiveContains("Roman")
            || sourceID.localizedCaseInsensitiveContains("Alphanumeric")
            || modeID.localizedCaseInsensitiveContains("Roman") {
            return false
        }

        if sourceID.localizedCaseInsensitiveContains("Japanese")
            || sourceID.localizedCaseInsensitiveContains("Kotoeri")
            || sourceID.localizedCaseInsensitiveContains("ATOK")
            || modeID.localizedCaseInsensitiveContains("Japanese") {
            return true
        }

        return false
    }

    private static func postCleanKeyTap(virtualKey: CGKeyCode) {
        // Use .privateState so any lingering physical Command flag in HID state never pollutes Eisu/Kana.
        let source = CGEventSource(stateID: .privateState)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: virtualKey, keyDown: false) else {
            return
        }

        // Explicitly clear all modifier flags so apps never see Cmd+Eisu or Cmd+Kana.
        keyDown.flags = []
        keyUp.flags = []

        keyDown.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        keyUp.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
    }

    private static func selectTISInputSource(mode: TargetInputMode) {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsSelectCapable: true
        ]
        guard let listRef = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
            return
        }

        for source in listRef {
            guard let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { continue }
            let sourceID = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String

            switch mode {
            case .english:
                if sourceID == "com.apple.keylayout.ABC"
                    || sourceID == "com.apple.keylayout.US"
                    || sourceID.localizedCaseInsensitiveContains("Roman")
                    || sourceID.localizedCaseInsensitiveContains("Alphanumeric") {
                    TISSelectInputSource(source)
                    return
                }
            case .japanese:
                if sourceID.localizedCaseInsensitiveContains("Japanese") &&
                    !sourceID.localizedCaseInsensitiveContains("Roman") &&
                    (sourceID.localizedCaseInsensitiveContains("Hiragana")
                     || sourceID.localizedCaseInsensitiveContains("RomajiTyping")
                     || sourceID.localizedCaseInsensitiveContains("KanaTyping")
                     || sourceID.localizedCaseInsensitiveContains("ATOK")
                     || sourceID.localizedCaseInsensitiveContains("Google")) {
                    TISSelectInputSource(source)
                    return
                }
            }
        }
    }

    /// Helper to check whether any Japanese input source is enabled on this Mac.
    static func hasJapaneseInputSource() -> Bool {
        let filter: [CFString: Any] = [
            kTISPropertyInputSourceCategory: kTISCategoryKeyboardInputSource as Any,
            kTISPropertyInputSourceIsEnabled: true
        ]
        guard let listRef = TISCreateInputSourceList(filter as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource] else {
            return true
        }
        for source in listRef {
            if let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) {
                let sourceID = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
                if sourceID.localizedCaseInsensitiveContains("Japanese")
                    || sourceID.localizedCaseInsensitiveContains("Kotoeri")
                    || sourceID.localizedCaseInsensitiveContains("GoogleJapaneseInput")
                    || sourceID.localizedCaseInsensitiveContains("ATOK") {
                    return true
                }
            }
        }
        return false
    }
}
