import AppKit
import UniformTypeIdentifiers

extension AppDelegate {
    func addRecordingItems(to menu: NSMenu) {
        let privacy = menuItem("暂停记录", nil)
        privacy.tag = 10
        menu.addItem(privacy)
        let excluded = menuItem("应用黑名单", nil)
        excluded.tag = 11
        menu.addItem(excluded)
        let recovery = menuItem("历史读取失败 · 恢复…", #selector(recoverHistory))
        recovery.tag = 12
        menu.addItem(recovery)
        refreshRecordingItems(menu)
    }

    func refreshRecordingItems(_ menu: NSMenu) {
        guard let privacy = menu.item(withTag: 10), let excluded = menu.item(withTag: 11) else { return }
        menu.item(withTag: 12)?.isHidden = !history.readFailed
        if let until = policy.pausedUntil {
            privacy.submenu = nil
            privacy.title = until == .distantFuture ? "恢复记录" :
                "恢复记录（暂停至\(DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short))）"
            privacy.target = self
            privacy.action = #selector(changePause(_:))
        } else {
            privacy.action = nil
            privacy.title = "暂停记录"
            let choices = NSMenu()
            for minutes in [5, 30, 0] {
                let item = menuItem(minutes == 0 ? "暂停至手动恢复" : "暂停 \(minutes) 分钟", #selector(changePause(_:)))
                item.representedObject = minutes
                choices.addItem(item)
            }
            privacy.submenu = choices
        }

        let apps = NSMenu()
        if let app = frontmostExternalApp ?? lastExternalApp, let id = app.bundleIdentifier,
           policy.excluded[id] == nil {
            let name = app.localizedName ?? id
            let item = menuItem("忽略「\(name)」", #selector(ignoreApp(_:)))
            item.representedObject = ClipSource(id: id, name: name)
            apps.addItem(item)
        }
        apps.addItem(menuItem("选择应用…", #selector(chooseExcludedApp)))
        if !policy.excluded.isEmpty { apps.addItem(.separator()) }
        for (id, name) in policy.excluded.sorted(by: { $0.value < $1.value }) {
            let item = menuItem("移除「\(name)」", #selector(removeExcludedApp(_:)))
            item.representedObject = id
            item.toolTip = id
            apps.addItem(item)
        }
        excluded.submenu = apps
    }

    @objc private func changePause(_ sender: NSMenuItem) {
        let until = (sender.representedObject as? Int).map { minutes in
            minutes == 0 ? Date.distantFuture : Date().addingTimeInterval(Double(minutes * 60))
        }
        policy.pause(until: until, clipboard: clipboard)
        updateStatusIcon()
    }

    @objc private func ignoreApp(_ sender: NSMenuItem) {
        guard let source = sender.representedObject as? ClipSource else { return }
        policy.setExcluded(source.id, name: source.name, clipboard: clipboard)
    }

    @objc private func chooseExcludedApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "加入黑名单"
        NSApp.activateForcingFocus()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let id = Bundle(url: url)?.bundleIdentifier else {
            showNotice("无法识别应用标识。")
            return
        }
        policy.setExcluded(id, name: url.deletingPathExtension().lastPathComponent, clipboard: clipboard)
    }

    @objc private func removeExcludedApp(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        policy.setExcluded(id, name: nil, clipboard: clipboard)
    }

    @objc private func recoverHistory() {
        guard history.readFailed else { return }
        let alert = NSAlert()
        alert.messageText = "历史记录读取失败，已停止写入"
        alert.informativeText = "恢复或新建前会将原文件另存为 history.json.damaged-…，供手动检查。备份可能缺少最近记录。也可以打开目录自行修复后重启。"
        for title in ["取消", "从备份恢复", "新建空历史", "打开目录"] { alert.addButton(withTitle: title) }
        NSApp.activateForcingFocus()
        let choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if choice == 3 { NSWorkspace.shared.open(history.directory); return }
        guard choice == 1 || choice == 2 else { return }
        do {
            try history.recover(useBackup: choice == 1)
            clipboard.skipCurrentContents()
            updateStatusIcon()
            window.refresh(resetSelection: true)
        } catch {
            showNotice("恢复失败，请检查备份和目录权限。历史写入仍已停用。")
        }
    }
}
