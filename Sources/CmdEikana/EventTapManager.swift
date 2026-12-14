import Cocoa
import os.lock

struct TapDiagnostics {
    var isTrusted: Bool = false
    var isTapActive: Bool = false
    var switchCountEnglish: Int = 0
    var switchCountJapanese: Int = 0
    var recoveryCount: Int = 0
    var lastRecoveryReason: String = "起動時"
    var lastWakeDate: Date? = nil
}

final class EventTapManager {
    static let shared = EventTapManager()

    private static let leftCommandKeyCode: Int64  = 55 // 0x37 kVK_Command
    private static let rightCommandKeyCode: Int64 = 54 // 0x36 kVK_RightCommand

    private static let nxDeviceLeftCmdMask: UInt64  = 0x0000_0008
    private static let nxDeviceRightCmdMask: UInt64 = 0x0000_0010

    private static let nonCommandModifiers: CGEventFlags = [
        .maskShift,
        .maskControl,
        .maskAlternate,
        .maskSecondaryFn
    ]

    // Fast lock-protected config snapshot read by the real-time event tap thread
    private struct ConfigSnapshot {
        var isEnabled: Bool = true
        var isCurrentAppExcluded: Bool = false
        var maxHoldDuration: Double = 0.8
        var switchMethod: SwitchMethod = .virtualKey
        var keyMappingMode: KeyMappingMode = .toggle
    }

    private var configLock = os_unfair_lock_s()
    private var configSnapshot = ConfigSnapshot()

    private var diagLock = os_unfair_lock_s()
    private var _diagnostics = TapDiagnostics()

    var diagnostics: TapDiagnostics {
        os_unfair_lock_lock(&diagLock)
        defer { os_unfair_lock_unlock(&diagLock) }
        return _diagnostics
    }

    /// Called on main queue whenever status (trusted / tap active / counts) changes
    var onStatusChanged: (() -> Void)?

    // Dedicated high-priority EventTap thread & RunLoop (owned exclusively by tapThread)
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private let tapRunLoopReady = DispatchSemaphore(value: 0)

    // State accessed ONLY on tapThread
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var pendingKeyCode: Int64?
    private var pressUptime: TimeInterval = 0
    private var cancelledUntilAllModifiersUp: Bool = false

    // Main-thread watchdog & observers
    private var watchdogTimer: Timer?
    private var scheduledRecoveryWorkItems: [DispatchWorkItem] = []

    private init() {}

    // MARK: - Lifecycle

    func start() {
        refreshConfigSnapshot()
        setupSystemObservers()
        startTapThread()
        tapRunLoopReady.wait()

        let trusted = AXIsProcessTrusted()
        updateDiagnostics { $0.isTrusted = trusted }

        if trusted {
            performOnTapThread { [weak self] in
                self?.rebuildTapOnTapThread(reason: "起動時")
            }
        }

        startWatchdogTimer()
        notifyStatusChanged()
    }

    func refreshConfigSnapshot() {
        let settings = Settings.shared
        let frontBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let excluded = !frontBundleID.isEmpty && settings.excludedBundleIDs.contains(frontBundleID)

        let snap = ConfigSnapshot(
            isEnabled: settings.isEnabled,
            isCurrentAppExcluded: excluded,
            maxHoldDuration: settings.maxHoldDuration,
            switchMethod: settings.switchMethod,
            keyMappingMode: settings.keyMappingMode
        )

        os_unfair_lock_lock(&configLock)
        configSnapshot = snap
        os_unfair_lock_unlock(&configLock)

        if !snap.isEnabled {
            performOnTapThread { [weak self] in
                self?.pendingKeyCode = nil
            }
        }
    }

    func forceReconnect(reason: String = "手動再接続") {
        let trusted = AXIsProcessTrusted()
        updateDiagnostics { $0.isTrusted = trusted }
        guard trusted else {
            notifyStatusChanged()
            return
        }
        performOnTapThread { [weak self] in
            self?.rebuildTapOnTapThread(reason: reason)
        }
    }

    // MARK: - Dedicated Real-Time EventTap Thread

    private func startTapThread() {
        let thread = Thread { [weak self] in
            guard let self = self else { return }
            let rl = CFRunLoopGetCurrent()!
            self.tapRunLoop = rl

            // Keep RunLoop alive indefinitely even while waiting for Accessibility permission or during rebuilds
            let keepAlivePort = Port()
            RunLoop.current.add(keepAlivePort, forMode: .common)

            self.tapRunLoopReady.signal()
            CFRunLoopRun()
        }
        thread.name = "com.local.cmdeikana.eventtap"
        thread.qualityOfService = .userInteractive
        self.tapThread = thread
        thread.start()
    }

    private func performOnTapThread(_ block: @escaping () -> Void) {
        guard let rl = tapRunLoop else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(rl)
    }

    private func resetPendingStateOnTapThread() {
        pendingKeyCode = nil
        cancelledUntilAllModifiersUp = false
    }

    private func tearDownTapOnTapThread() {
        resetPendingStateOnTapThread()
        if let source = runLoopSource, let rl = tapRunLoop {
            CFRunLoopRemoveSource(rl, source, .commonModes)
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        runLoopSource = nil
        eventTap = nil
        updateDiagnostics { $0.isTapActive = false }
    }

    private func rebuildTapOnTapThread(reason: String) {
        tearDownTapOnTapThread()

        guard AXIsProcessTrusted() else {
            updateDiagnostics {
                $0.isTrusted = false
                $0.isTapActive = false
            }
            notifyStatusChanged()
            return
        }

        let mask: CGEventMask =
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let userInfo = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.eventTapCallback,
            userInfo: userInfo
        ) else {
            updateDiagnostics {
                $0.isTapActive = false
                $0.lastRecoveryReason = "\(reason) (待機中)"
            }
            notifyStatusChanged()
            return
        }

        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0),
              let rl = tapRunLoop else {
            CFMachPortInvalidate(tap)
            return
        }

        self.eventTap = tap
        self.runLoopSource = source

        // Add to .commonModes so menu tracking / modal loops never stall tap processing
        CFRunLoopAddSource(rl, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        let active = CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
        updateDiagnostics {
            $0.isTrusted = true
            $0.isTapActive = active
            if reason != "起動時" {
                $0.recoveryCount += 1
            }
            $0.lastRecoveryReason = reason
        }
        notifyStatusChanged()
    }

    // MARK: - Sleep / Wake / Session / Watchdog Resilience

    private func setupSystemObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter

        // Track frontmost app changes so we never query LaunchServices inside the real-time key callback
        wsCenter.addObserver(
            self,
            selector: #selector(handleFrontmostAppChanged),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemWillSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )

        wsCenter.addObserver(
            self,
            selector: #selector(handleSystemWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        wsCenter.addObserver(
            self,
            selector: #selector(handleScreensWake(_:)),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        wsCenter.addObserver(
            self,
            selector: #selector(handleSessionBecameActive(_:)),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )

        // Crucial on MacBook: after lid open, macOS wakes on Lock Screen first, then unlocks via Touch ID / Apple Watch
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleScreenUnlocked(_:)),
            name: NSNotification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
    }

    @objc private func handleFrontmostAppChanged() {
        refreshConfigSnapshot()
        notifyStatusChanged()
    }

    @objc private func handleSystemWillSleep() {
        performOnTapThread { [weak self] in
            self?.resetPendingStateOnTapThread()
        }
    }

    @objc private func handleSystemWake(_ note: Notification) {
        updateDiagnostics { $0.lastWakeDate = Date() }
        scheduleStagedRecovery(reason: "スリープ復帰")
    }

    @objc private func handleScreensWake(_ note: Notification) {
        scheduleStagedRecovery(reason: "画面復帰")
    }

    @objc private func handleSessionBecameActive(_ note: Notification) {
        scheduleStagedRecovery(reason: "セッション復帰")
    }

    @objc private func handleScreenUnlocked(_ note: Notification) {
        scheduleStagedRecovery(reason: "ロック解除")
    }

    /// Rebuilds the tap immediately and verifies/rebuilds at staggered intervals
    /// to survive delayed HID keyboard re-enumeration and loginwindow -> session transitions.
    private func scheduleStagedRecovery(reason: String) {
        scheduledRecoveryWorkItems.forEach { $0.cancel() }
        scheduledRecoveryWorkItems.removeAll()

        // Immediate rebuild
        performOnTapThread { [weak self] in
            self?.rebuildTapOnTapThread(reason: reason)
        }

        // Staggered post-wake checks (0.5s, 1.5s, 3.5s)
        let delays: [TimeInterval] = [0.5, 1.5, 3.5]
        for (index, delay) in delays.enumerated() {
            let item = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                self.performOnTapThread { [weak self] in
                    guard let self = self else { return }
                    if index == 0 {
                        // Force a fresh tap at +0.5s after wake/unlock so newly re-attached Apple SPI keyboard is captured
                        self.rebuildTapOnTapThread(reason: reason)
                    } else {
                        self.ensureTapHealthyOnTapThread(reason: "\(reason)確認")
                    }
                }
            }
            scheduledRecoveryWorkItems.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    private func startWatchdogTimer() {
        watchdogTimer?.invalidate()
        let timer = Timer(timeInterval: 3.0, repeats: true) { [weak self] _ in
            self?.runWatchdogCheck()
        }
        timer.tolerance = 1.0 // Power-efficient timer coalescing
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func runWatchdogCheck() {
        let trustedNow = AXIsProcessTrusted()
        let prevDiag = diagnostics
        if trustedNow != prevDiag.isTrusted {
            updateDiagnostics { $0.isTrusted = trustedNow }
            notifyStatusChanged()
        }

        guard trustedNow else {
            if prevDiag.isTapActive {
                performOnTapThread { [weak self] in
                    self?.tearDownTapOnTapThread()
                }
                notifyStatusChanged()
            }
            return
        }

        performOnTapThread { [weak self] in
            self?.ensureTapHealthyOnTapThread(reason: "自動ヘルスチェック")
        }
    }

    private func ensureTapHealthyOnTapThread(reason: String) {
        guard AXIsProcessTrusted() else { return }
        if let tap = eventTap, CFMachPortIsValid(tap) {
            if !CGEvent.tapIsEnabled(tap: tap) {
                resetPendingStateOnTapThread()
                CGEvent.tapEnable(tap: tap, enable: true)
                if CGEvent.tapIsEnabled(tap: tap) {
                    updateDiagnostics {
                        $0.isTapActive = true
                        $0.recoveryCount += 1
                        $0.lastRecoveryReason = "\(reason)(再有効化)"
                    }
                    notifyStatusChanged()
                    return
                }
                // Re-enable failed; rebuild completely
                rebuildTapOnTapThread(reason: reason)
            } else if !diagnostics.isTapActive {
                updateDiagnostics { $0.isTapActive = true }
                notifyStatusChanged()
            }
        } else {
            rebuildTapOnTapThread(reason: reason)
        }
    }

    // MARK: - Real-Time CGEventTap Callback

    private static let eventTapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo = userInfo else {
            return Unmanaged.passUnretained(event)
        }
        let manager = Unmanaged<EventTapManager>.fromOpaque(userInfo).takeUnretainedValue()
        return manager.handleTapEvent(type: type, event: event)
    }

    private func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // 1. Handle WindowServer disabling the tap
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            resetPendingStateOnTapThread()
            let reason = (type == .tapDisabledByTimeout) ? "タイムアウト自動復旧" : "入力リセット自動復旧"
            if let tap = eventTap, CFMachPortIsValid(tap) {
                CGEvent.tapEnable(tap: tap, enable: true)
                updateDiagnostics {
                    $0.recoveryCount += 1
                    $0.lastRecoveryReason = reason
                    $0.isTapActive = CGEvent.tapIsEnabled(tap: tap)
                }
            } else {
                rebuildTapOnTapThread(reason: reason)
            }
            return Unmanaged.passUnretained(event)
        }

        // 2. Ignore synthetic Eisu/Kana events posted by ourselves
        if event.getIntegerValueField(.eventSourceUserData) == InputSwitcher.syntheticEventTag {
            return Unmanaged.passUnretained(event)
        }

        // 3. Snapshot config with unfair lock (nanosecond read, zero allocations)
        os_unfair_lock_lock(&configLock)
        let config = configSnapshot
        os_unfair_lock_unlock(&configLock)

        guard config.isEnabled && !config.isCurrentAppExcluded else {
            pendingKeyCode = nil
            return Unmanaged.passUnretained(event)
        }

        // 4. State machine for high-precision solo Left/Right Command detection
        let flags = event.flags
        let hasOtherMods = !flags.intersection(Self.nonCommandModifiers).isEmpty
        let anyModifierHeld = flags.contains(.maskCommand) || hasOtherMods

        switch type {
        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let rawFlags = flags.rawValue

            if keyCode == Self.leftCommandKeyCode || keyCode == Self.rightCommandKeyCode {
                let cmdDown = flags.contains(.maskCommand)
                let bothCmdsDown = (rawFlags & (Self.nxDeviceLeftCmdMask | Self.nxDeviceRightCmdMask))
                    == (Self.nxDeviceLeftCmdMask | Self.nxDeviceRightCmdMask)

                if cmdDown {
                    if cancelledUntilAllModifiersUp || bothCmdsDown || hasOtherMods || pendingKeyCode != nil {
                        // Multi-modifier chord or one of two held Commands released while another remains held
                        pendingKeyCode = nil
                        cancelledUntilAllModifiersUp = true
                    } else {
                        pendingKeyCode = keyCode
                        pressUptime = ProcessInfo.processInfo.systemUptime
                    }
                } else {
                    // All Command keys are now released!
                    if !cancelledUntilAllModifiersUp,
                       let pending = pendingKeyCode,
                       pending == keyCode,
                       !hasOtherMods {
                        let elapsed = ProcessInfo.processInfo.systemUptime - pressUptime
                        if config.maxHoldDuration <= 0 || elapsed <= config.maxHoldDuration {
                            switch config.keyMappingMode {
                            case .toggle:
                                InputSwitcher.shared.toggleInput(method: config.switchMethod) { [weak self] target in
                                    self?.updateDiagnostics {
                                        if target == .english {
                                            $0.switchCountEnglish += 1
                                        } else {
                                            $0.switchCountJapanese += 1
                                        }
                                    }
                                }
                            case .split:
                                let target: TargetInputMode = (keyCode == Self.leftCommandKeyCode) ? .english : .japanese
                                InputSwitcher.shared.switchInput(to: target, method: config.switchMethod)
                                updateDiagnostics {
                                    if target == .english {
                                        $0.switchCountEnglish += 1
                                    } else {
                                        $0.switchCountJapanese += 1
                                    }
                                }
                            }
                        }
                    }
                    pendingKeyCode = nil
                    if !hasOtherMods {
                        cancelledUntilAllModifiersUp = false
                    }
                }
            } else {
                // Any other modifier key (Shift, Control, Option, Fn, CapsLock) changed -> cancel
                pendingKeyCode = nil
                cancelledUntilAllModifiersUp = anyModifierHeld
            }

        case .keyDown:
            // User pressed a shortcut (e.g. Cmd+C, Cmd+Space, Cmd+Tab) -> cancel solo tap
            pendingKeyCode = nil
            if anyModifierHeld {
                cancelledUntilAllModifiersUp = true
            }

        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            // User performed Cmd+Click -> cancel solo tap
            pendingKeyCode = nil
            if anyModifierHeld {
                cancelledUntilAllModifiersUp = true
            }

        case .scrollWheel:
            // Ignore trackpad coasting inertia (momentumPhase != 0) so tapping Cmd right after scrolling still works!
            // Cancel only on active finger/wheel scrolling (e.g. Cmd+Scroll zoom).
            let momentumPhase = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
            if momentumPhase == 0 {
                pendingKeyCode = nil
                if anyModifierHeld {
                    cancelledUntilAllModifiersUp = true
                }
            }

        default:
            break
        }

        return Unmanaged.passUnretained(event)
    }

    // MARK: - Helpers

    private func updateDiagnostics(_ mutate: (inout TapDiagnostics) -> Void) {
        os_unfair_lock_lock(&diagLock)
        mutate(&_diagnostics)
        os_unfair_lock_unlock(&diagLock)
    }

    private func notifyStatusChanged() {
        DispatchQueue.main.async { [weak self] in
            self?.onStatusChanged?()
        }
    }
}
