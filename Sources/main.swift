import AppKit
import ApplicationServices
import Carbon
import ServiceManagement

extension NSApplication {
    func activateForcingFocus() {
        activate(ignoringOtherApps: true)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSTextFieldDelegate {
    private enum Appearance: String, CaseIterable {
        case system
        case light
        case dark

        static let preferenceKey = "interfaceAppearance"

        var title: String {
            switch self {
            case .system: "跟随系统"
            case .light: "明亮"
            case .dark: "黑暗"
            }
        }

        var appKitAppearance: NSAppearance? {
            switch self {
            case .system: nil
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            }
        }
    }

    let history = History(file: URL.applicationSupportDirectory
        .appending(path: "Paste++/history.json"))
    let clipboard = Clipboard()
    let policy = RecordingPolicy()
    private var previousSourceID: String?
    private let hotKey = HotKey()
    private var shortcut = Shortcut.load()
    private var autoPasteEnabled = UserDefaults.standard.object(forKey: "autoPasteEnabled") as? Bool ?? true
    private var hideOnDeactivate = UserDefaults.standard.bool(forKey: "hideOnDeactivate")
    private var liquidGlassEnabled = UserDefaults.standard.object(forKey: "liquidGlassEnabled") as? Bool ?? true
    private var layoutMode = HistoryWindow.LayoutMode(
        rawValue: UserDefaults.standard.string(forKey: HistoryWindow.LayoutMode.preferenceKey) ?? ""
    ) ?? .horizontal
    private var appearance = Appearance(
        rawValue: UserDefaults.standard.string(forKey: Appearance.preferenceKey) ?? ""
    ) ?? .system
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var displayedHistoryCount: Int?
    private lazy var settingsMenu = makeSettingsMenu()
    lazy var window = HistoryWindow(history: history, settingsMenu: settingsMenu)
    private var limitAlert: NSAlert?
    private var limitInput: NSTextField?
    var lastExternalApp: NSRunningApplication?
    private var pasteTarget: NSRunningApplication?
    private var timer: Timer?
    private var autoPasteAuthorizationTimer: Timer?
    private var hotKeyStatus: OSStatus = noErr
    private let notice = NSPopover()
    private var noticeTimeout: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        NSApp.appearance = appearance.appKitAppearance
        lastExternalApp = frontmostExternalApp
        previousSourceID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(changedApp(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil)
        configureStatusItem()
        window.onHistoryChange = { [weak self] in self?.updateStatusIcon() }

        window.hideOnDeactivate = hideOnDeactivate
        window.updateLayoutMode(layoutMode, animated: false)
        window.updateGlassAppearance(enabled: liquidGlassEnabled)
        window.onChoose = { [weak self] clip in self?.paste(clip) }
        window.onCancel = { [weak self] in self?.returnToOriginalApp() }
        window.onDismiss = { [weak self] in self?.pasteTarget = nil }
        history.onSaveError = { [weak self] _ in
            guard let self else { return }
            self.updateStatusIcon()
            self.showNotice("存储失败，已停止写入。未保存的记录仅在内存中。")
        }
        do {
            try history.load()
        } catch {
            showNotice("历史读取失败，已停止写入。请从菜单栏恢复。")
        }
        updateStatusIcon()
        hotKeyStatus = registerShortcut(shortcut)
        if hotKeyStatus != noErr {
            showNotice("无法注册 \(shortcut.displayName)。可以从菜单栏打开历史记录。")
        }

        let poll = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollClipboard() }
        }
        RunLoop.main.add(poll, forMode: .common)
        timer = poll
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        autoPasteAuthorizationTimer?.invalidate()
        hotKey.unregister()
        history.flush()
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshRecordingItems(menu)
        refreshStorageMenu(menu)
        notice.performClose(nil)
        if let frontmostExternalApp {
            lastExternalApp = frontmostExternalApp
        }
        if let unavailable = menu.items.first(where: { $0.tag == 1 }) {
            unavailable.title = "快捷键 \(shortcut.displayName) 不可用"
            unavailable.isHidden = hotKeyStatus == noErr
        }
        if let autoPaste = menu.items.first(where: { $0.tag == 2 }) {
            autoPaste.title = autoPasteEnabled ? "关闭自动粘贴" : "启用自动粘贴"
        }
        menu.items.first(where: { $0.tag == 3 })?.isHidden = !clipboard.readDenied
        if let authorization = menu.items.first(where: { $0.tag == 4 }) {
            authorization.isHidden = !autoPasteEnabled || CGPreflightPostEventAccess()
        }
        if let launchAtLogin = menu.items.first(where: { $0.tag == 5 }) {
            launchAtLogin.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
        if let autoHide = menu.items.first(where: { $0.tag == 6 }) {
            autoHide.state = hideOnDeactivate ? .on : .off
        }
        if let liquidGlass = menu.items.first(where: { $0.tag == 7 }) {
            liquidGlass.state = liquidGlassEnabled ? .on : .off
        }
    }

    private func configureStatusItem() {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(menuItem("打开历史记录", #selector(openHistory)))
        let hotKeyNote = menuItem("", nil)
        hotKeyNote.tag = 1
        menu.addItem(hotKeyNote)
        let readAccess = menuItem("剪贴板读取已关闭", nil)
        readAccess.tag = 3
        menu.addItem(readAccess)
        menu.addItem(.separator())
        addRecordingItems(to: menu)
        menu.addItem(menuItem("设置…", #selector(openSettings)))
        menu.addItem(menuItem("退出 Paste++", #selector(quit)))
        status.menu = menu
    }

    func updateStatusIcon() {
        let count = history.readFailed ? -2 : policy.pausedUntil != nil ? -1 : history.clips.count
        guard count != displayedHistoryCount, let button = status.button else { return }
        button.image = count < 0 ? NSImage(systemSymbolName: count == -2 ? "exclamationmark.triangle" : "pause.circle", accessibilityDescription: nil) : HistoryStatusIcon.make(count: count)
        let description = count == -2 ? "历史读取失败" : count == -1 ? "已暂停记录" : "Paste++，\(count) 条历史记录"
        button.toolTip = description
        button.setAccessibilityLabel(description)
        displayedHistoryCount = count
    }

    private func makeSettingsMenu() -> NSMenu {
        let menu = NSMenu(title: "设置")
        menu.delegate = self
        menu.addItem(menuItem("快捷键…", #selector(configureShortcut)))
        menu.addItem(appearanceMenuItem())
        menu.addItem(layoutModeMenuItem())
        let liquidGlass = menuItem("液态玻璃", #selector(toggleLiquidGlass))
        liquidGlass.tag = 7
        menu.addItem(liquidGlass)
        addRecordingItems(to: menu)
        menu.addItem(menuItem("历史记录上限…", #selector(configureHistoryLimit)))
        let storage = menuItem("存储与自动清理", nil)
        storage.tag = 13
        storage.submenu = NSMenu()
        menu.addItem(storage)
        let access = menuItem("启用自动粘贴", #selector(toggleAutoPaste))
        access.tag = 2
        menu.addItem(access)
        let authorization = menuItem("授权自动粘贴…", #selector(authorizeAutoPaste))
        authorization.tag = 4
        menu.addItem(authorization)
        menu.addItem(.separator())
        let launchAtLogin = menuItem("开机自动启动", #selector(toggleLaunchAtLogin))
        launchAtLogin.tag = 5
        menu.addItem(launchAtLogin)
        let autoHide = menuItem("点击外部自动收起", #selector(toggleHideOnDeactivate))
        autoHide.tag = 6
        menu.addItem(autoHide)
        menu.addItem(.separator())
        menu.addItem(menuItem("清空历史记录…", #selector(clearHistory)))
        return menu
    }

    func menuItem(_ title: String, _ action: Selector?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func appearanceMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: "外观")
        for option in Appearance.allCases {
            let item = menuItem(option.title, #selector(selectAppearance(_:)))
            item.representedObject = option.rawValue
            item.state = option == appearance ? .on : .off
            submenu.addItem(item)
        }
        let item = menuItem("外观", nil)
        item.submenu = submenu
        return item
    }

    private func layoutModeMenuItem() -> NSMenuItem {
        let submenu = NSMenu(title: "视图布局")
        for option in HistoryWindow.LayoutMode.allCases {
            let item = menuItem(option.title, #selector(selectLayoutMode(_:)))
            item.representedObject = option.rawValue
            item.state = option == layoutMode ? .on : .off
            submenu.addItem(item)
        }
        let item = menuItem("视图布局", nil)
        item.submenu = submenu
        return item
    }

    @objc private func selectLayoutMode(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let selected = HistoryWindow.LayoutMode(rawValue: value) else { return }
        layoutMode = selected
        UserDefaults.standard.set(selected.rawValue, forKey: HistoryWindow.LayoutMode.preferenceKey)
        for item in sender.menu?.items ?? [] {
            item.state = item === sender ? .on : .off
        }
        window.updateLayoutMode(selected)
    }

    @objc private func selectAppearance(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String,
              let selected = Appearance(rawValue: value) else { return }
        appearance = selected
        NSApp.appearance = selected.appKitAppearance
        UserDefaults.standard.set(selected.rawValue, forKey: Appearance.preferenceKey)
        for item in sender.menu?.items ?? [] {
            item.state = item === sender ? .on : .off
        }
        window.refreshAppearance()
    }

    @objc private func toggleLiquidGlass() {
        liquidGlassEnabled.toggle()
        UserDefaults.standard.set(liquidGlassEnabled, forKey: "liquidGlassEnabled")
        window.updateGlassAppearance(enabled: liquidGlassEnabled)
    }

    var frontmostExternalApp: NSRunningApplication? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return nil }
        return front
    }

    @objc private func openHistory() {
        guard NSApp.modalWindow == nil else { return }
        notice.performClose(nil)
        if window.isVisible && NSApp.isActive {
            window.focus()
            return
        }
        pasteTarget = frontmostExternalApp ?? lastExternalApp
        lastExternalApp = pasteTarget
        pollClipboard()
        window.show()
    }

    @objc private func openSettings() {
        guard NSApp.modalWindow == nil else { return }
        openHistory()
        DispatchQueue.main.async { [weak self] in self?.window.showSettings() }
    }

    @objc private func changedApp(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        // Discard any copy made just before switching out of a blocked app.
        if policy.blocks(previousSourceID) || policy.blocks(app?.bundleIdentifier) {
            clipboard.skipCurrentContents()
        }
        previousSourceID = app?.bundleIdentifier
    }

    private var nextCleanup = Date.distantPast

    private func pollClipboard() {
        let now = Date()
        if !history.readFailed && history.days > 0 && now >= nextCleanup {
            nextCleanup = now.addingTimeInterval(60)
            let count = history.clips.count
            do {
                try history.prune(days: history.days, capacityMB: history.capacityMB, now: now)
                if history.clips.count != count {
                    updateStatusIcon()
                    if window.isVisible { window.refresh() }
                }
            } catch { showNotice("自动清理失败，请检查存储。") }
        }
        let wasPaused = policy.pausedUntil != nil
        defer { if wasPaused && policy.pausedUntil == nil { updateStatusIcon() } }
        guard !history.readFailed else { clipboard.skipCurrentContents(); return }
        guard wasPaused || clipboard.hasChange else { return }
        let app = NSWorkspace.shared.frontmostApplication
        let id = app?.bundleIdentifier
        guard !policy.blocks(previousSourceID) || previousSourceID == id else {
            clipboard.skipCurrentContents()
            previousSourceID = id
            return
        }
        guard let text = policy.read(clipboard, source: id) else { return }
        let source = id.map { ClipSource(id: $0, name: app?.localizedName ?? $0) }
        switch history.record(text, source: source) {
        case .unavailable: break
        case .recorded:
            updateStatusIcon()
            if window.isVisible { window.refresh() }
        case .ignoredTooLarge:
            if !notice.isShown {
                showNotice("剪贴板文本超过 1 MB，已跳过保存。")
            }
        case .ignoredEmpty:
            break
        }
    }

    @objc private func configureHistoryLimit() {
        let previousApp = frontmostExternalApp ?? pasteTarget ?? lastExternalApp
        NSApp.activateForcingFocus()
        defer { restoreFocus(afterSettings: previousApp) }

        let range = History.allowedLimits
        let rangeDescription = "\(range.lowerBound) 到 \(range.upperBound)"
        let alert = NSAlert()
        alert.messageText = "历史记录上限"
        alert.informativeText = "当前 \(history.clips.count) 条历史。设置要保留的历史条数，范围为 \(rangeDescription)。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1B}"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        input.stringValue = String(history.limit)
        input.setAccessibilityLabel("历史记录上限")
        input.delegate = self
        alert.accessoryView = input

        alert.layout()
        limitAlert = alert
        limitInput = input
        updateLimitInputValidity()

        alert.window.initialFirstResponder = input
        let response = alert.runModal()
        limitAlert = nil
        limitInput = nil

        guard response == .alertFirstButtonReturn else { return }
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let limit = Int(text), range.contains(limit), limit != history.limit else { return }
        let removedCount = history.clips.count - limit
        if removedCount > 0 {
            let confirm = NSAlert()
            confirm.messageText = "删除 \(removedCount) 条旧记录并降低上限？"
            confirm.informativeText = "当前有 \(history.clips.count) 条历史记录。上限改为 \(limit) 后，将从最旧的记录开始删除 \(removedCount) 条，只保留最近 \(limit) 条。收藏不受影响。"
            let delete = confirm.addButton(withTitle: "删除并修改上限")
            delete.keyEquivalent = "\r"
            delete.hasDestructiveAction = true
            let cancel = confirm.addButton(withTitle: "取消")
            cancel.keyEquivalent = "\u{1B}"
            guard confirm.runModal() == .alertFirstButtonReturn else { return }
        }
        do {
            try history.setLimit(limit)
            updateStatusIcon()
            window.refresh()
        } catch {
            showNotice("保存历史记录上限失败。请重试。")
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === limitInput else { return }
        updateLimitInputValidity()
        limitAlert?.layout()
    }

    private func updateLimitInputValidity() {
        guard let alert = limitAlert, let input = limitInput else { return }
        let range = History.allowedLimits
        let text = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let valid = Int(text).map(range.contains) ?? false
        alert.buttons.first?.isEnabled = valid
        input.textColor = valid ? .labelColor : .systemRed
        alert.informativeText = valid
            ? "当前 \(history.clips.count) 条历史。设置要保留的历史条数，范围为 \(range.lowerBound) 到 \(range.upperBound)。"
            : "请输入 \(range.lowerBound) 到 \(range.upperBound) 之间的整数（当前 \(history.clips.count) 条历史）。"
    }

    private func registerShortcut(_ candidate: Shortcut) -> OSStatus {
        hotKey.register(candidate) { [weak self] in self?.openHistory() }
    }

    @objc private func configureShortcut() {
        let previousApp = frontmostExternalApp ?? pasteTarget ?? lastExternalApp
        NSApp.activateForcingFocus()
        defer { restoreFocus(afterSettings: previousApp) }

        ShortcutSettings.present(current: shortcut) { candidate in
            let result = registerShortcut(candidate)
            if result == noErr {
                shortcut = candidate
                hotKeyStatus = noErr
                candidate.save()
            }
            return result
        }
    }

    private func restoreFocus(afterSettings previousApp: NSRunningApplication?) {
        if window.isVisible {
            window.focus()
        } else {
            pasteTarget = previousApp
            returnToOriginalApp()
        }
    }

    @objc private func clearHistory() {
        let previousApp = frontmostExternalApp ?? pasteTarget ?? lastExternalApp
        window.hide()
        pasteTarget = previousApp
        NSApp.activateForcingFocus()

        let alert = NSAlert()
        alert.messageText = "清空剪贴板历史？"
        alert.informativeText = "将删除最近复制的历史记录，收藏会保留。"
        alert.addButton(withTitle: "清空")
        let cancel = alert.addButton(withTitle: "取消")
        alert.buttons[0].keyEquivalent = ""
        cancel.keyEquivalent = "\r"
        alert.buttons[0].hasDestructiveAction = true
        if alert.runModal() == .alertFirstButtonReturn {
            do {
                try history.clear()
                clipboard.skipCurrentContents()
                updateStatusIcon()
                window.refresh(resetSelection: true)
            } catch {
                showNotice("清空失败。历史记录仍然保留。")
            }
        }
        returnToOriginalApp()
    }

    @objc private func toggleAutoPaste() {
        autoPasteEnabled.toggle()
        UserDefaults.standard.set(autoPasteEnabled, forKey: "autoPasteEnabled")
        if autoPasteEnabled {
            authorizeAutoPaste()
        } else {
            stopWatchingAutoPasteAuthorization()
        }
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled {
                try service.unregister()
            } else {
                try service.register()
                if service.status == .requiresApproval {
                    showNotice("请在「系统设置 → 通用 → 登录项」中允许 Paste++ 开机启动。")
                }
            }
        } catch {
            showNotice("更新开机自动启动失败，请确认 Paste++ 位置后重试。")
        }
    }

    @objc private func toggleHideOnDeactivate() {
        hideOnDeactivate.toggle()
        UserDefaults.standard.set(hideOnDeactivate, forKey: "hideOnDeactivate")
        window.hideOnDeactivate = hideOnDeactivate
    }

    @objc private func authorizeAutoPaste() {
        guard autoPasteEnabled, !CGPreflightPostEventAccess() else { return }
        if !AXIsProcessTrusted() {
            notice.performClose(nil)
            pasteTarget = nil
            window.hide()
            if !CGRequestPostEventAccess(),
               let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(settings)
            }
        }
        stopWatchingAutoPasteAuthorization()
        let deadline = ProcessInfo.processInfo.systemUptime + 300
        let watch = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAutoPasteAuthorization(until: deadline) }
        }
        autoPasteAuthorizationTimer = watch
        RunLoop.main.add(watch, forMode: .common)
    }

    private func refreshAutoPasteAuthorization(until deadline: TimeInterval) {
        if CGPreflightPostEventAccess() || ProcessInfo.processInfo.systemUptime >= deadline {
            stopWatchingAutoPasteAuthorization()
            return
        }
        guard AXIsProcessTrusted(), NSApp.modalWindow == nil else { return }
        stopWatchingAutoPasteAuthorization()
        relaunchAfterAuthorization()
    }

    private func stopWatchingAutoPasteAuthorization() {
        autoPasteAuthorizationTimer?.invalidate()
        autoPasteAuthorizationTimer = nil
    }

    private func relaunchAfterAuthorization() {
        // A fresh process can pick up a grant when Core Graphics still reports the old result.
        let launcher = Process()
        launcher.executableURL = URL(filePath: "/bin/sh")
        launcher.arguments = ["-c", """
            for attempt in 1 2 3 4 5; do
                if ! kill -0 "$1" 2>/dev/null && /usr/bin/open -g -a "$2"; then
                    exit 0
                fi
                /bin/sleep 1
            done
            """, "pasteplusplus-relaunch", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        do {
            try launcher.run()
            NSApp.terminate(nil)
        } catch {
            showNotice("辅助功能已授权。请重新打开 Paste++，让自动粘贴生效。")
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @discardableResult
    private func returnToOriginalApp() -> NSRunningApplication? {
        let target = pasteTarget
        pasteTarget = nil
        if let target, !target.isTerminated,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier {
            NSApp.yieldActivation(to: target)
            if !target.activate(from: NSRunningApplication.current) {
                target.activate()
            }
        }
        window.hide()
        return target
    }

    private func paste(_ clip: Clip) {
        pollClipboard()
        let change = clipboard.put(clip.text)
        let target = returnToOriginalApp()
        guard let change else {
            showNotice("写入剪贴板失败。请重新选择记录。")
            return
        }
        guard autoPasteEnabled else { return }
        guard CGPreflightPostEventAccess() else {
            showNotice("已复制，可按 ⌘V。请在 Paste++ 设置中选择「授权自动粘贴…」。")
            return
        }
        guard let target, !target.isTerminated else {
            showNotice("已复制。请切换到目标窗口并按 ⌘V。")
            return
        }
        pasteWhenActive(target, change: change, deadline: .now() + 1.5)
    }

    private func pasteWhenActive(_ target: NSRunningApplication, change: Int, deadline: DispatchTime,
                                 focusSettled: Bool = false) {
        guard autoPasteEnabled, !window.isVisible else { return }
        guard clipboard.changeCount == change else {
            showNotice("剪贴板已更新。请重新选择要粘贴的记录。")
            return
        }
        guard !target.isTerminated, DispatchTime.now() < deadline else {
            showNotice("已复制。请切换到目标窗口并按 ⌘V。")
            return
        }
        let targetIsFrontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier
        guard targetIsFrontmost && focusSettled else {
            let delay: DispatchTimeInterval = targetIsFrontmost ? .milliseconds(100) : .milliseconds(50)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.pasteWhenActive(target, change: change, deadline: deadline, focusSettled: targetIsFrontmost)
            }
            return
        }
        guard CGPreflightPostEventAccess(),
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else {
            showNotice("已复制，可按 ⌘V。请确认系统辅助功能权限。")
            return
        }
        down.flags = .maskCommand
        up.flags = .maskCommand
        down.postToPid(target.processIdentifier)
        up.postToPid(target.processIdentifier)
    }

    func showNotice(_ text: String) {
        guard let button = status.button, button.window != nil else { return }
        noticeTimeout?.cancel()
        notice.performClose(nil)
        let controller = NSViewController()
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 62))
        let label = NSTextField(wrappingLabelWithString: text)
        label.frame = view.bounds.insetBy(dx: 16, dy: 13)
        label.autoresizingMask = [.width, .height]
        view.addSubview(label)
        controller.view = view
        notice.contentViewController = controller
        notice.behavior = .transient
        notice.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)

        let timeout = DispatchWorkItem { [weak self] in self?.notice.performClose(nil) }
        noticeTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
