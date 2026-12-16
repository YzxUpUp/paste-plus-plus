import AppKit

@MainActor
final class HistoryPanel: NSPanel {
    var handleKey: ((NSEvent) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleKey?(event) == true { return }
        super.sendEvent(event)
    }
}

@MainActor
final class HistoryWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    private static let previewCharacterLimit = 4_000
    private static let searchDebounceThreshold = 200
    private static let searchDebounceInterval: TimeInterval = 0.06
    private static let cellFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private static let previewFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    private static let sameYearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private static let fullDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    private let panel = HistoryPanel(
        contentRect: NSRect(x: 0, y: 0, width: 580, height: 540),
        styleMask: [.titled, .closable, .fullSizeContentView],
        backing: .buffered, defer: false
    )
    private let settingsButton = NSButton(frame: NSRect(x: 0, y: 0, width: 32, height: 26))
    private let settingsMenu: NSMenu
    private let search = NSTextField()
    private let tabs = NSSegmentedControl(labels: ["历史", "收藏"], trackingMode: .selectOne,
                                          target: nil, action: nil)
    private let table = NSTableView()
    private let message = NSTextField(labelWithString: "")
    private let previewBox = NSBox()
    private let previewMeta = NSTextField(labelWithString: "")
    private let previewTextView = NSTextView()
    private let footer = NSTextField(labelWithString: "")
    private let favoriteButton = NSButton(title: "收藏选中项", target: nil, action: nil)
    private let deleteButton = NSButton(title: "删除", target: nil, action: nil)
    private let history: History

    private var results: [Clip] = []
    private var activeSearchTokens: [String] = []
    private var searchDebounceWork: DispatchWorkItem?
    private var pendingSearchFocus = false
    private var isShowingSettingsMenu = false
    private var selectedTab: History.Tab { tabs.selectedSegment == 0 ? .recent : .favorites }
    private var isEditingSearch: Bool {
        guard let editor = search.currentEditor() else { return false }
        return panel.firstResponder === editor
    }

    var hideOnDeactivate = false
    var onChoose: ((Clip) -> Void)?
    var onCancel: (() -> Void)?
    var onDismiss: (() -> Void)?
    var isVisible: Bool { panel.isVisible }

    init(history: History, settingsMenu: NSMenu) {
        self.history = history
        self.settingsMenu = settingsMenu
        super.init()

        panel.title = "Paste++"
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.standardWindowButton(.closeButton)?.target = self
        panel.standardWindowButton(.closeButton)?.action = #selector(cancel)
        panel.handleKey = { [weak self] in self?.handleKey($0) ?? false }

        settingsButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")
        settingsButton.symbolConfiguration = .init(pointSize: 16, weight: .medium)
        settingsButton.bezelStyle = .accessoryBarAction
        settingsButton.toolTip = "设置"
        settingsButton.setAccessibilityLabel("设置")
        settingsButton.target = self
        settingsButton.action = #selector(showSettings)
        let accessory = NSTitlebarAccessoryViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 48, height: 26))
        settingsButton.autoresizingMask = [.minYMargin, .maxYMargin]
        container.addSubview(settingsButton)
        accessory.view = container
        accessory.layoutAttribute = .right
        panel.addTitlebarAccessoryViewController(accessory)

        search.placeholderString = "搜索剪贴板历史（空格分隔多关键词）"
        search.setAccessibilityLabel("搜索剪贴板历史")
        search.font = .systemFont(ofSize: 18)
        search.cell?.sendsActionOnEndEditing = false
        search.delegate = self

        tabs.selectedSegment = 0
        tabs.setWidth(78, forSegment: 0)
        tabs.setWidth(78, forSegment: 1)
        tabs.target = self
        tabs.action = #selector(switchTab)
        tabs.setAccessibilityLabel("记录类别")

        favoriteButton.target = self
        favoriteButton.action = #selector(saveFavorite)
        favoriteButton.bezelStyle = .rounded
        favoriteButton.toolTip = "收藏选中项 (⌘S)"
        favoriteButton.isEnabled = false

        deleteButton.target = self
        deleteButton.action = #selector(deleteFavorite)
        deleteButton.bezelStyle = .rounded
        deleteButton.contentTintColor = .systemRed
        deleteButton.toolTip = "删除选中收藏 (⌫ / ⌘⌫)"
        deleteButton.setAccessibilityLabel("删除选中收藏")
        deleteButton.isHidden = true

        let column = NSTableColumn(identifier: .init("clip"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 36
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.setAccessibilityLabel("剪贴板历史")
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClick)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder

        previewBox.boxType = .custom
        previewBox.cornerRadius = 6
        previewBox.borderWidth = 1
        previewBox.borderColor = .separatorColor
        previewBox.fillColor = .controlBackgroundColor
        previewBox.contentViewMargins = .zero

        previewMeta.font = .systemFont(ofSize: 11)
        previewMeta.textColor = .secondaryLabelColor
        previewMeta.lineBreakMode = .byTruncatingTail
        previewMeta.setAccessibilityLabel("预览元信息")

        previewTextView.isEditable = false
        previewTextView.isSelectable = true
        previewTextView.isRichText = true
        previewTextView.drawsBackground = false
        previewTextView.isVerticallyResizable = true
        previewTextView.isHorizontallyResizable = false
        previewTextView.autoresizingMask = [.width]
        previewTextView.textContainerInset = NSSize(width: 4, height: 2)
        previewTextView.textContainer?.widthTracksTextView = true
        previewTextView.textContainer?.lineFragmentPadding = 2
        previewTextView.setAccessibilityLabel("选中记录全文预览")

        let previewScroll = NSScrollView()
        previewScroll.documentView = previewTextView
        previewScroll.hasVerticalScroller = true
        previewScroll.autohidesScrollers = true
        previewScroll.borderType = .noBorder
        previewScroll.drawsBackground = false

        if let previewContent = previewBox.contentView {
            for view in [previewMeta, previewScroll] {
                view.translatesAutoresizingMaskIntoConstraints = false
                previewContent.addSubview(view)
            }
            NSLayoutConstraint.activate([
                previewMeta.topAnchor.constraint(equalTo: previewContent.topAnchor, constant: 6),
                previewMeta.leadingAnchor.constraint(equalTo: previewContent.leadingAnchor, constant: 10),
                previewMeta.trailingAnchor.constraint(equalTo: previewContent.trailingAnchor, constant: -10),
                previewScroll.topAnchor.constraint(equalTo: previewMeta.bottomAnchor, constant: 4),
                previewScroll.leadingAnchor.constraint(equalTo: previewContent.leadingAnchor, constant: 6),
                previewScroll.trailingAnchor.constraint(equalTo: previewContent.trailingAnchor, constant: -6),
                previewScroll.bottomAnchor.constraint(equalTo: previewContent.bottomAnchor, constant: -6)
            ])
        }

        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 14)
        footer.textColor = .secondaryLabelColor
        footer.font = .systemFont(ofSize: 12)
        footer.lineBreakMode = .byTruncatingTail

        guard let content = panel.contentView else { return }
        for view in [search, tabs, scroll, message, previewBox, footer, favoriteButton, deleteButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            search.topAnchor.constraint(equalTo: content.topAnchor, constant: 41),
            search.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            search.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            search.heightAnchor.constraint(equalToConstant: 34),
            tabs.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 10),
            tabs.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            scroll.topAnchor.constraint(equalTo: tabs.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: previewBox.topAnchor, constant: -10),
            previewBox.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            previewBox.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            previewBox.bottomAnchor.constraint(equalTo: favoriteButton.topAnchor, constant: -10),
            previewBox.heightAnchor.constraint(equalToConstant: 108),
            footer.leadingAnchor.constraint(equalTo: search.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: favoriteButton.leadingAnchor, constant: -12),
            footer.centerYAnchor.constraint(equalTo: favoriteButton.centerYAnchor),
            favoriteButton.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            favoriteButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            favoriteButton.widthAnchor.constraint(equalToConstant: 106),
            deleteButton.trailingAnchor.constraint(equalTo: search.trailingAnchor),
            deleteButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            deleteButton.widthAnchor.constraint(equalToConstant: 106),
            message.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: scroll.centerYAnchor)
        ])
    }

    func show() {
        searchDebounceWork?.cancel()
        searchDebounceWork = nil
        search.stringValue = ""
        refresh(resetSelection: true)
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(
                x: frame.midX - panel.frame.width / 2,
                y: frame.midY - panel.frame.height / 2
            ))
        }
        focus()
    }

    func focus() {
        pendingSearchFocus = true
        NSApp.activateForcingFocus()
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        focusSearchField()

        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel.isVisible, NSApp.modalWindow == nil else { return }
            if !NSApp.isActive {
                NSApp.activateForcingFocus()
            }
            if !self.panel.isKeyWindow {
                self.panel.makeKeyAndOrderFront(nil)
            }
            if self.pendingSearchFocus || !self.isEditingSearch {
                self.focusSearchField()
            }
        }
    }

    func hide() {
        searchDebounceWork?.cancel()
        searchDebounceWork = nil
        pendingSearchFocus = false
        panel.orderOut(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard pendingSearchFocus else { return }
        focusSearchField()
    }

    func windowDidResignKey(_ notification: Notification) {
        guard hideOnDeactivate,
              panel.isVisible,
              !isShowingSettingsMenu,
              NSApp.modalWindow == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  self.hideOnDeactivate,
                  self.panel.isVisible,
                  !self.panel.isKeyWindow,
                  !self.isShowingSettingsMenu,
                  NSApp.modalWindow == nil else { return }
            self.hide()
            self.onDismiss?()
        }
    }

    private func focusSearchField() {
        if panel.makeFirstResponder(search) {
            pendingSearchFocus = false
        }
    }

    @objc func showSettings() {
        guard panel.isVisible, NSApp.modalWindow == nil else { return }
        isShowingSettingsMenu = true
        let point = NSPoint(x: settingsButton.bounds.maxX - settingsMenu.size.width,
                            y: settingsButton.bounds.minY)
        settingsMenu.popUp(positioning: nil, at: point, in: settingsButton)
        isShowingSettingsMenu = false
        if hideOnDeactivate, panel.isVisible, !NSApp.isActive, NSApp.modalWindow == nil {
            hide()
            onDismiss?()
        }
    }

    func refresh(resetSelection: Bool = false) {
        let previous = table.selectedRow
        let selected = results.indices.contains(previous) ? results[previous] : nil
        activeSearchTokens = History.searchTokens(for: search.stringValue)
        results = history.search(search.stringValue, in: selectedTab)
        table.reloadData()

        if results.isEmpty {
            if activeSearchTokens.isEmpty {
                message.stringValue = selectedTab == .recent
                    ? "复制的文本会出现在这里"
                    : "在「历史」中选择一条记录并收藏"
            } else {
                message.stringValue = "没有匹配的记录"
            }
        } else {
            let retained = selected.flatMap { clip in
                results.firstIndex { $0.copiedAt == clip.copiedAt && $0.text == clip.text }
            }
            select(resetSelection ? 0 : retained ?? 0)
        }
        message.isHidden = !results.isEmpty
        if selectedTab == .favorites {
            let deleteHint = search.stringValue.isEmpty ? "⌫ 删除" : "⌘⌫ 删除"
            footer.stringValue = "\(results.count) 条收藏   ·   ↑ ↓ 选择   ·   \(deleteHint)   ·   ↩ 粘贴   ·   Esc 取消"
        } else if history.remainingCapacity == 0 {
            footer.stringValue = "\(history.clips.count)/\(history.limit) 条，新记录将替换最旧的记录   ·   ⌘S 收藏   ·   ↩ 粘贴"
        } else {
            footer.stringValue = "\(history.clips.count)/\(history.limit) 条   ·   ↑ ↓ 选择   ·   ⌘S 收藏   ·   ↩ 粘贴   ·   Esc 取消"
        }
        updateActionButtons()
        updatePreview()
    }

    func controlTextDidChange(_ notification: Notification) {
        searchDebounceWork?.cancel()
        searchDebounceWork = nil
        let sourceCount = selectedTab == .recent ? history.clips.count : history.search("", in: .favorites).count
        if search.stringValue.isEmpty || sourceCount < Self.searchDebounceThreshold {
            refresh(resetSelection: true)
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.searchDebounceWork = nil
            self.refresh(resetSelection: true)
        }
        searchDebounceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.searchDebounceInterval, execute: work)
    }

    private func flushPendingSearch() {
        guard let pending = searchDebounceWork else { return }
        pending.cancel()
        searchDebounceWork = nil
        refresh(resetSelection: true)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateActionButtons()
        updatePreview()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        results.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let identifier = NSUserInterfaceItemIdentifier("clipCell")
        let cell: NSTableCellView
        if let existing = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTableCellView {
            cell = existing
        } else {
            cell = NSTableCellView()
            cell.identifier = identifier
            let label = NSTextField(labelWithString: "")
            label.font = Self.cellFont
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            cell.textField = label
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 12),
                label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
            ])
        }

        let display = displayText(for: results[row].text)
        let (attributed, _) = highlightedText(display, font: Self.cellFont, tokens: activeSearchTokens)
        cell.textField?.attributedStringValue = attributed
        return cell
    }

    private func displayText(for text: String, limit: Int = 180) -> String {
        let prefix = text.prefix(limit)
        let preview = prefix.map { character in
            character.isNewline ? "↵ " : character == "\t" ? "⇥ " : String(character)
        }.joined()
        if preview.trimmingCharacters(in: .whitespaces).isEmpty { return "（空白文本）" }
        return preview + (prefix.endIndex == text.endIndex ? "" : "…")
    }

    private func highlightedText(
        _ text: String,
        font: NSFont,
        tokens: [String],
        baseColor: NSColor = .labelColor
    ) -> (NSAttributedString, NSRange?) {
        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: font,
                .foregroundColor: baseColor
            ]
        )
        guard !tokens.isEmpty else { return (attributed, nil) }

        let nsText = text as NSString
        let highlightFont = NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold)
        let highlightColor = NSColor.systemYellow.withAlphaComponent(0.35)
        var firstMatch: NSRange?

        for token in tokens where !token.isEmpty {
            var searchStart = 0
            while searchStart < nsText.length {
                let remaining = NSRange(location: searchStart, length: nsText.length - searchStart)
                let found = nsText.range(of: token, options: .caseInsensitive, range: remaining)
                guard found.location != NSNotFound, found.length > 0 else { break }
                if firstMatch == nil || found.location < firstMatch!.location {
                    firstMatch = found
                }
                attributed.addAttributes([
                    .backgroundColor: highlightColor,
                    .font: highlightFont
                ], range: found)
                searchStart = found.location + found.length
            }
        }
        return (attributed, firstMatch)
    }

    private func updatePreview() {
        let row = table.selectedRow
        guard results.indices.contains(row) else {
            previewMeta.stringValue = "预览"
            previewTextView.textStorage?.setAttributedString(NSAttributedString(
                string: "选中一条记录以预览完整内容",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 12),
                    .foregroundColor: NSColor.tertiaryLabelColor
                ]
            ))
            return
        }

        let clip = results[row]
        let charCount = clip.text.count
        let lineCount = clip.text.reduce(1) { $0 + ($1.isNewline ? 1 : 0) }
        var metaParts = [Self.formatTimestamp(clip.copiedAt), "\(charCount) 字符"]
        if lineCount > 1 {
            metaParts.append("\(lineCount) 行")
        }
        if history.isFavorite(clip) {
            metaParts.append("已收藏")
        }
        previewMeta.stringValue = metaParts.joined(separator: "  ·  ")

        let previewString: String
        if charCount > Self.previewCharacterLimit {
            let omitted = charCount - Self.previewCharacterLimit
            previewString = String(clip.text.prefix(Self.previewCharacterLimit)) + "\n…（已省略剩余 \(omitted) 字符）"
        } else {
            previewString = clip.text
        }
        let (attributed, firstMatch) = highlightedText(previewString, font: Self.previewFont, tokens: activeSearchTokens)
        previewTextView.textStorage?.setAttributedString(attributed)
        if let firstMatch {
            previewTextView.scrollRangeToVisible(firstMatch)
        } else {
            previewTextView.scroll(.zero)
        }
    }

    private static func formatTimestamp(_ date: Date, now: Date = Date()) -> String {
        let elapsed = now.timeIntervalSince(date)
        if elapsed < 60 && elapsed >= -5 {
            return "刚刚"
        }
        if elapsed >= 60 && elapsed < 3_600 {
            return "\(Int(elapsed / 60)) 分钟前"
        }
        if elapsed >= 3_600 && elapsed < 86_400 {
            return "\(Int(elapsed / 3_600)) 小时前"
        }
        let calendar = Calendar.current
        if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            return sameYearFormatter.string(from: date)
        }
        return fullDateFormatter.string(from: date)
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        guard (panel.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        if modifiers == .command {
            switch event.keyCode {
            case 1:
                guard selectedTab == .recent else { return false }
                flushPendingSearch()
                saveFavorite()
                return true
            case 18:
                selectTab(0)
                return true
            case 19:
                selectTab(1)
                return true
            case 51, 117:
                guard selectedTab == .favorites else { return false }
                flushPendingSearch()
                confirmDeleteFavorite(row: table.selectedRow)
                return true
            default:
                return false
            }
        }

        guard modifiers.isEmpty else { return false }

        switch event.keyCode {
        case 48:
            selectTab(tabs.selectedSegment == 0 ? 1 : 0)
        case 123, 124:
            guard search.stringValue.isEmpty || !isEditingSearch else { return false }
            selectTab(event.keyCode == 123 ? 0 : 1)
        case 125, 126:
            flushPendingSearch()
            if !results.isEmpty {
                let offset = event.keyCode == 125 ? 1 : -1
                select(max(0, min(results.count - 1, table.selectedRow + offset)))
            }
        case 36, 76:
            flushPendingSearch()
            choose(row: table.selectedRow)
        case 51, 117:
            guard selectedTab == .favorites,
                  search.stringValue.isEmpty || !isEditingSearch else { return false }
            flushPendingSearch()
            confirmDeleteFavorite(row: table.selectedRow)
        case 53:
            cancel()
        default:
            return false
        }
        return true
    }

    private func selectTab(_ segment: Int) {
        if tabs.selectedSegment != segment {
            tabs.selectedSegment = segment
            switchTab()
        }
    }

    private func select(_ row: Int) {
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc private func switchTab() {
        searchDebounceWork?.cancel()
        searchDebounceWork = nil
        let placeholder = selectedTab == .recent
            ? "搜索剪贴板历史（空格分隔多关键词）"
            : "搜索收藏（空格分隔多关键词）"
        search.placeholderString = placeholder
        search.setAccessibilityLabel(selectedTab == .recent ? "搜索剪贴板历史" : "搜索收藏")
        table.setAccessibilityLabel(selectedTab == .recent ? "剪贴板历史" : "收藏记录")
        refresh(resetSelection: true)
        panel.makeFirstResponder(search)
    }

    private func updateActionButtons() {
        let row = table.selectedRow
        let hasSelection = results.indices.contains(row)
        let alreadySaved = hasSelection && history.isFavorite(results[row])
        favoriteButton.isHidden = selectedTab == .favorites
        favoriteButton.title = alreadySaved ? "已收藏" : "收藏选中项"
        favoriteButton.isEnabled = selectedTab == .recent && hasSelection && !alreadySaved
        deleteButton.isHidden = selectedTab == .recent
        deleteButton.isEnabled = selectedTab == .favorites && hasSelection
    }

    @objc private func saveFavorite() {
        let row = table.selectedRow
        guard selectedTab == .recent, results.indices.contains(row) else { return }
        do {
            try history.addFavorite(results[row])
            updateActionButtons()
            updatePreview()
        } catch {
            footer.stringValue = "收藏保存失败，请重试。"
        }
    }

    @objc private func deleteFavorite() {
        confirmDeleteFavorite(row: table.selectedRow)
    }

    private func confirmDeleteFavorite(row: Int) {
        guard selectedTab == .favorites, results.indices.contains(row) else { return }
        let clip = results[row]
        NSApp.activateForcingFocus()
        panel.makeKeyAndOrderFront(nil)

        let alert = NSAlert()
        alert.messageText = "删除这条收藏？"
        alert.informativeText = "将从收藏中删除「\(displayText(for: clip.text, limit: 60))」。历史记录不受影响。"
        let delete = alert.addButton(withTitle: "删除")
        delete.keyEquivalent = "\r"
        delete.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\u{1B}"
        guard alert.runModal() == .alertFirstButtonReturn else {
            panel.makeFirstResponder(search)
            return
        }
        do {
            try history.removeFavorite(clip)
        } catch {
            footer.stringValue = "删除收藏失败，请重试。"
            return
        }
        refresh()
        panel.makeFirstResponder(search)
    }

    @objc private func doubleClick() {
        choose(row: table.clickedRow)
    }

    private func choose(row: Int) {
        if results.indices.contains(row) { onChoose?(results[row]) }
    }

    @objc private func cancel() {
        onCancel?()
    }
}
