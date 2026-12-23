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
        let database = history.hasDatabase
        alert.informativeText = database
            ? "恢复会用备份替换历史和收藏，并保留原数据库。若主库正常、备份损坏，可选择重建备份。请先检查目录和可用空间。"
            : "导入失败。可用旧备份恢复历史，或归档旧历史并新建空历史。收藏文件不会被覆盖。若收藏文件损坏，请先修复后重启。"
        for title in ["取消", "从备份恢复", database ? "重建备份" : "新建空历史", "打开目录"] {
            alert.addButton(withTitle: title)
        }
        NSApp.activateForcingFocus()
        let choice = alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        if choice == 3 { NSWorkspace.shared.open(history.directory); return }
        guard choice == 1 || choice == 2 else { return }
        do {
            if database && choice == 2 { try history.rebuildMirror() }
            else { try history.recover(useBackup: choice == 1) }
            clipboard.skipCurrentContents()
            updateStatusIcon()
            window.refresh(resetSelection: true)
        } catch {
            showNotice("恢复失败，请检查备份和目录权限。历史写入仍已停用。")
        }
    }
}

extension AppDelegate {
    func refreshStorageMenu(_ menu: NSMenu) {
        guard let options = menu.item(withTag: 13)?.submenu else { return }
        options.removeAllItems()
        func size(_ bytes: Int) -> String {
            String(format: "%.2f MiB", Double(bytes) / 1_048_576)
        }
        options.addItem(menuItem("历史文本 \(size(history.recentBytes)) · 收藏 \(size(history.favoriteBytes))", nil))
        options.addItem(menuItem("自动清理仅影响历史，不含收藏、旧文件或备份归档", nil))
        for (key, values) in [("保留时间", [0, 1, 7, 30, 90]), ("历史文本容量", [0, 10, 50, 100, 250, 500])] {
            options.addItem(.separator())
            options.addItem(menuItem(key, nil))
            let isTime = key == "保留时间"
            for value in values {
                let label = isTime ? (value == 0 ? "永久保留" : "\(value) 天")
                                   : (value == 0 ? "不限容量" : "\(value) MiB")
                let item = menuItem(label, #selector(changeStoragePolicy(_:)))
                item.representedObject = [isTime ? value : history.days, isTime ? history.capacityMB : value]
                item.state = value == (isTime ? history.days : history.capacityMB) ? .on : .off
                options.addItem(item)
            }
        }
    }

    @objc private func changeStoragePolicy(_ item: NSMenuItem) {
        guard !history.readFailed, let policy = item.representedObject as? [Int], policy.count == 2 else { return }
        let now = Date()
        let removed = history.removals(days: policy[0], capacityMB: policy[1], now: now)
        if !removed.isEmpty {
            let alert = NSAlert()
            alert.messageText = "应用清理规则并删除 \(removed.count) 条历史？"
            alert.informativeText = "将移除过期或超出容量的旧记录，收藏不受影响。此操作无法撤销。"
            alert.addButton(withTitle: "取消")
            alert.addButton(withTitle: "删除并应用").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            guard history.removals(days: policy[0], capacityMB: policy[1], now: now).map(\.rowID) == removed.map(\.rowID)
            else { showNotice("历史记录已变化，请重新选择。"); return }
        }
        do {
            try history.prune(days: policy[0], capacityMB: policy[1], now: now)
            updateStatusIcon()
            if window.isVisible { window.refresh() }
        } catch { showNotice("应用清理规则失败，原设置已保留。") }
    }
}
