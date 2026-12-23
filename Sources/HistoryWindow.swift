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
private final class ClipCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("clipCell")
    static let titleFont = NSFont.systemFont(ofSize: 13.5, weight: .regular)
    static let highlightFont = NSFont.systemFont(ofSize: 13.5, weight: .semibold)
    static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let timeLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        iconView.symbolConfiguration = .init(pointSize: 11.5, weight: .medium)
        iconView.imageScaling = .scaleProportionallyDown

        titleLabel.font = Self.titleFont
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        timeLabel.font = Self.timeFont
        timeLabel.textColor = .tertiaryLabelColor
        timeLabel.alignment = .right
        timeLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        textField = titleLabel

        for view in [iconView, titleLabel, timeLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: timeLabel.leadingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            timeLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }
}

@MainActor
final class HistoryWindow: NSObject, NSWindowDelegate, NSToolbarDelegate,
                           NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    enum LayoutMode: String, CaseIterable {
        case horizontal
        case vertical

        static let preferenceKey = "windowLayoutMode"

        var title: String {
            switch self {
            case .horizontal: "左右视图"
            case .vertical: "上下视图"
            }
        }

        var panelSize: NSSize {
            switch self {
            case .horizontal: NSSize(width: 860, height: 520)
            case .vertical: NSSize(width: 600, height: 560)
            }
        }
    }

    private enum ToolbarItemID {
        static let tabs = NSToolbarItem.Identifier("pasteplusplus.tabs")
        static let settings = NSToolbarItem.Identifier("pasteplusplus.settings")
    }

    private static let previewCharacterLimit = 4_000
    private static let previewFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    private static let previewHighlightFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .semibold)

    private static let sameYearFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd"
        return formatter
    }()

    private static let fullDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    private static func dynamicColor(_ base: NSColor, alpha: CGFloat) -> NSColor {
        NSColor(name: nil) { _ in base.withAlphaComponent(alpha) }
    }

    private let panel = HistoryPanel(
        contentRect: NSRect(origin: .zero, size: LayoutMode.horizontal.panelSize),
        styleMask: [.titled, .closable, .fullSizeContentView],
        backing: .buffered, defer: false
    )
    private let uiContainer = NSView(frame: NSRect(origin: .zero, size: LayoutMode.horizontal.panelSize))
    private var glassHostView: NSView?
    private var searchTopConstraint: NSLayoutConstraint?
    private var verticalLayoutConstraints: [NSLayoutConstraint] = []
    private var horizontalLayoutConstraints: [NSLayoutConstraint] = []

    private let settingsButton = NSButton(frame: NSRect(x: 0, y: 0, width: 30, height: 30))
    var onHistoryChange: (() -> Void)?
    private var filterSource: ClipSource?
    private lazy var filterButton = NSButton(title: "", target: self, action: #selector(showSources))
    private var sourceIcons = [String: NSImage]()
    private var displayingResults = false
    private var previewTask: Task<Void, Never>?
    private var pendingMatchOffset = 0
    private var matches = PreviewMatches("", tokens: [])
    private var matchIndex = 0
    private var expanded = false
    private lazy var expandButton = NSButton(title: "全文", target: self, action: #selector(toggleExpanded))
    private let settingsMenu: NSMenu
    private let tabs = NSSegmentedControl(labels: ["历史", "收藏"], trackingMode: .selectOne,
                                          target: nil, action: nil)

    private let searchCapsule = NSBox()
    private let searchIcon = NSImageView()
    private let search = NSTextField()
    private let searchCountBadge = NSTextField(labelWithString: "")
    private let clearSearchButton = NSButton()

    private let listBox = NSBox()
    private let scroll = NSScrollView()
    private let table = NSTableView()
    private let emptyStack = NSStackView()
    private let emptyIcon = NSImageView()
    private let message = NSTextField(labelWithString: "")

    private let previewBox = NSBox()
    private let previewMeta = NSTextField(labelWithString: "")
    private let previewHint = NSTextField(labelWithString: "")
    private let previewDivider = NSBox()
    private let previewTextView = NSTextView()

    private let footer = NSTextField(labelWithString: "")
    private let favoriteButton = NSButton(title: "收藏", target: nil, action: nil)
    private let deleteButton = NSButton(title: "删除", target: nil, action: nil)
    private let history: History

    private var results: [Clip] = []
    private var activeSearchTokens: [String] = []
    private var searchTask: Task<Void, Never>?
    private var pendingKeys: [NSEvent] = []
    private var searchVersion = 0
    private var pendingSearchFocus = false
    private var isShowingSettingsMenu = false
    private var liquidGlassEnabled = true
    private var layoutMode: LayoutMode = .horizontal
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

        configurePanel()
        configureToolbar()
        configureSearchCapsule()
        configureListCard()
        configurePreviewCard()
        configureFooter()
        layoutUI()
        applyGlassAppearance()
    }

    private func configurePanel() {
        panel.title = "Paste++"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        panel.delegate = self
        panel.standardWindowButton(.closeButton)?.target = self
        panel.standardWindowButton(.closeButton)?.action = #selector(cancel)
        panel.handleKey = { [weak self] in self?.handleKey($0) ?? false }
    }

    private func configureToolbar() {
        tabs.selectedSegment = 0
        tabs.segmentStyle = .automatic
        tabs.setWidth(82, forSegment: 0)
        tabs.setWidth(82, forSegment: 1)
        tabs.setImage(
            NSImage(systemSymbolName: "clock", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium)),
            forSegment: 0
        )
        tabs.setImage(
            NSImage(systemSymbolName: "star.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11.5, weight: .medium)),
            forSegment: 1
        )
        tabs.target = self
        tabs.action = #selector(switchTab)
        tabs.setAccessibilityLabel("记录类别")
        if #available(macOS 26.0, *) {
            tabs.borderShape = .capsule
        }

        settingsButton.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: "设置")
        settingsButton.symbolConfiguration = .init(pointSize: 14, weight: .medium)
        settingsButton.bezelStyle = .accessoryBarAction
        settingsButton.toolTip = "设置"
        settingsButton.setAccessibilityLabel("设置")
        settingsButton.target = self
        settingsButton.action = #selector(showSettings)

        let toolbar = NSToolbar(identifier: "pasteplusplus.toolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconOnly
        toolbar.showsBaselineSeparator = false
        toolbar.centeredItemIdentifiers = [ToolbarItemID.tabs]
        panel.toolbar = toolbar
        panel.toolbarStyle = .unified
    }

    private func configureSearchCapsule() {
        searchCapsule.boxType = .custom
        searchCapsule.cornerRadius = 20
        searchCapsule.borderWidth = 0.75
        searchCapsule.contentViewMargins = .zero

        let click = NSClickGestureRecognizer(target: self, action: #selector(focusSearchFromCapsule))
        searchCapsule.addGestureRecognizer(click)

        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchIcon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        searchIcon.contentTintColor = .secondaryLabelColor

        search.isBordered = false
        search.drawsBackground = false
        search.focusRingType = .none
        search.placeholderString = "搜索剪贴板历史（空格分隔多关键词）"
        search.setAccessibilityLabel("搜索剪贴板历史")
        search.font = .systemFont(ofSize: 15.5, weight: .regular)
        search.cell?.sendsActionOnEndEditing = false
        search.delegate = self

        searchCountBadge.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        searchCountBadge.textColor = .tertiaryLabelColor
        searchCountBadge.alignment = .right
        searchCountBadge.setContentHuggingPriority(.required, for: .horizontal)
        searchCountBadge.setContentCompressionResistancePriority(.required, for: .horizontal)

        clearSearchButton.isBordered = false
        clearSearchButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "清除搜索")
        clearSearchButton.symbolConfiguration = .init(pointSize: 14, weight: .regular)
        clearSearchButton.contentTintColor = .secondaryLabelColor
        clearSearchButton.toolTip = "清除搜索"
        clearSearchButton.target = self
        clearSearchButton.action = #selector(clearSearch)
        clearSearchButton.isHidden = true

        filterButton.isBordered = false
        filterButton.symbolConfiguration = .init(pointSize: 16, weight: .regular)
        filterButton.imagePosition = .imageLeading
        filterButton.font = .systemFont(ofSize: 11)
        filterButton.cell?.lineBreakMode = .byTruncatingTail
        filterButton.toolTip = "按来源应用筛选"
        filterButton.setAccessibilityLabel("按来源应用筛选")
        if let capsuleContent = searchCapsule.contentView {
            for view in [searchIcon, search, searchCountBadge, clearSearchButton, filterButton] {
                view.translatesAutoresizingMaskIntoConstraints = false
                capsuleContent.addSubview(view)
            }
            NSLayoutConstraint.activate([
                searchIcon.leadingAnchor.constraint(equalTo: capsuleContent.leadingAnchor, constant: 14),
                searchIcon.centerYAnchor.constraint(equalTo: capsuleContent.centerYAnchor),
                searchIcon.widthAnchor.constraint(equalToConstant: 18),
                searchIcon.heightAnchor.constraint(equalToConstant: 18),

                search.leadingAnchor.constraint(equalTo: searchIcon.trailingAnchor, constant: 8),
                search.trailingAnchor.constraint(equalTo: searchCountBadge.leadingAnchor, constant: -8),
                search.centerYAnchor.constraint(equalTo: capsuleContent.centerYAnchor),

                filterButton.trailingAnchor.constraint(equalTo: capsuleContent.trailingAnchor, constant: -10),
                filterButton.centerYAnchor.constraint(equalTo: capsuleContent.centerYAnchor),
                filterButton.widthAnchor.constraint(lessThanOrEqualToConstant: 112),
                searchCountBadge.trailingAnchor.constraint(equalTo: filterButton.leadingAnchor, constant: -8),
                searchCountBadge.centerYAnchor.constraint(equalTo: capsuleContent.centerYAnchor),

                clearSearchButton.trailingAnchor.constraint(equalTo: filterButton.leadingAnchor, constant: -8),
                clearSearchButton.centerYAnchor.constraint(equalTo: capsuleContent.centerYAnchor),
                clearSearchButton.widthAnchor.constraint(equalToConstant: 20),
                clearSearchButton.heightAnchor.constraint(equalToConstant: 20)
            ])
        }
    }

    private func configureListCard() {
        let column = NSTableColumn(identifier: .init("clip"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 40
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.style = .inset
        table.setAccessibilityLabel("剪贴板历史")
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClick)

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        listBox.boxType = .custom
        listBox.cornerRadius = 14
        listBox.borderWidth = 0.75
        listBox.contentViewMargins = .zero
        if let listContent = listBox.contentView {
            scroll.translatesAutoresizingMaskIntoConstraints = false
            listContent.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: listContent.topAnchor, constant: 4),
                scroll.leadingAnchor.constraint(equalTo: listContent.leadingAnchor),
                scroll.trailingAnchor.constraint(equalTo: listContent.trailingAnchor),
                scroll.bottomAnchor.constraint(equalTo: listContent.bottomAnchor, constant: -4)
            ])
        }

        emptyIcon.symbolConfiguration = .init(pointSize: 24, weight: .light)
        emptyIcon.contentTintColor = .tertiaryLabelColor
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 13.5, weight: .regular)
        emptyStack.orientation = .vertical
        emptyStack.alignment = .centerX
        emptyStack.spacing = 8
        emptyStack.addArrangedSubview(emptyIcon)
        emptyStack.addArrangedSubview(message)
    }

    private func configurePreviewCard() {
        previewBox.boxType = .custom
        previewBox.cornerRadius = 14
        previewBox.borderWidth = 0.75
        previewBox.contentViewMargins = .zero

        previewMeta.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        previewMeta.textColor = .secondaryLabelColor
        previewMeta.lineBreakMode = .byTruncatingTail
        previewMeta.setAccessibilityLabel("预览元信息")
        previewMeta.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        previewHint.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        previewHint.textColor = .tertiaryLabelColor
        previewHint.alignment = .right
        previewHint.setContentHuggingPriority(.required, for: .horizontal)
        previewHint.setContentCompressionResistancePriority(.required, for: .horizontal)

        expandButton.bezelStyle = .inline
        expandButton.controlSize = .small
        expandButton.isHidden = true
        previewDivider.boxType = .custom
        previewDivider.borderWidth = 0

        previewTextView.isEditable = false
        previewTextView.isSelectable = true
        previewTextView.isRichText = true
        previewTextView.drawsBackground = false
        previewTextView.isVerticallyResizable = true
        previewTextView.isHorizontallyResizable = false
        previewTextView.autoresizingMask = [.width]
        previewTextView.textContainerInset = NSSize(width: 8, height: 6)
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
            for view in [previewMeta, previewHint, expandButton, previewDivider, previewScroll] {
                view.translatesAutoresizingMaskIntoConstraints = false
                previewContent.addSubview(view)
            }
            NSLayoutConstraint.activate([
                previewMeta.topAnchor.constraint(equalTo: previewContent.topAnchor, constant: 8),
                previewMeta.leadingAnchor.constraint(equalTo: previewContent.leadingAnchor, constant: 12),
                previewMeta.trailingAnchor.constraint(equalTo: previewHint.leadingAnchor, constant: -10),

                previewHint.centerYAnchor.constraint(equalTo: previewMeta.centerYAnchor),
                previewHint.trailingAnchor.constraint(equalTo: expandButton.leadingAnchor, constant: -4),
                expandButton.centerYAnchor.constraint(equalTo: previewMeta.centerYAnchor),
                expandButton.trailingAnchor.constraint(equalTo: previewContent.trailingAnchor, constant: -8),
                expandButton.widthAnchor.constraint(equalToConstant: 42),

                previewDivider.topAnchor.constraint(equalTo: previewMeta.bottomAnchor, constant: 7),
                previewDivider.leadingAnchor.constraint(equalTo: previewContent.leadingAnchor, constant: 12),
                previewDivider.trailingAnchor.constraint(equalTo: previewContent.trailingAnchor, constant: -12),
                previewDivider.heightAnchor.constraint(equalToConstant: 0.5),

                previewScroll.topAnchor.constraint(equalTo: previewDivider.bottomAnchor, constant: 2),
                previewScroll.leadingAnchor.constraint(equalTo: previewContent.leadingAnchor, constant: 4),
                previewScroll.trailingAnchor.constraint(equalTo: previewContent.trailingAnchor, constant: -4),
                previewScroll.bottomAnchor.constraint(equalTo: previewContent.bottomAnchor, constant: -6)
            ])
        }
    }

    private func configureFooter() {
        footer.textColor = .secondaryLabelColor
        footer.font = .systemFont(ofSize: 11.5, weight: .regular)
        footer.lineBreakMode = .byTruncatingTail

        favoriteButton.target = self
        favoriteButton.action = #selector(saveFavorite)
        favoriteButton.imagePosition = .imageLeading
        favoriteButton.font = .systemFont(ofSize: 12.5, weight: .medium)
        favoriteButton.toolTip = "收藏选中项 (⌘S)"
        favoriteButton.isEnabled = false

        deleteButton.target = self
        deleteButton.action = #selector(deleteSelected)
        deleteButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        deleteButton.imagePosition = .imageLeading
        deleteButton.font = .systemFont(ofSize: 12.5, weight: .medium)
        deleteButton.contentTintColor = .systemRed
        deleteButton.toolTip = "删除选中项 (⌫ / ⌘⌫)"
        deleteButton.setAccessibilityLabel("删除选中项")
        deleteButton.isHidden = true
    }

    private func layoutUI() {
        uiContainer.autoresizingMask = [.width, .height]
        for view in [searchCapsule, listBox, emptyStack, previewBox, footer, favoriteButton, deleteButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            uiContainer.addSubview(view)
        }

        let topConstraint = searchCapsule.topAnchor.constraint(
            equalTo: uiContainer.topAnchor,
            constant: computedHeaderInset()
        )
        searchTopConstraint = topConstraint

        NSLayoutConstraint.activate([
            topConstraint,
            searchCapsule.leadingAnchor.constraint(equalTo: uiContainer.leadingAnchor, constant: 16),
            searchCapsule.trailingAnchor.constraint(equalTo: uiContainer.trailingAnchor, constant: -16),
            searchCapsule.heightAnchor.constraint(equalToConstant: 40),

            footer.leadingAnchor.constraint(equalTo: searchCapsule.leadingAnchor, constant: 4),
            footer.trailingAnchor.constraint(equalTo: favoriteButton.leadingAnchor, constant: -12),
            footer.centerYAnchor.constraint(equalTo: favoriteButton.centerYAnchor),

            favoriteButton.trailingAnchor.constraint(equalTo: deleteButton.leadingAnchor, constant: -8),
            favoriteButton.bottomAnchor.constraint(equalTo: uiContainer.bottomAnchor, constant: -12),
            favoriteButton.widthAnchor.constraint(equalToConstant: 84),
            favoriteButton.heightAnchor.constraint(equalToConstant: 28),

            deleteButton.trailingAnchor.constraint(equalTo: searchCapsule.trailingAnchor),
            deleteButton.bottomAnchor.constraint(equalTo: uiContainer.bottomAnchor, constant: -12),
            deleteButton.widthAnchor.constraint(equalToConstant: 78),
            deleteButton.heightAnchor.constraint(equalToConstant: 28),

            emptyStack.centerXAnchor.constraint(equalTo: listBox.centerXAnchor),
            emptyStack.centerYAnchor.constraint(equalTo: listBox.centerYAnchor)
        ])

        verticalLayoutConstraints = [
            listBox.topAnchor.constraint(equalTo: searchCapsule.bottomAnchor, constant: 10),
            listBox.leadingAnchor.constraint(equalTo: searchCapsule.leadingAnchor),
            listBox.trailingAnchor.constraint(equalTo: searchCapsule.trailingAnchor),
            listBox.bottomAnchor.constraint(equalTo: previewBox.topAnchor, constant: -10),

            previewBox.leadingAnchor.constraint(equalTo: searchCapsule.leadingAnchor),
            previewBox.trailingAnchor.constraint(equalTo: searchCapsule.trailingAnchor),
            previewBox.bottomAnchor.constraint(equalTo: favoriteButton.topAnchor, constant: -10),
            previewBox.heightAnchor.constraint(equalToConstant: 118)
        ]

        horizontalLayoutConstraints = [
            listBox.topAnchor.constraint(equalTo: searchCapsule.bottomAnchor, constant: 10),
            listBox.leadingAnchor.constraint(equalTo: searchCapsule.leadingAnchor),
            listBox.bottomAnchor.constraint(equalTo: favoriteButton.topAnchor, constant: -10),
            listBox.widthAnchor.constraint(equalTo: searchCapsule.widthAnchor, multiplier: 0.47),

            previewBox.topAnchor.constraint(equalTo: searchCapsule.bottomAnchor, constant: 10),
            previewBox.leadingAnchor.constraint(equalTo: listBox.trailingAnchor, constant: 10),
            previewBox.trailingAnchor.constraint(equalTo: searchCapsule.trailingAnchor),
            previewBox.bottomAnchor.constraint(equalTo: favoriteButton.topAnchor, constant: -10)
        ]

        NSLayoutConstraint.activate(horizontalLayoutConstraints)
    }

    func updateLayoutMode(_ mode: LayoutMode, animated: Bool = true) {
        let changed = layoutMode != mode
        layoutMode = mode

        if mode == .vertical {
            NSLayoutConstraint.deactivate(horizontalLayoutConstraints)
            NSLayoutConstraint.activate(verticalLayoutConstraints)
        } else {
            NSLayoutConstraint.deactivate(verticalLayoutConstraints)
            NSLayoutConstraint.activate(horizontalLayoutConstraints)
        }

        let targetSize = mode.panelSize
        let currentFrame = panel.frame
        if currentFrame.size != targetSize {
            var newOrigin = NSPoint(
                x: currentFrame.midX - targetSize.width / 2,
                y: currentFrame.midY - targetSize.height / 2
            )
            let screen = panel.screen
                ?? NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) }
                ?? NSScreen.main
            if let visible = screen?.visibleFrame {
                newOrigin.x = max(visible.minX + 12, min(visible.maxX - targetSize.width - 12, newOrigin.x))
                newOrigin.y = max(visible.minY + 12, min(visible.maxY - targetSize.height - 12, newOrigin.y))
            }
            let newFrame = NSRect(origin: newOrigin, size: targetSize)
            panel.setFrame(newFrame, display: true, animate: animated && panel.isVisible && changed)
        }

        let contentSize = panel.contentRect(forFrameRect: panel.frame).size
        let contentBounds = NSRect(origin: .zero, size: contentSize)
        glassHostView?.frame = contentBounds
        uiContainer.frame = contentBounds
        searchTopConstraint?.constant = computedHeaderInset()
        table.sizeLastColumnToFit()
        panel.contentView?.needsLayout = true
        panel.invalidateShadow()
    }

    private func computedHeaderInset() -> CGFloat {
        let chromeHeight = panel.frame.height - panel.contentLayoutRect.height
        return max(48, chromeHeight + 4)
    }

    // MARK: - NSToolbarDelegate

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, ToolbarItemID.tabs, ToolbarItemID.settings]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, ToolbarItemID.tabs, .flexibleSpace, ToolbarItemID.settings]
    }

    func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarItemID.tabs:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "记录类别"
            item.view = tabs
            return item
        case ToolbarItemID.settings:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.label = "设置"
            item.view = settingsButton
            return item
        default:
            return nil
        }
    }

    // MARK: - Liquid Glass Styling

    func updateGlassAppearance(enabled: Bool) {
        liquidGlassEnabled = enabled
        applyGlassAppearance()
    }

    func refreshAppearance() {
        applyGlassAppearance()
    }

    private func applyGlassAppearance() {
        let wasEditingSearch = isEditingSearch
        let contentSize = panel.contentRect(forFrameRect: panel.frame).size
        let contentBounds = NSRect(origin: .zero, size: contentSize)

        searchTopConstraint?.constant = computedHeaderInset()

        if liquidGlassEnabled {
            panel.isOpaque = false
            panel.backgroundColor = .clear

            if #available(macOS 26.0, *) {
                let glassView: NSGlassEffectView
                if let existing = glassHostView as? NSGlassEffectView {
                    glassView = existing
                } else {
                    glassView = NSGlassEffectView(frame: contentBounds)
                    glassView.autoresizingMask = [.width, .height]
                    glassView.cornerRadius = 18
                    if #available(macOS 27.0, *) {
                        glassView.effectIsInteractive = true
                    }
                    glassHostView = glassView
                }

                glassView.style = .clear
                glassView.tintColor = Self.dynamicColor(.windowBackgroundColor, alpha: 0.11)

                uiContainer.frame = contentBounds
                if glassView.contentView !== uiContainer {
                    glassView.contentView = uiContainer
                }
                if panel.contentView !== glassView {
                    glassView.frame = contentBounds
                    panel.contentView = glassView
                }

                favoriteButton.bezelStyle = .glass
                favoriteButton.borderShape = .capsule
                deleteButton.bezelStyle = .glass
                deleteButton.borderShape = .capsule
                settingsButton.bezelStyle = .glass
                settingsButton.borderShape = .circle
            } else {
                let effectView: NSVisualEffectView
                if let existing = glassHostView as? NSVisualEffectView {
                    effectView = existing
                } else {
                    effectView = NSVisualEffectView(frame: contentBounds)
                    effectView.autoresizingMask = [.width, .height]
                    effectView.blendingMode = .behindWindow
                    effectView.state = .followsWindowActiveState
                    glassHostView = effectView
                }
                effectView.material = .hudWindow
                uiContainer.frame = effectView.bounds
                if uiContainer.superview !== effectView {
                    uiContainer.removeFromSuperview()
                    effectView.addSubview(uiContainer)
                }
                if panel.contentView !== effectView {
                    effectView.frame = contentBounds
                    panel.contentView = effectView
                }

                favoriteButton.bezelStyle = .rounded
                deleteButton.bezelStyle = .rounded
                settingsButton.bezelStyle = .accessoryBarAction
            }

            let rimColor = Self.dynamicColor(.separatorColor, alpha: 0.27)
            searchCapsule.fillColor = Self.dynamicColor(.controlBackgroundColor, alpha: 0.32)
            searchCapsule.borderColor = rimColor

            scroll.drawsBackground = false
            table.backgroundColor = .clear
            table.usesAlternatingRowBackgroundColors = false

            listBox.fillColor = Self.dynamicColor(.controlBackgroundColor, alpha: 0.25)
            listBox.borderColor = rimColor

            previewBox.fillColor = Self.dynamicColor(.controlBackgroundColor, alpha: 0.32)
            previewBox.borderColor = rimColor
            previewDivider.fillColor = rimColor
        } else {
            panel.isOpaque = true
            panel.backgroundColor = .windowBackgroundColor

            if #available(macOS 26.0, *), let glassView = glassHostView as? NSGlassEffectView {
                glassView.contentView = nil
            } else {
                uiContainer.removeFromSuperview()
            }
            if panel.contentView !== uiContainer {
                uiContainer.frame = contentBounds
                panel.contentView = uiContainer
            }

            favoriteButton.bezelStyle = .rounded
            deleteButton.bezelStyle = .rounded
            settingsButton.bezelStyle = .accessoryBarAction

            searchCapsule.fillColor = .textBackgroundColor
            searchCapsule.borderColor = .separatorColor

            scroll.drawsBackground = false
            table.backgroundColor = .clear
            table.usesAlternatingRowBackgroundColors = true

            listBox.fillColor = .controlBackgroundColor
            listBox.borderColor = .separatorColor

            previewBox.fillColor = .controlBackgroundColor
            previewBox.borderColor = .separatorColor
            previewDivider.fillColor = .separatorColor
        }

        updateActionButtons()
        if wasEditingSearch && panel.isVisible {
            panel.makeFirstResponder(search)
        }
        panel.contentView?.needsDisplay = true
        panel.invalidateShadow()
    }

    // MARK: - Presentation & Focus

    func show() {
        filterSource = nil
        search.stringValue = ""
        searchTopConstraint?.constant = computedHeaderInset()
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
        cancelSearch()
        previewTask?.cancel()
        previewTask = nil
        pendingSearchFocus = false
        panel.orderOut(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        guard pendingSearchFocus else { return }
        focusSearchField()
    }

    func windowDidResignKey(_ notification: Notification) {
        pendingKeys.removeAll()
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

    @objc private func focusSearchFromCapsule() {
        focusSearchField()
    }

    @objc private func clearSearch() {
        search.stringValue = ""
        refresh(resetSelection: true)
        focusSearchField()
    }

    @objc func showSettings() {
        guard panel.isVisible, NSApp.modalWindow == nil else { return }
        isShowingSettingsMenu = true
        let point = NSPoint(x: settingsButton.bounds.maxX - settingsMenu.size.width,
                            y: settingsButton.bounds.minY - 4)
        settingsMenu.popUp(positioning: nil, at: point, in: settingsButton)
        isShowingSettingsMenu = false
        if hideOnDeactivate, panel.isVisible, !NSApp.isActive, NSApp.modalWindow == nil {
            hide()
            onDismiss?()
        }
    }

    // MARK: - Refresh & Search

    @objc private func showSources() {
        let menu = NSMenu()
        var sources = [String: ClipSource]()
        for clip in history.search("", in: selectedTab) {
            if let source = clip.source { sources[source.id] = source }
        }
        func add(_ source: ClipSource?) {
            let item = menu.addItem(withTitle: source?.name ?? "全部来源", action: #selector(selectSource(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = source
            item.state = source?.id == filterSource?.id ? .on : .off
        }
        add(nil)
        for source in sources.values.sorted(by: { $0.name < $1.name }) { add(source) }
        menu.popUp(positioning: nil, at: .zero, in: filterButton)
    }

    @objc private func selectSource(_ sender: NSMenuItem) {
        filterSource = sender.representedObject as? ClipSource
        refresh(resetSelection: true)
        panel.makeFirstResponder(search)
    }

    private func cancelSearch() {
        searchVersion += 1
        searchTask?.cancel()
        searchTask = nil
        pendingKeys.removeAll()
    }

    func refresh(resetSelection: Bool = false) {
        cancelSearch()
        let tokens = History.searchTokens(for: search.stringValue)
        let entries = history.search("", in: selectedTab)
        let source = filterSource?.id
        if tokens.isEmpty {
            display(History.filter(entries, tokens: [], source: source), tokens: [], reset: resetSelection)
            return
        }
        let version = searchVersion
        favoriteButton.isEnabled = false
        deleteButton.isEnabled = false
        footer.stringValue = "正在搜索…"
        let work = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(50))
            return History.filter(entries, tokens: tokens, source: source)
        }
        searchTask = Task { [weak self] in
            let found = await withTaskCancellationHandler {
                await work.value
            } onCancel: { work.cancel() }
            guard let self, !Task.isCancelled, self.searchVersion == version else { return }
            self.searchTask = nil
            self.display(found, tokens: tokens, reset: resetSelection)
            let keys = self.pendingKeys
            self.pendingKeys.removeAll()
            for key in keys where self.searchVersion == version { _ = self.handleKey(key) }
        }
    }

    private func display(_ found: [Clip], tokens: [String], reset resetSelection: Bool) {
        let previous = table.selectedRow
        let selected = results.indices.contains(previous) ? results[previous] : nil
        activeSearchTokens = tokens
        results = found
        filterButton.title = filterSource?.name ?? ""
        filterButton.image = NSImage(systemSymbolName: filterSource == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill", accessibilityDescription: nil)
        displayingResults = true
        table.reloadData()

        let hasSearchText = !search.stringValue.isEmpty
        clearSearchButton.isHidden = !hasSearchText
        searchCountBadge.isHidden = hasSearchText

        if filterSource != nil {
            searchCountBadge.stringValue = "\(results.count) 条"
        } else if selectedTab == .favorites {
            searchCountBadge.stringValue = "\(results.count) 条收藏"
        } else {
            searchCountBadge.stringValue = "\(history.clips.count)/\(history.limit)"
        }

        if results.isEmpty {
            if activeSearchTokens.isEmpty && filterSource == nil {
                emptyIcon.image = NSImage(
                    systemSymbolName: selectedTab == .recent ? "clipboard" : "star",
                    accessibilityDescription: nil
                )
                message.stringValue = selectedTab == .recent
                    ? "复制的文本会出现在这里"
                    : "在「历史」中选择一条记录并按 ⌘S 收藏"
            } else {
                emptyIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
                message.stringValue = "没有匹配的记录"
            }
        } else {
            let retained = selected.flatMap { clip in
                results.firstIndex { $0.rowID == clip.rowID }
            }
            select(resetSelection ? 0 : retained ?? 0)
        }
        emptyStack.isHidden = !results.isEmpty

        if selectedTab == .favorites {
            let deleteHint = hasSearchText ? "⌘⌫ 删除" : "⌫ 删除"
            footer.stringValue = "↑↓ 选择   ·   Tab 切换   ·   \(deleteHint)   ·   ↩ 粘贴   ·   Esc 关闭"
            footer.textColor = .secondaryLabelColor
        } else if history.remainingCapacity == 0 {
            footer.stringValue = "已达 \(history.limit) 条上限，新记录将替换最旧项   ·   ↩ 粘贴   ·   Esc 关闭"
            footer.textColor = .secondaryLabelColor
        } else {
            footer.stringValue = "↑↓ 选择   ·   Tab 切换   ·   ⌘S 收藏   ·   ↩ 粘贴   ·   Esc 关闭"
            footer.textColor = .secondaryLabelColor
        }

        displayingResults = false
        updateActionButtons()
        updatePreview()
    }

    func controlTextDidChange(_ notification: Notification) {
        let hasText = !search.stringValue.isEmpty
        clearSearchButton.isHidden = !hasText
        searchCountBadge.isHidden = hasText

        refresh(resetSelection: true)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !displayingResults else { return }
        updateActionButtons()
        updatePreview()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        results.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell: ClipCellView
        if let existing = tableView.makeView(withIdentifier: ClipCellView.reuseIdentifier, owner: nil) as? ClipCellView {
            cell = existing
        } else {
            cell = ClipCellView()
        }

        let clip = results[row]
        let isFav = selectedTab == .favorites || history.isFavorite(clip)
        if let source = clip.source, sourceIcons[source.id] == nil,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: source.id) {
            sourceIcons[source.id] = NSWorkspace.shared.icon(forFile: url.path)
        }
        cell.iconView.toolTip = clip.source?.name
        if let id = clip.source?.id, let image = sourceIcons[id] {
            cell.iconView.image = image
            cell.iconView.contentTintColor = nil
        } else if isFav {
            cell.iconView.image = NSImage(systemSymbolName: "star.fill", accessibilityDescription: "已收藏")
            cell.iconView.contentTintColor = .systemYellow
        } else {
            cell.iconView.image = NSImage(systemSymbolName: "text.alignleft", accessibilityDescription: nil)
            cell.iconView.contentTintColor = .tertiaryLabelColor
        }

        let display = displayText(for: clip.text)
        let (attributed, _) = highlightedText(
            display,
            font: ClipCellView.titleFont,
            highlightFont: ClipCellView.highlightFont,
            tokens: activeSearchTokens
        )
        cell.titleLabel.attributedStringValue = attributed
        cell.timeLabel.stringValue = (isFav && clip.source != nil ? "★ " : "") + Self.formatShortTimestamp(clip.copiedAt)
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
        highlightFont: NSFont,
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
        let highlightColor = NSColor.systemYellow.withAlphaComponent(0.32)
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

    // MARK: - Preview

    @objc private func toggleExpanded() {
        expanded.toggle()
        updatePreview(reset: false)
    }

    private func updatePreview(reset: Bool = true) {
        if reset {
            previewTask?.cancel()
            previewTask = nil
            pendingMatchOffset = 0
            matchIndex = 0
            expanded = false
        }
        expandButton.isHidden = true
        let row = table.selectedRow
        guard results.indices.contains(row) else {
            matches = PreviewMatches("", tokens: [])
            previewMeta.toolTip = nil
            previewMeta.stringValue = "全文预览"
            previewHint.stringValue = ""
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
        if reset {
            let tokens = activeSearchTokens
            if clip.text.utf8.count > 32_768 {
                previewMeta.stringValue = "正在准备预览…"
                previewMeta.toolTip = nil
                previewHint.stringValue = ""
                previewTextView.string = ""
                let work = Task.detached(priority: .userInitiated) {
                    Self.preparePreview(clip, tokens: tokens)
                }
                previewTask = Task { [weak self] in
                    let prepared = await withTaskCancellationHandler {
                        await work.value
                    } onCancel: { work.cancel() }
                    guard let self, !Task.isCancelled else { return }
                    self.previewTask = nil
                    self.applyPreview(clip, prepared)
                    self.updatePreview(reset: false)
                }
                return
            }
            applyPreview(clip, Self.preparePreview(clip, tokens: tokens))
        }
        let count = matches.ranges.count
        previewHint.stringValue = count > 0 ? "\(matchIndex + 1)/\(count)  ⇧⌘G / ⌘G" : "⌫ 删除  ·  ↩ 粘贴"
        expandButton.isHidden = clip.text.utf16.count <= Self.previewCharacterLimit
        expandButton.title = expanded ? "收起" : "全文"
        let (previewString, current) = matches.excerpt(clip.text, index: matchIndex,
            limit: expanded ? Int.max : Self.previewCharacterLimit)
        let (attributed, _) = highlightedText(
            previewString,
            font: Self.previewFont,
            highlightFont: Self.previewHighlightFont,
            tokens: expanded && count > 5000 ? [] : activeSearchTokens
        )
        previewTextView.textStorage?.setAttributedString(attributed)
        if let current {
            previewTextView.textStorage?.addAttribute(.backgroundColor, value: NSColor.systemOrange.withAlphaComponent(0.6), range: current)
            previewTextView.scrollRangeToVisible(current)
        } else {
            previewTextView.scroll(.zero)
        }
    }

    private struct PreparedPreview: Sendable {
        let characters: Int
        let lines: Int
        let matches: PreviewMatches
    }

    nonisolated private static func preparePreview(_ clip: Clip, tokens: [String]) -> PreparedPreview {
        let lines = clip.text.reduce(1) { $0 + ($1.isNewline ? 1 : 0) }
        return PreparedPreview(characters: clip.text.count, lines: lines,
                               matches: PreviewMatches(clip.text, tokens: tokens))
    }

    private func applyPreview(_ clip: Clip, _ result: PreparedPreview) {
        var parts = [Self.formatTimestamp(clip.copiedAt), "\(result.characters) 字符"]
        if result.lines > 1 { parts.append("\(result.lines) 行") }
        if history.isFavorite(clip) { parts.append("★ 已收藏") }
        if let source = clip.source { parts.insert(source.name, at: 0) }
        previewMeta.toolTip = parts.joined(separator: " · ")
        previewMeta.stringValue = parts.joined(separator: "  ·  ")
        matches = result.matches
        let count = matches.ranges.count
        if count > 0 { matchIndex = (pendingMatchOffset % count + count) % count }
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

    private static func formatShortTimestamp(_ date: Date, now: Date = Date()) -> String {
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
        return shortDateFormatter.string(from: date)
    }

    // MARK: - Keyboard Navigation

    private func handleKey(_ event: NSEvent) -> Bool {
        guard (panel.firstResponder as? NSTextView)?.hasMarkedText() != true else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])

        if searchTask != nil {
            let navigation = modifiers.isEmpty && [125, 126, 36, 76].contains(event.keyCode)
            let action = modifiers == .command && [1, 51, 117].contains(event.keyCode)
            let find = event.keyCode == 5 && (modifiers == .command || modifiers == [.command, .shift])
            if navigation || action || find {
                pendingKeys.append(event)
                return true
            }
        }
        if event.keyCode == 5 && (modifiers == .command || modifiers == [.command, .shift]) {
            if previewTask != nil {
                pendingMatchOffset += modifiers.contains(.shift) ? -1 : 1
                return true
            }
            let count = matches.ranges.count
            guard count > 0 else { return true }
            matchIndex = (matchIndex + (modifiers.contains(.shift) ? count - 1 : 1)) % count
            updatePreview(reset: false)
            return true
        }

        if modifiers == .command {
            switch event.keyCode {
            case 1:
                guard selectedTab == .recent else { return false }
                saveFavorite()
                return true
            case 18:
                selectTab(0)
                return true
            case 19:
                selectTab(1)
                return true
            case 51, 117:
                confirmDeleteSelected(row: table.selectedRow)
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
            if !results.isEmpty {
                let offset = event.keyCode == 125 ? 1 : -1
                select(max(0, min(results.count - 1, table.selectedRow + offset)))
            }
        case 36, 76:
            choose(row: table.selectedRow)
        case 51, 117:
            guard search.stringValue.isEmpty || !isEditingSearch else { return false }
            confirmDeleteSelected(row: table.selectedRow)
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
        filterSource = nil
        let placeholder = selectedTab == .recent
            ? "搜索剪贴板历史（空格分隔多关键词）"
            : "搜索收藏（空格分隔多关键词）"
        search.placeholderString = placeholder
        search.setAccessibilityLabel(selectedTab == .recent ? "搜索剪贴板历史" : "搜索收藏")
        table.setAccessibilityLabel(selectedTab == .recent ? "剪贴板历史" : "收藏记录")
        refresh(resetSelection: true)
        panel.makeFirstResponder(search)
    }

    // MARK: - Actions

    private func updateActionButtons() {
        let row = table.selectedRow
        let hasSelection = searchTask == nil && results.indices.contains(row)
        let alreadySaved = hasSelection && history.isFavorite(results[row])

        favoriteButton.isHidden = selectedTab == .favorites
        favoriteButton.title = alreadySaved ? "已收藏" : "收藏"
        favoriteButton.image = NSImage(
            systemSymbolName: alreadySaved ? "star.fill" : "star",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        favoriteButton.contentTintColor = alreadySaved ? .systemYellow : nil
        favoriteButton.isEnabled = selectedTab == .recent && hasSelection && !alreadySaved

        if #available(macOS 26.0, *), liquidGlassEnabled {
            favoriteButton.tintProminence = favoriteButton.isEnabled ? .secondary : .none
        }

        deleteButton.isHidden = false
        deleteButton.isEnabled = hasSelection
    }

    @objc private func saveFavorite() {
        guard searchTask == nil else { return }
        let row = table.selectedRow
        guard selectedTab == .recent, results.indices.contains(row) else { return }
        do {
            try history.addFavorite(results[row])
            table.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
            updateActionButtons()
            updatePreview()
        } catch {
            footer.stringValue = "收藏保存失败，请重试。"
        }
    }

    @objc private func deleteSelected() {
        confirmDeleteSelected(row: table.selectedRow)
    }

    private func confirmDeleteSelected(row: Int) {
        guard searchTask == nil, results.indices.contains(row) else { return }
        let favorite = selectedTab == .favorites
        let clip = results[row]
        NSApp.activateForcingFocus()
        panel.makeKeyAndOrderFront(nil)

        let alert = NSAlert()
        alert.messageText = favorite ? "删除这条收藏？" : "删除这条历史记录？"
        alert.informativeText = "「\(displayText(for: clip.text, limit: 60))」\n" + (favorite ? "历史记录不受影响。" : "收藏不受影响。")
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
            if favorite { try history.removeFavorite(clip) }
            else {
                try history.removeRecent(clip)
                onHistoryChange?()
            }
        } catch {
            footer.stringValue = "删除失败，请重试。"
            return
        }
        refresh()
        if searchTask == nil && !results.isEmpty { select(min(row, results.count - 1)) }
        panel.makeFirstResponder(search)
    }

    @objc private func doubleClick() {
        choose(row: table.clickedRow)
    }

    private func choose(row: Int) {
        if searchTask == nil && results.indices.contains(row) { onChoose?(results[row]) }
    }

    @objc private func cancel() {
        onCancel?()
    }
}
