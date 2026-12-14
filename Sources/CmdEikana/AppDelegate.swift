import Cocoa
import ApplicationServices
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var lastExternalApp: NSRunningApplication?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Track last active non-self app so clicking our menu item still shows the target app accurately
        if let front = NSWorkspace.shared.frontmostApplication,
           front.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = front
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(onAppActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(reconnectTap),
            name: NSNotification.Name("com.local.cmdeikana.pingReconnect"),
            object: nil
        )

        setupStatusBar()

        Settings.shared.onChange = { [weak self] in
            EventTapManager.shared.refreshConfigSnapshot()
            self?.updateStatusIcon()
        }

        EventTapManager.shared.onStatusChanged = { [weak self] in
            self?.updateStatusIcon()
        }

        // Prompt for Accessibility permission on launch if not yet granted
        if !AXIsProcessTrusted() {
            promptForAccessibility()
        }

        EventTapManager.shared.start()
        updateStatusIcon()
    }

    @objc private func onAppActivated(_ notification: Notification) {
        if let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
           app.bundleIdentifier != Bundle.main.bundleIdentifier {
            lastExternalApp = app
        }
    }

    // MARK: - Status Bar UI

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon()
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        button.toolTip = nil
        let diag = EventTapManager.shared.diagnostics
        let settings = Settings.shared

        let frontBundle = lastExternalApp?.bundleIdentifier ?? ""
        let isFrontExcluded = !frontBundle.isEmpty && settings.excludedBundleIDs.contains(frontBundle)

        if !diag.isTrusted {
            if let img = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "アクセシビリティ未許可") {
                img.isTemplate = true
                button.image = img
                button.title = " ⌘"
            } else {
                button.image = nil
                button.title = "⚠️⌘"
            }
            button.appearsDisabled = false
        } else if !settings.isEnabled || isFrontExcluded || !diag.isTapActive {
            if let img = NSImage(systemSymbolName: "command", accessibilityDescription: "CmdEikana 一時停止中") {
                img.isTemplate = true
                button.image = img
                button.title = ""
            } else {
                button.image = nil
                button.title = "⌘"
            }
            button.appearsDisabled = true
        } else {
            if let img = NSImage(systemSymbolName: "command", accessibilityDescription: "CmdEikana 稼働中") {
                img.isTemplate = true
                button.image = img
                button.title = ""
            } else {
                button.image = nil
                button.title = "⌘"
            }
            button.appearsDisabled = false
        }
    }

    // MARK: - Dynamic Menu Construction

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let diag = EventTapManager.shared.diagnostics
        let settings = Settings.shared

        // 1. Status Header
        if !diag.isTrusted {
            let warnItem = NSMenuItem(
                title: "⚠️ アクセシビリティを許可してください（クリックで開く）",
                action: #selector(openAccessibilitySettings),
                keyEquivalent: ""
            )
            warnItem.target = self
            menu.addItem(warnItem)
        } else {
            let statusText: String
            if !settings.isEnabled {
                statusText = "⏸ 一時停止中"
            } else if diag.isTapActive {
                statusText = (settings.keyMappingMode == .toggle)
                    ? "● 稼働中（左右⌘: 英⇔かな トグル切替）"
                    : "● 稼働中（左⌘: 英数 ／ 右⌘: かな）"
            } else {
                statusText = "↻ イベント監視を自動復旧中…"
            }
            let statusHeader = NSMenuItem(title: statusText, action: nil, keyEquivalent: "")
            statusHeader.isEnabled = false
            menu.addItem(statusHeader)

            if !InputSwitcher.hasJapaneseInputSource() {
                let imeWarn = NSMenuItem(
                    title: "⚠️ 日本語入力ソースが有効になっていません",
                    action: #selector(openKeyboardSettings),
                    keyEquivalent: ""
                )
                imeWarn.target = self
                menu.addItem(imeWarn)
            }
        }

        menu.addItem(.separator())

        // 2. Enable / Disable Toggle
        let enableItem = NSMenuItem(
            title: "左右コマンドキーでの英かな切替を有効にする",
            action: #selector(toggleEnabled),
            keyEquivalent: ""
        )
        enableItem.target = self
        enableItem.state = settings.isEnabled ? .on : .off
        menu.addItem(enableItem)

        // 2.5 Key Mapping Mode (Toggle vs Split)
        let toggleModeItem = NSMenuItem(
            title: "左右どちらの⌘でも「英数 ⇔ かな」トグル切替",
            action: #selector(selectToggleMappingMode),
            keyEquivalent: ""
        )
        toggleModeItem.target = self
        toggleModeItem.state = (settings.keyMappingMode == .toggle) ? .on : .off
        menu.addItem(toggleModeItem)

        let splitModeItem = NSMenuItem(
            title: "左⌘: 英数 ／ 右⌘: かな（固定）",
            action: #selector(selectSplitMappingMode),
            keyEquivalent: ""
        )
        splitModeItem.target = self
        splitModeItem.state = (settings.keyMappingMode == .split) ? .on : .off
        menu.addItem(splitModeItem)

        menu.addItem(.separator())

        // 3. Per-App Exclusion
        if let app = lastExternalApp,
           let bundleID = app.bundleIdentifier,
           let appName = app.localizedName {
            let excludeItem = NSMenuItem(
                title: "「\(appName)」では無効にする",
                action: #selector(toggleExcludeCurrentApp(_:)),
                keyEquivalent: ""
            )
            excludeItem.target = self
            excludeItem.representedObject = bundleID
            excludeItem.state = settings.excludedBundleIDs.contains(bundleID) ? .on : .off
            menu.addItem(excludeItem)
        }

        if !settings.excludedBundleIDs.isEmpty {
            let excludedSubmenu = NSMenu()
            for bundleID in settings.excludedBundleIDs.sorted() {
                let item = NSMenuItem(
                    title: bundleID,
                    action: #selector(removeExcludedApp(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = bundleID
                item.state = .on
                excludedSubmenu.addItem(item)
            }
            let excludedRoot = NSMenuItem(title: "除外中のアプリ (\(settings.excludedBundleIDs.count))", action: nil, keyEquivalent: "")
            excludedRoot.submenu = excludedSubmenu
            menu.addItem(excludedRoot)
        }

        menu.addItem(.separator())

        // 4. Launch at Login
        let loginItem = NSMenuItem(
            title: "Mac起動時（ログイン時）に自動起動",
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        loginItem.target = self
        loginItem.state = LoginItemManager.shared.isEnabled ? .on : .off
        menu.addItem(loginItem)

        // 5. Advanced Settings Submenu
        let advMenu = NSMenu()

        let holdHeader = NSMenuItem(title: "長押し時の誤爆防止（単独押し判定上限）", action: nil, keyEquivalent: "")
        holdHeader.isEnabled = false
        advMenu.addItem(holdHeader)

        let holdOptions: [(String, Double)] = [
            ("0.15秒（超シビア・誤爆極小）", 0.15),
            ("0.25秒（かなり短め）", 0.25),
            ("0.4秒（高速タイピング向け）", 0.4),
            ("0.8秒（標準・推奨）", 0.8),
            ("1.5秒（ゆったり）", 1.5),
            ("無制限（どれだけ長押ししても切替）", 0.0)
        ]
        for (label, seconds) in holdOptions {
            let item = NSMenuItem(title: label, action: #selector(selectHoldDuration(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: seconds)
            item.state = (abs(settings.maxHoldDuration - seconds) < 0.01) ? .on : .off
            advMenu.addItem(item)
        }

        advMenu.addItem(.separator())

        let methodHeader = NSMenuItem(title: "入力ソース切り替え方式", action: nil, keyEquivalent: "")
        methodHeader.isEnabled = false
        advMenu.addItem(methodHeader)

        let vkItem = NSMenuItem(
            title: "JIS 英数/かなキー送信（推奨・全IME対応）",
            action: #selector(selectVirtualKeyMethod),
            keyEquivalent: ""
        )
        vkItem.target = self
        vkItem.state = (settings.switchMethod == .virtualKey) ? .on : .off
        advMenu.addItem(vkItem)

        let tisItem = NSMenuItem(
            title: "TIS API 直接切替（予備方式）",
            action: #selector(selectTISMethod),
            keyEquivalent: ""
        )
        tisItem.target = self
        tisItem.state = (settings.switchMethod == .tisDirect) ? .on : .off
        advMenu.addItem(tisItem)

        advMenu.addItem(.separator())

        let statsItem = NSMenuItem(
            title: "切替回数: 英数 \(diag.switchCountEnglish)回 / かな \(diag.switchCountJapanese)回",
            action: nil,
            keyEquivalent: ""
        )
        statsItem.isEnabled = false
        advMenu.addItem(statsItem)

        let recovItem = NSMenuItem(
            title: "自動復旧回数: \(diag.recoveryCount)回 (\(diag.lastRecoveryReason))",
            action: nil,
            keyEquivalent: ""
        )
        recovItem.isEnabled = false
        advMenu.addItem(recovItem)

        let advRoot = NSMenuItem(title: "詳細設定・稼働情報", action: nil, keyEquivalent: "")
        advRoot.submenu = advMenu
        menu.addItem(advRoot)

        // 6. Manual Reconnect & System Settings
        let reconnectItem = NSMenuItem(
            title: "イベント監視を再接続（リセット）",
            action: #selector(reconnectTap),
            keyEquivalent: "r"
        )
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        let axItem = NSMenuItem(
            title: "アクセシビリティ設定を開く…",
            action: #selector(openAccessibilitySettings),
            keyEquivalent: ""
        )
        axItem.target = self
        menu.addItem(axItem)

        menu.addItem(.separator())

        // 7. Quit
        let quitItem = NSMenuItem(
            title: "CmdEikana を終了",
            action: #selector(quitApp),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)
    }

    // MARK: - Actions

    @objc private func toggleEnabled() {
        Settings.shared.isEnabled.toggle()
    }

    @objc private func toggleExcludeCurrentApp(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        Settings.shared.toggleExcluded(bundleID: bundleID)
    }

    @objc private func removeExcludedApp(_ sender: NSMenuItem) {
        guard let bundleID = sender.representedObject as? String else { return }
        Settings.shared.toggleExcluded(bundleID: bundleID)
    }

    @objc private func toggleLaunchAtLogin() {
        let target = !LoginItemManager.shared.isEnabled
        switch LoginItemManager.shared.setEnabled(target) {
        case .success:
            if SMAppService.mainApp.status == .requiresApproval {
                LoginItemManager.shared.openLoginItemsSettings()
            }
        case .failure(let error):
            let alert = NSAlert()
            alert.messageText = "自動起動の設定を変更できませんでした"
            alert.informativeText = "アプリを /Applications（アプリケーションフォルダ）に配置してから再度お試しください。\n\n詳細: \(error.localizedDescription)"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "ログイン項目を開く")
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertSecondButtonReturn {
                LoginItemManager.shared.openLoginItemsSettings()
            }
        }
    }

    @objc private func selectHoldDuration(_ sender: NSMenuItem) {
        guard let number = sender.representedObject as? NSNumber else { return }
        Settings.shared.maxHoldDuration = number.doubleValue
    }

    @objc private func selectVirtualKeyMethod() {
        Settings.shared.switchMethod = .virtualKey
    }

    @objc private func selectTISMethod() {
        Settings.shared.switchMethod = .tisDirect
    }

    @objc private func selectToggleMappingMode() {
        Settings.shared.keyMappingMode = .toggle
    }

    @objc private func selectSplitMappingMode() {
        Settings.shared.keyMappingMode = .split
    }

    @objc private func reconnectTap() {
        EventTapManager.shared.forceReconnect(reason: "手動再接続")
    }

    private func promptForAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @objc private func openAccessibilitySettings() {
        promptForAccessibility()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openKeyboardSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quitApp() {
        NSApplication.shared.terminate(nil)
    }
}
