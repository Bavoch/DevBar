import AppKit

@MainActor
struct PanelProject {
    struct RenderSignature: Equatable {
        let path: String
        let name: String
        let typeLabel: String
        let detail: String
        let isRunning: Bool
        let operation: String?
        let iconID: ObjectIdentifier?
        let openEnabled: Bool
        let controlTitle: String?
        let controlEnabled: Bool
        let controlHasAction: Bool
    }

    let path: String
    let name: String
    let typeLabel: String
    let detail: String
    let isRunning: Bool
    let icon: NSImage?
    let open: NSMenuItem?
    let control: NSMenuItem?
    let more: NSMenu
    var operation: String? = nil

    var renderSignature: RenderSignature {
        RenderSignature(
            path: path,
            name: name,
            typeLabel: typeLabel,
            detail: detail,
            isRunning: isRunning,
            operation: operation,
            iconID: icon.map(ObjectIdentifier.init),
            openEnabled: open?.isEnabled == true,
            controlTitle: control?.title,
            controlEnabled: control?.isEnabled == true,
            controlHasAction: control?.action != nil
        )
    }
}

@MainActor
private final class PanelScrollView: NSScrollView {
    private static let gutter: CGFloat = 16

    override func tile() {
        super.tile()
        // The list always ends at the original 16 pt panel inset. Its width
        // never depends on overflow or the overlay scroller's visibility.
        var viewport = contentView.frame
        viewport.size.width = max(0, bounds.width - viewport.minX - Self.gutter)
        contentView.frame = viewport
        if let scroller = verticalScroller {
            let width = NSScroller.scrollerWidth(for: .small, scrollerStyle: .overlay)
            var frame = scroller.frame
            frame.origin.x = bounds.maxX - width
            frame.size.width = width
            scroller.frame = frame
        }
    }
}

@MainActor
private final class PanelSearchCell: NSSearchFieldCell {
    // Keep AppKit’s bezel insets for the icons and field editor; the host supplies the visible bezel.
    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
    }
}

@MainActor
private final class PanelSearchField: NSSearchField {
    override class var cellClass: AnyClass? {
        get {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) { return PanelSearchCell.self }
            #endif
            return super.cellClass
        }
        set { super.cellClass = newValue }
    }

    override var needsPanelToBecomeKey: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        window?.makeKey()
        super.mouseDown(with: event)
    }
}

@MainActor
private final class PanelButtonLabel: NSStackView {
    // The entire label remains part of the parent button's click target.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private enum PanelGlass {
    static let height: CGFloat = 32
    // Clear glass lifts dark backdrops more strongly. Tint only the material
    // so the native rim, symbols and activity indicator keep their contrast.
    private static let glassTint = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor.black.withAlphaComponent(dark ? 0.50 : 0.085)
    }
    private static let hoverTint = NSColor(name: nil) { appearance in
        let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return NSColor.black.withAlphaComponent(dark ? 0.25 : 0.16)
    }

    static func setHovered(_ hovered: Bool, on surface: NSView) {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            (surface as? NSGlassEffectView)?.tintColor = hovered ? hoverTint : glassTint
        }
        #endif
    }

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private static func glass(cornerRadius: CGFloat) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        view.style = .clear
        view.tintColor = glassTint
        view.cornerRadius = cornerRadius
        return view
    }
    #endif

    static func surface(for control: NSControl) -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let view = glass(cornerRadius: height / 2)
            view.contentView = control
            return view
        }
        #endif
        return control
    }

}

@MainActor
private final class PanelButton: NSButton {
    var handler: ((NSButton) -> Void)?
    private var hoverTracking: NSTrackingArea?
    private var isHovered = false
    fileprivate weak var actionSurface: NSView?
    override var isEnabled: Bool { didSet { updateHoverAppearance() } }
    override var needsPanelToBecomeKey: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    enum Style { case action, row }
    init(title: String, symbol: String? = nil, style: Style = .action, handler: @escaping (NSButton) -> Void) {
        super.init(frame: .zero)
        self.title = symbol == nil ? title : ""
        self.handler = handler
        controlSize = .large
        switch style {
        case .action:
            bezelStyle = .rounded
            heightAnchor.constraint(equalToConstant: PanelGlass.height).isActive = true
        case .row:
            bezelStyle = .inline
            isBordered = false
            focusRingType = .exterior
        }
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            imagePosition = .imageOnly
            widthAnchor.constraint(equalToConstant: PanelGlass.height).isActive = true
        }
        toolTip = title
        setAccessibilityLabel(title)
        target = self
        action = #selector(invoke)
    }
    required init?(coder: NSCoder) { fatalError() }

    func makeActionSurface() -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            isBordered = false
            bezelStyle = .regularSquare
            contentTintColor = .labelColor
        }
        #endif
        let surface = PanelGlass.surface(for: self)
        actionSurface = surface
        return surface
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        guard actionSurface != nil else { return }
        let tracking = NSTrackingArea(rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(tracking)
        hoverTracking = tracking
        isHovered = window.map { $0.isVisible && visibleRect.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false
        updateHoverAppearance()
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        updateHoverAppearance()
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        updateHoverAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        isHovered = false
        updateHoverAppearance()
    }

    private func updateHoverAppearance() {
        guard let actionSurface else { return }
        let hovered = isHovered && isEnabled && !isHiddenOrHasHiddenAncestor
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            PanelGlass.setHovered(hovered, on: actionSurface)
            return
        }
        #endif
        bezelColor = hovered ? .selectedControlColor : nil
    }

    private weak var iconOnlyLabel: PanelButtonLabel?

    func clearActionLabel() {
        iconOnlyLabel = nil
        subviews.filter { $0 is PanelButtonLabel }.forEach { $0.removeFromSuperview() }
    }

    func setActionLabel(symbol: String, loading: Bool = false) {
        clearActionLabel()
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 13)
        label.textColor = isEnabled || loading ? .labelColor : .disabledControlTextColor
        let icon: NSView
        if loading && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let progress = NSProgressIndicator()
            progress.style = .spinning
            progress.controlSize = .small
            progress.isIndeterminate = true
            progress.startAnimation(nil)
            icon = progress
        } else {
            let image = NSImageView()
            image.image = NSImage(systemSymbolName: loading ? "hourglass" : symbol, accessibilityDescription: nil)
            image.symbolConfiguration = .init(pointSize: 10, weight: .semibold)
            image.contentTintColor = label.textColor
            image.imageScaling = .scaleProportionallyUpOrDown
            icon = image
        }
        let content = PanelButtonLabel(views: title.isEmpty ? [icon] : [icon, label])
        content.orientation = .horizontal
        content.alignment = .centerY
        content.spacing = 4
        title = ""
        addSubview(content)
        let side: CGFloat = loading ? 12 : 10
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: side),
            icon.heightAnchor.constraint(equalToConstant: side),
        ])
        if content.arrangedSubviews.count == 1 {
            iconOnlyLabel = content
            content.setFrameSize(content.fittingSize)
            needsLayout = true
        } else {
            content.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                content.centerXAnchor.constraint(equalTo: centerXAnchor),
                content.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])
        }
    }

    override func layout() {
        super.layout()
        guard let content = iconOnlyLabel else { return }
        // AppKit can extend the cell asymmetrically beyond the visible glass.
        let surface = actionSurface ?? self
        let rect = convert(surface.bounds, from: surface)
        content.setFrameOrigin(NSPoint(x: rect.midX - content.frame.width / 2,
                                       y: rect.midY - content.frame.height / 2))
    }

    @objc private func invoke() { handler?(self) }
}

@MainActor
final class ProjectPanelView: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let search = PanelSearchField()
    private lazy var searchSurface = PanelGlass.surface(for: search)
    private let status = NSTextField(labelWithString: "项目")
    private let table = NSTableView()
    private let scroll = PanelScrollView()
    private let placeholder = NSTextField(labelWithString: "添加你的第一个项目")
    private let stack = NSStackView()
    private let emptyState = NSStackView()
    private let emptyIcon = NSImageView()
    private let emptyHint = NSTextField(wrappingLabelWithString: "点右上角 ＋ 添加本地项目")
    private var models: [PanelProject] = []
    private(set) var visible: [PanelProject] = []
    private var renderedSignatures: [PanelProject.RenderSignature] = []
    private var loadError: String?
    var onAdd: (() -> Void)?
    var onRefresh: (() -> Void)?
    private lazy var refreshButton: PanelButton = PanelButton(title: "刷新", symbol: "arrow.clockwise") { [weak self] _ in
        guard let self, let onRefresh = self.onRefresh, !self.isRefreshing else { return }
        self.refreshReset?.invalidate()
        self.refreshButton.isEnabled = false
        self.refreshButton.imagePosition = .noImage
        self.refreshButton.setAccessibilityLabel("正在刷新")
        self.refreshButton.setActionLabel(symbol: "arrow.clockwise", loading: true)
        onRefresh()
    }
    private var refreshReset: Timer?
    var isRefreshing: Bool { !refreshButton.isEnabled }

    func finishRefresh(succeeded: Bool) {
        refreshButton.clearActionLabel()
        refreshButton.imagePosition = .imageOnly
        refreshButton.isEnabled = true
        refreshButton.setAccessibilityLabel("刷新")
        let normal = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "刷新")
        refreshButton.image = normal
        guard succeeded else { return }
        refreshButton.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: "已刷新")
        refreshReset = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshButton.image = normal }
        }
    }

    var onMore: ((NSView) -> Void)?
    var onClose: (() -> Void)?
    var onResize: ((NSSize) -> Void)?
    override var acceptsFirstResponder: Bool { true }

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 280))
        let title = NSTextField(labelWithString: "DevBar")
        title.font = .systemFont(ofSize: 17, weight: .semibold)
        status.font = .systemFont(ofSize: 11, weight: .medium)
        status.textColor = .secondaryLabelColor
        let identity = NSStackView(views: [title, status])
        identity.orientation = .vertical
        identity.alignment = .leading
        identity.spacing = 3
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [identity, spacer,
            PanelButton(title: "添加项目", symbol: "plus") { [weak self] _ in self?.onAdd?() }.makeActionSurface(),
            refreshButton.makeActionSurface(),
            PanelButton(title: "更多", symbol: "ellipsis") { [weak self] button in self?.onMore?(button) }.makeActionSurface()])
        header.orientation = .horizontal
        header.distribution = .fill
        header.alignment = .centerY
        header.spacing = 8
        header.heightAnchor.constraint(equalToConstant: 44).isActive = true

        search.placeholderString = "搜索项目"
        search.controlSize = .large
        search.focusRingType = .none
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            search.drawsBackground = false
        }
        #endif
        searchSurface.heightAnchor.constraint(equalToConstant: PanelGlass.height).isActive = true
        search.setAccessibilityLabel("搜索项目")
        search.sendsSearchStringImmediately = true
        search.delegate = self
        search.target = self
        search.action = #selector(searchChanged)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("project"))
        column.width = 356
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.rowHeight = 52
        table.intercellSpacing = .zero
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("项目")
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.verticalScroller?.controlSize = .small
        scroll.drawsBackground = false
        scroll.contentView.drawsBackground = false
        placeholder.font = .systemFont(ofSize: 14, weight: .semibold)
        placeholder.textColor = .labelColor
        placeholder.alignment = .center
        emptyIcon.image = NSImage(systemSymbolName: "folder.badge.plus", accessibilityDescription: nil)
        emptyIcon.contentTintColor = .secondaryLabelColor
        emptyIcon.symbolConfiguration = .init(pointSize: 28, weight: .light)
        emptyIcon.heightAnchor.constraint(equalToConstant: 36).isActive = true
        emptyHint.font = .systemFont(ofSize: 12)
        emptyHint.textColor = .secondaryLabelColor
        emptyHint.alignment = .center
        emptyState.orientation = .vertical
        emptyState.alignment = .centerX
        emptyState.spacing = 8
        for item in [emptyIcon, placeholder, emptyHint] { emptyState.addArrangedSubview(item) }
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        // Only the scroll view extends to the panel edge. Its fixed gutter
        // keeps the original row inset whether the thin scrollbar is visible or not.
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 0)
        for view in [header, searchSurface, emptyState, scroll] {
            stack.addArrangedSubview(view)
            let horizontalInset: CGFloat = view === scroll ? 16 : 32
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -horizontalInset).isActive = true
        }
        addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        emptyState.isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        guard search.currentEditor() != nil else { return hit }
        if hit === searchSurface || hit.isDescendant(of: searchSurface) { return hit }
        var ancestor: NSView? = hit
        while let view = ancestor, view !== self {
            if view is NSButton || view is NSScroller || view is PanelProjectCellView { return hit }
            if let field = view as? NSTextField, field.isEditable || field.isSelectable { return hit }
            if view is NSTextView { return hit }
            #if compiler(>=6.2)
            // A glass rim can be the hit target instead of its embedded button.
            if #available(macOS 26.0, *), let glass = view as? NSGlassEffectView, glass.contentView is NSControl { return hit }
            #endif
            ancestor = view.superview
        }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func layout() {
        super.layout()
        // NSScrollView owns the viewport; keep its document table at that width
        // so trailing actions stop before the separate scrollbar lane.
        let width = scroll.contentSize.width
        if width > 0, table.frame.width != width {
            let inset = table.rect(ofColumn: 0).minX
            table.tableColumns[0].width = max(40, width - inset * 2)
            table.setFrameSize(NSSize(width: width, height: table.frame.height))
        }
    }

    func update(_ models: [PanelProject], running: Int, error: String?, scanning: Bool) {
        self.models = models
        loadError = error
        status.stringValue = error == nil ? (scanning ? "正在更新…" : (running == 0 ? "本地项目" : "\(running) 个运行中")) : "状态检测失败"
        status.toolTip = error
        searchSurface.isHidden = models.isEmpty
        placeholder.stringValue = error ?? (scanning ? "正在读取项目…" : "添加你的第一个项目")
        filter()
    }

    func revealProject(_ path: String) {
        guard models.contains(where: { $0.path == path }) else { return }
        search.stringValue = ""
        filter()
        layoutSubtreeIfNeeded()
        if let row = visible.firstIndex(where: { $0.path == path }) {
            table.scrollRowToVisible(row)
            let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? PanelProjectCellView
            cell?.focusPrimaryAction()
        }
    }

    private func filter() {
        let query = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        visible = models.filter { model in
            if query.isEmpty { return true }
            return [model.name, model.path, model.typeLabel, model.detail].contains { $0.localizedCaseInsensitiveContains(query) }
        }
        emptyState.isHidden = !visible.isEmpty
        if visible.isEmpty && !models.isEmpty {
            placeholder.stringValue = "没有匹配的项目"
        }
        emptyIcon.image = NSImage(systemSymbolName: query.isEmpty ? "folder.badge.plus" : "magnifyingglass", accessibilityDescription: nil)
        emptyHint.stringValue = models.isEmpty ? "点右上角 ＋ 添加本地项目"
            : "试试其他名称、目录或地址"
        if loadError != nil {
            placeholder.stringValue = "暂时无法读取项目"
            emptyIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            emptyHint.stringValue = "可点击右上角刷新重试"
        }
        scroll.isHidden = visible.isEmpty
        let nextSignatures = visible.map(\.renderSignature)
        if nextSignatures == renderedSignatures && table.numberOfRows == visible.count {
            for row in 0..<visible.count {
                if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? PanelProjectCellView {
                    cell.updateActions(visible[row])
                }
            }
        } else {
            renderedSignatures = nextSignatures
            table.reloadData()
        }
        let available = (window?.screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        let maximumHeight = max(160, min(560, available * 0.7))
        let chrome: CGFloat = searchSurface.isHidden ? 88 : 132
        let height = min(chrome + (visible.isEmpty ? 120 : CGFloat(visible.count) * table.rowHeight), maximumHeight)
        let size = NSSize(width: 400, height: height)
        if frame.size != size { setFrameSize(size); onResize?(size) }
    }
    @objc private func searchChanged() { filter() }
    func controlTextDidChange(_ notification: Notification) { filter() }
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        escape()
        return true
    }
    private func escape() {
        if search.stringValue.isEmpty { onClose?() }
        else { search.stringValue = ""; filter() }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { escape() }
        else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "f" {
            window?.makeKey(); window?.makeFirstResponder(search)
        } else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "n" { onAdd?() }
        else if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "r" { refreshButton.performClick(nil) }
        else { super.keyDown(with: event) }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { visible.count }
    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = (tableView.makeView(withIdentifier: PanelProjectCellView.identifier, owner: self) as? PanelProjectCellView)
            ?? PanelProjectCellView()
        cell.configure(with: visible[row], perform: Self.perform)
        return cell
    }

    private static func perform(_ item: NSMenuItem?, anchor: NSView) {
        guard let item, item.isEnabled else { return }
        if let submenu = item.submenu { submenu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height), in: anchor) }
        else if let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
    }

    func verifyPrimaryAction(path: String, label: String, enabled: Bool, click: Bool = false) {
        let row = visible.firstIndex { $0.path == path }!
        let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as! PanelProjectCellView
        let button = cell.primaryAction
        precondition(button.accessibilityLabel() == label && button.isEnabled == enabled, "Unexpected primary action: " + label)
        if click { precondition(button.sendAction(button.action, to: button.target)) }
    }

    static func verify(output: String? = nil) {
        let view = ProjectPanelView()
        let window = ProjectPanelWindow()
        window.install(view)
        let menu = NSMenu()
        let control = NSMenuItem(title: "运行", action: nil, keyEquivalent: "")
        let openAction = NSMenuItem(title: "打开", action: #selector(NSResponder.cancelOperation(_:)), keyEquivalent: "")
        let layoutCell = PanelProjectCellView(frame: NSRect(x: 0, y: 0, width: 356, height: 52))
        for width: CGFloat in [300, 356] {
            layoutCell.frame.size.width = width
            for (name, canOpen, hovered) in [("flowra", false, false), ("DevBar", true, true),
                                              ("名称很长的本地开发项目与管理工具", true, false), ("field", false, false)] {
                let model = PanelProject(path: "/layout", name: name, typeLabel: "桌面应用", detail: "运行中",
                                         isRunning: true, icon: nil, open: canOpen ? openAction : nil,
                                         control: control, more: menu)
                layoutCell.configure(with: model) { _, _ in }
                if hovered { layoutCell.mouseEntered(with: NSEvent()) }
                else { layoutCell.mouseExited(with: NSEvent()) }
                layoutCell.layoutSubtreeIfNeeded()
                let labels = layoutCell.content.arrangedSubviews[1] as! NSStackView
                let titleRow = labels.arrangedSubviews[0] as! NSStackView
                let title = titleRow.arrangedSubviews[0]
                let detail = labels.arrangedSubviews[1]
                let titleFrame = title.convert(title.bounds, to: layoutCell)
                let detailFrame = detail.convert(detail.bounds, to: layoutCell)
                let gap = abs(titleFrame.midY - detailFrame.midY) - (titleFrame.height + detailFrame.height) / 2
                precondition(abs(gap - labels.spacing) < 0.5,
                             "Project title and subtitle spacing must stay fixed across hover and row reuse: \(gap)")
            }
        }
        let models = [PanelProject(path: "/web", name: "Web", typeLabel: LaunchTarget.Kind.web.projectTypeLabel, detail: "已停止", isRunning: false, icon: nil, open: nil, control: control, more: menu),
                      PanelProject(path: "/api", name: "API", typeLabel: LaunchTarget.Kind.service.projectTypeLabel, detail: "运行中", isRunning: true, icon: nil, open: nil, control: control, more: menu)]
        view.update([models[0]], running: 0, error: nil, scanning: false)
        precondition(view.visible.map(\.path) == ["/web"], "Show saved projects when nothing is running at launch")
        view.update([], running: 0, error: nil, scanning: false)
        let mixed = [models[1], models[0]]
        view.update(mixed, running: 1, error: nil, scanning: false)
        precondition(view.visible.map(\.path) == ["/api", "/web"], "Running and stopped projects share one list in menu order")
        var starting = models[0]
        starting.operation = "启动中"
        view.update([models[1], starting], running: 1, error: nil, scanning: false)
        precondition(view.visible.map(\.path) == ["/api", "/web"] && view.visible.last?.operation == "启动中")
        let startingCell = view.tableView(view.table, viewFor: nil, row: 1) as! PanelProjectCellView
        let loadingButton = startingCell.primaryAction
        precondition(!loadingButton.isEnabled && loadingButton.accessibilityLabel() == "启动中")
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let actions = startingCell.content.arrangedSubviews
            for surface in actions.suffix(2) {
                let glass = surface as! NSGlassEffectView
                precondition(glass.style == .clear && glass.tintColor != nil && glass.contentView is PanelButton)
            }
            var ancestor = view.superview
            while let parent = ancestor {
                precondition(!(parent is NSGlassEffectView), "Panel glass must not flatten button glass")
                ancestor = parent.superview
            }
        }
        #endif
        let loadingIcon = loadingButton.subviews.compactMap { $0 as? PanelButtonLabel }.first!.arrangedSubviews[0]
        precondition(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                     ? loadingIcon is NSImageView : loadingIcon is NSProgressIndicator)
        let stopAction = NSMenuItem(title: "停止", action: #selector(NSResponder.cancelOperation(_:)), keyEquivalent: "")
        let cancellableStart = PanelProject(path: starting.path, name: starting.name, typeLabel: starting.typeLabel,
                                            detail: starting.detail, isRunning: false, icon: nil, open: nil,
                                            control: stopAction, more: menu, operation: "启动中")
        startingCell.configure(with: cancellableStart) { _, _ in }
        precondition(loadingButton.isEnabled && loadingButton.accessibilityLabel() == "停止",
                     "A starting project must remain stoppable")
        let startIcon = loadingButton.subviews.compactMap { $0 as? PanelButtonLabel }.first!.arrangedSubviews[0]
        precondition(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                     ? startIcon is NSImageView : startIcon is NSProgressIndicator,
                     "A stoppable start must still show progress")
        var stopping = cancellableStart
        stopping.operation = "停止中…"
        startingCell.configure(with: stopping) { _, _ in }
        precondition(!loadingButton.isEnabled && loadingButton.accessibilityLabel() == "停止中…")
        let stopIcon = loadingButton.subviews.compactMap { $0 as? PanelButtonLabel }.first!.arrangedSubviews[0]
        precondition(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                     ? stopIcon is NSImageView : stopIcon is NSProgressIndicator,
                     "Stopping must show progress and prevent duplicate requests")
        let runAction = NSMenuItem(title: "运行", action: #selector(NSResponder.cancelOperation(_:)), keyEquivalent: "")
        let stopped = PanelProject(path: starting.path, name: starting.name, typeLabel: starting.typeLabel,
                                   detail: starting.detail, isRunning: false, icon: nil, open: nil,
                                   control: runAction, more: menu)
        startingCell.configure(with: stopped) { _, _ in }
        precondition(loadingButton.isEnabled && loadingButton.accessibilityLabel() == "运行")
        precondition(loadingButton.subviews.compactMap { $0 as? PanelButtonLabel }.first!.arrangedSubviews[0] is NSImageView,
                     "A completed operation must clear progress")
        let started = PanelProject(path: "/web", name: "Web", typeLabel: LaunchTarget.Kind.web.projectTypeLabel, detail: "localhost:5173", isRunning: true,
                                   icon: nil, open: nil, control: control, more: menu)
        view.update([started, models[1]], running: 2, error: nil, scanning: false)
        precondition(view.visible.map(\.path) == ["/web", "/api"], "Completed launches stay visible in the shared list")
        view.search.stringValue = "web"; view.filter()
        view.update([started, models[1]], running: 2, error: nil, scanning: false)
        precondition(view.visible.map(\.path) == ["/web"] && view.search.stringValue == "web", "Refresh preserves the search query")
        view.update([models[1], starting], running: 1, error: nil, scanning: false)
        view.update(mixed, running: 1, error: nil, scanning: false)
        precondition(view.visible.map(\.path) == ["/web"], "Failed launches remain searchable")
        view.search.stringValue = "unrelated"; view.filter()
        view.revealProject("/api")
        precondition(view.search.stringValue.isEmpty && view.visible.map(\.path) == ["/api", "/web"])
        view.revealProject("/web")
        precondition(view.visible.map(\.path) == ["/api", "/web"], "Revealing a stopped project keeps running projects visible")
        view.search.stringValue = LaunchTarget.Kind.service.projectTypeLabel; view.filter()
        precondition(view.visible.map(\.path) == ["/api"])
        view.search.stringValue = "WEB"; view.filter()
        precondition(view.visible.map(\.path) == ["/web"])
        view.search.stringValue = "API"; view.filter()
        precondition(view.visible.map(\.path) == ["/api"])
        view.search.stringValue = "/"; view.filter()
        precondition(view.visible.map(\.path) == ["/api", "/web"])
        view.escape(); precondition(view.visible.map(\.path) == ["/api", "/web"])
        view.search.stringValue = "missing"; view.filter()
        precondition(view.visible.isEmpty && !view.emptyState.isHidden)
        view.escape()
        view.update(Array(repeating: models[0], count: 40), running: 0, error: nil, scanning: false)
        precondition(view.visible.count == 40 && view.frame.height <= 560)
        window.setContentSize(view.frame.size)
        view.layoutSubtreeIfNeeded()
        view.scroll.tile()
        let overflowingWidth = view.scroll.contentSize.width
        let scroller = view.scroll.verticalScroller!
        precondition(view.scroll.contentView.frame.maxX <= scroller.frame.minX,
                     "The scrollbar must stay outside project rows")
        // The native overlay hit area is 15 pt; the visible thumb is narrower.
        precondition(view.scroll.scrollerStyle == .overlay && scroller.frame.width <= 16,
                     "Use the thin overlay thumb inside its fixed gutter")
        view.update([models[0]], running: 0, error: nil, scanning: false)
        window.setContentSize(view.frame.size)
        view.layoutSubtreeIfNeeded()
        view.scroll.tile()
        precondition(abs(view.scroll.contentSize.width - overflowingWidth) < 0.5,
                     "Scrollbar visibility must not change the list width")
        precondition(abs(overflowingWidth - 368) < 0.5,
                     "Keep the original 16 pt row insets in the 400 pt panel")
        view.update(mixed, running: 1, error: nil, scanning: false)
        window.setContentSize(view.frame.size)
        view.layoutSubtreeIfNeeded()
        precondition(view.table.numberOfRows == 2 && view.table.headerView == nil)
        precondition(window.styleMask.contains(.nonactivatingPanel) && window.becomesKeyOnlyIfNeeded)
        // Synthetic input stays on an offscreen accessory panel; no visible UI.
        let policy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.accessory)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        let foregroundOnOpen = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let offscreenAnchor = NSView()
        window.show(below: offscreenAnchor)
        precondition(window.isKeyWindow && window.firstResponder === view,
                     "Opening the panel must establish active appearance without starting search editing")
        precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier == foregroundOnOpen,
                     "Opening the nonactivating panel must preserve the foreground application")
        if let output {
            let stop = NSMenuItem(title: "停止", action: #selector(NSResponder.cancelOperation(_:)), keyEquivalent: "")
            let run = NSMenuItem(title: "运行", action: stop.action, keyEquivalent: "")
            let open = NSMenuItem(title: "打开", action: #selector(NSResponder.cancelOperation(_:)), keyEquivalent: "")
            let disabledOpen = NSMenuItem(title: "打开", action: nil, keyEquivalent: "")
            disabledOpen.isEnabled = false
            let squareIcon = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
                NSColor.systemOrange.setFill()
                rect.fill()
                return true
            }
            let samples = [
                PanelProject(path: "/preview/desktop", name: "桌面应用", typeLabel: LaunchTarget.Kind.desktop.projectTypeLabel, detail: "开发模式 · 运行中", isRunning: true,
                    icon: squareIcon, open: disabledOpen, control: stop, more: menu),
                PanelProject(path: "/preview/web", name: "项目网站", typeLabel: LaunchTarget.Kind.web.projectTypeLabel, detail: "localhost:5173", isRunning: true,
                    icon: NSImage(systemSymbolName: "globe", accessibilityDescription: nil), open: open, control: stop, more: menu),
                PanelProject(path: "/preview/long", name: "名称很长的本地开发项目与管理工具", typeLabel: LaunchTarget.Kind.web.projectTypeLabel, detail: "已停止", isRunning: false,
                    icon: NSImage(systemSymbolName: "folder", accessibilityDescription: nil), open: nil, control: run, more: menu),
            ]
            let base = URL(fileURLWithPath: output).deletingPathExtension().path
            view.onResize = { window.setContentSize($0) }
            for (appearance, suffix) in [(NSAppearance.Name.aqua, ""), (.darkAqua, "-dark")] {
                window.appearance = NSAppearance(named: appearance)
                view.update(samples, running: 2, error: nil, scanning: false)
                PanelPreview.write(view, path: base + suffix + ".png")
                func hoverButtons(in root: NSView, entered: Bool) {
                    if let button = root as? PanelButton {
                        if entered { button.mouseEntered(with: NSEvent()) }
                        else { button.mouseExited(with: NSEvent()) }
                    }
                    root.subviews.forEach { hoverButtons(in: $0, entered: entered) }
                }
                hoverButtons(in: view, entered: true)
                PanelPreview.write(view, path: base + "-hover" + suffix + ".png")
                hoverButtons(in: view, entered: false)
                // Verify real layout, including compression under a long name.
                for row in 0..<view.visible.count {
                    let cell = view.table.view(atColumn: 0, row: row, makeIfNecessary: true)!
                    precondition(!cell.hasAmbiguousLayout)
                    let content = (cell as! PanelProjectCellView).content
                    let icon = content.arrangedSubviews[0] as! PanelProjectIconView
                    precondition(icon.isRunning == view.visible[row].isRunning, "The icon badge must follow the actual project state")
                    precondition(abs(icon.bounds.width - PanelProjectIconView.side) < 0.5
                                 && abs(icon.bounds.height - PanelProjectIconView.side) < 0.5,
                                 "Project icons must share a 36 pt square: \(icon.bounds)")
                    if row == 0 {
                        let bitmap = icon.bitmapImageRepForCachingDisplay(in: icon.bounds)!
                        icon.cacheDisplay(in: icon.bounds, to: bitmap)
                        precondition(bitmap.colorAt(x: 0, y: 0)!.alphaComponent < 0.05,
                                     "Square project images must be clipped to transparent rounded corners")
                        precondition(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)!.alphaComponent > 0.95,
                                     "Rounding must preserve the center of the source image")
                        precondition(icon.image === squareIcon && squareIcon.size == NSSize(width: 64, height: 64))
                    }
                    precondition(content.arrangedSubviews.last!.frame.maxX <= cell.bounds.width)
                    precondition(content.arrangedSubviews[1].frame.width >= 100, "Project titles need readable space")
                }
                view.search.stringValue = "找不到的项目"; view.filter()
                PanelPreview.write(view, path: base + "-search" + suffix + ".png")
                view.search.stringValue = ""
                view.update([], running: 0, error: nil, scanning: false)
                PanelPreview.write(view, path: base + "-empty" + suffix + ".png")
            }
            view.onResize = nil
            view.update(mixed, running: 1, error: nil, scanning: false)
            window.setContentSize(view.frame.size)
            view.layoutSubtreeIfNeeded()
        }
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        var refreshed = 0
        view.onRefresh = { refreshed += 1 }
        let button = view.refreshButton
        let refreshIcon = button.image
        func verifyActionHover(_ button: PanelButton) {
            let frame = button.frame
            let responder = window.firstResponder
            let enabled = button.isEnabled
            button.isEnabled = true
            func tint() -> NSColor? {
                #if compiler(>=6.2)
                if #available(macOS 26.0, *) { return (button.actionSurface as? NSGlassEffectView)?.tintColor }
                #endif
                return button.bezelColor
            }
            button.mouseExited(with: NSEvent())
            let normal = tint()
            button.mouseEntered(with: NSEvent())
            precondition(tint() != normal, "Enabled panel actions must respond to pointer hover")
            button.isEnabled = false
            precondition(tint() == normal, "Disabled and stopping actions must clear hover feedback")
            button.isEnabled = true
            precondition(tint() != normal, "A reused action under the pointer must recover hover feedback")
            button.mouseExited(with: NSEvent())
            precondition(tint() == normal && button.frame == frame && window.firstResponder === responder,
                         "Leaving an action restores its surface without changing layout or focus")
            button.isEnabled = enabled
        }
        verifyActionHover(button)
        let time = ProcessInfo.processInfo.systemUptime
        func click(_ target: NSView, at location: NSPoint) {
            let point = target.convert(location, to: nil)
            let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: time + 0.05,
                windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0)!
            NSApp.postEvent(up, atStart: true)
            window.sendEvent(down)
            if let pending = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) { window.sendEvent(pending) }
        }
        click(button, at: NSPoint(x: button.bounds.midX, y: button.bounds.midY))
        precondition(refreshed == 1 && window.isKeyWindow && window.firstResponder === view,
                     "Toolbar buttons must preserve panel activity without starting search editing")
        precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground)
        precondition(view.isRefreshing)
        precondition(button.imagePosition == .noImage)
        window.contentView?.layoutSubtreeIfNeeded()
        let spinner = button.subviews.compactMap { $0 as? PanelButtonLabel }.first!.arrangedSubviews[0]
        let surface = button.actionSurface!
        let rect = spinner.convert(spinner.bounds, to: surface)
        precondition(rect.width > 0 && rect.height > 0 &&
                     abs(rect.midX - surface.bounds.midX) < 0.5 && abs(rect.midY - surface.bounds.midY) < 0.5,
                     "Refresh progress must stay centered in the visible button: \(rect) in \(surface.bounds)")
        if let output {
            PanelPreview.write(view, path: URL(fileURLWithPath: output).deletingPathExtension().path + "-refresh.png")
        }
        button.performClick(nil)
        precondition(refreshed == 1)
        view.finishRefresh(succeeded: true)
        precondition(button.isEnabled && button.image != nil && button.image != refreshIcon)
        func verifySearchLayout() {
            window.contentView?.layoutSubtreeIfNeeded()
            let searchFrame = view.searchSurface.convert(view.searchSurface.bounds, to: view)
            precondition(abs(searchFrame.minX - 16) < 0.5 && abs(searchFrame.maxX - (view.bounds.width - 16)) < 0.5,
                         "Search must fill the panel width with the same insets as project rows")
            precondition(abs(searchFrame.height - PanelGlass.height) < 0.5)
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                let glass = view.searchSurface as! NSGlassEffectView
                precondition(glass.style == .clear && glass.tintColor != nil)
                precondition(view.search.cell is PanelSearchCell && !view.search.drawsBackground)
            }
            #endif
        }
        func containsStateTabs(_ root: NSView) -> Bool {
            root is NSSegmentedControl || root.subviews.contains(where: containsStateTabs)
        }
        precondition(!containsStateTabs(view), "The flat project panel must not contain status tabs")
        verifySearchLayout()
        view.search.stringValue = "web"; view.filter()
        verifySearchLayout()
        precondition(view.visible.map(\.path) == ["/web"])
        view.search.stringValue = ""
        view.update(mixed, running: 1, error: nil, scanning: false)
        verifySearchLayout()
        let cell = view.table.view(atColumn: 0, row: 0, makeIfNecessary: true) as! PanelProjectCellView
        let open = NSMenuItem(title: "打开", action: #selector(NSResponder.cancelOperation(_:)), keyEquivalent: "")
        let stop = NSMenuItem(title: "停止", action: open.action, keyEquivalent: "")
        let sample = PanelProject(path: "/preview", name: "名称很长的本地开发项目与管理工具预览", typeLabel: LaunchTarget.Kind.web.projectTypeLabel, detail: "localhost:5173", isRunning: true,
                                  icon: nil, open: open, control: stop, more: menu)
        var invoked: [NSMenuItem] = []
        cell.configure(with: sample) { item, _ in if let item { invoked.append(item) } }
        precondition((cell.content.arrangedSubviews[0] as! PanelProjectIconView).isRunning)
        window.contentView?.layoutSubtreeIfNeeded()
        verifyActionHover(cell.primaryAction as! PanelButton)
        verifyActionHover(cell.moreAction as! PanelButton)
        cell.mouseEntered(with: NSEvent())
        window.contentView?.layoutSubtreeIfNeeded()
        precondition(!cell.openIndicator.isHidden && cell.openIndicator.image != nil)
        let indicatorFrame = cell.openIndicator.convert(cell.openIndicator.bounds, to: cell)
        let controlFrame = cell.primaryAction.convert(cell.primaryAction.bounds, to: cell)
        precondition(indicatorFrame.width > 0 && indicatorFrame.maxX < controlFrame.minX)
        click(cell.openIndicator, at: NSPoint(x: cell.openIndicator.bounds.midX, y: cell.openIndicator.bounds.midY))
        for x: CGFloat in [12, 64, cell.bounds.midX] {
            click(cell, at: NSPoint(x: x, y: cell.bounds.midY))
        }
        click(cell.primaryAction, at: NSPoint(x: cell.primaryAction.bounds.midX, y: cell.primaryAction.bounds.midY))
        precondition(invoked == [open, open, open, open, stop], "Row clicks and the stop button must dispatch independently")
        let more = cell.content.arrangedSubviews.last!
        let menuPoint = more.convert(NSPoint(x: more.bounds.midX, y: more.bounds.midY), to: cell.superview)
        precondition(cell.hitTest(menuPoint)?.accessibilityLabel() == sample.name + "的更多操作")
        cell.mouseExited(with: NSEvent())
        precondition(cell.openIndicator.isHidden)
        cell.configure(with: models[0]) { _, _ in preconditionFailure("No preview for a stopped project") }
        precondition(!(cell.content.arrangedSubviews[0] as! PanelProjectIconView).isRunning,
                     "Reusing a row for a stopped project must remove its running badge")
        cell.mouseEntered(with: NSEvent())
        precondition(cell.openIndicator.isHidden)
        click(cell, at: NSPoint(x: cell.bounds.midX, y: cell.bounds.midY))
        click(view.search, at: NSPoint(x: view.search.bounds.midX, y: view.search.bounds.midY))
        precondition(view.search.currentEditor() != nil && view.search.focusRingType == .none)
        window.makeFirstResponder(view)
        let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: time,
            windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3)!
        window.sendEvent(find)
        precondition(window.isKeyWindow && window.firstResponder is NSText, "Native search must support text editing without changing window activity")
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: time + 0.1,
            windowNumber: window.windowNumber, context: nil, characters: "w", charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13)!
        window.sendEvent(key)
        precondition(view.visible.map(\.path) == ["/web"], "Typing must filter projects")
        let query = view.search.stringValue
        window.setContentSize(view.frame.size)
        window.contentView?.layoutSubtreeIfNeeded()
        let header = view.stack.arrangedSubviews[0] as! NSStackView
        for target in [view, header.arrangedSubviews[1]] {
            let point = NSPoint(x: target === view ? 8 : target.bounds.midX, y: target.bounds.midY)
            click(target, at: point)
            precondition(view.search.currentEditor() == nil && window.firstResponder === view && window.isKeyWindow,
                         "Blank panel clicks must end search editing while keeping the panel active")
            precondition(view.search.stringValue == query && view.visible.map(\.path) == ["/web"],
                         "Removing search focus must preserve the query and results")
            click(view.search, at: NSPoint(x: view.search.bounds.midX, y: view.search.bounds.midY))
            precondition(view.search.currentEditor() != nil, "Search must accept focus again after a blank click")
        }
        click(button, at: NSPoint(x: button.bounds.midX, y: button.bounds.midY))
        precondition(refreshed == 2 && view.isRefreshing, "Search focus handling must not consume toolbar actions")
        view.finishRefresh(succeeded: false)
        precondition(button.isEnabled && button.image?.accessibilityDescription == "刷新")
        view.search.stringValue = "missing"; view.filter()
        window.setContentSize(view.frame.size)
        window.contentView?.layoutSubtreeIfNeeded()
        window.makeFirstResponder(view.search)
        click(view.emptyHint, at: NSPoint(x: view.emptyHint.bounds.midX, y: view.emptyHint.bounds.midY))
        precondition(view.search.currentEditor() == nil && view.search.stringValue == "missing" && view.visible.isEmpty,
                     "The empty-results background must also dismiss editing without clearing the filter")
        view.search.stringValue = query; view.filter()
        window.setContentSize(view.frame.size)
        window.contentView?.layoutSubtreeIfNeeded()
        click(view.search, at: NSPoint(x: view.search.bounds.midX, y: view.search.bounds.midY))
        precondition(NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground)
        if let output {
            let base = URL(fileURLWithPath: output).deletingPathExtension().path
            for (appearance, suffix) in [(NSAppearance.Name.aqua, ""), (.darkAqua, "-dark")] {
                window.appearance = NSAppearance(named: appearance)
                view.search.needsDisplay = true
                PanelPreview.write(view, path: base + "-focused" + suffix + ".png")
            }
        }
        window.orderOut(nil)
        NSApp.setActivationPolicy(policy)
        print("PASS: AppKit header/search/table/row controls; inline filtering and Esc; offscreen panel opening, toolbar click and search typing preserve active state and foreground application")
    }
}

@MainActor
private final class PanelProjectIconView: NSImageView {
    static let side: CGFloat = 36
    static let cornerRadius: CGFloat = 8
    private static let runningDotDiameter: CGFloat = 9
    private static let runningDotBorder: CGFloat = 1.5
    var isRunning = false { didSet { if isRunning != oldValue { needsDisplay = true } } }
    // NSImageView's optical insets vary with the source; the clipping box must stay square.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageScaling = .scaleProportionallyUpOrDown
        widthAnchor.constraint(equalToConstant: Self.side).isActive = true
        heightAnchor.constraint(equalToConstant: Self.side).isActive = true
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: bounds, xRadius: Self.cornerRadius, yRadius: Self.cornerRadius).addClip()
        super.draw(dirtyRect)
        NSGraphicsContext.restoreGraphicsState()
        if isRunning {
            let diameter = Self.runningDotDiameter
            let rect = NSRect(x: bounds.maxX - diameter, y: isFlipped ? bounds.maxY - diameter : bounds.minY,
                              width: diameter, height: diameter)
            // Draw after restoring the image clip so the corner badge remains a full circle.
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(ovalIn: rect).fill()
            NSColor.systemGreen.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: Self.runningDotBorder, dy: Self.runningDotBorder)).fill()
        }
    }
}

@MainActor
private final class PanelProjectCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("project-row")
    private let iconView = PanelProjectIconView()
    private let labels = NSStackView()
    private let openButton: PanelButton
    fileprivate let openIndicator = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let controlButton: PanelButton
    private let controlSurface: NSView
    private let moreButton: PanelButton
    private let moreSurface: NSView
    fileprivate let content = NSStackView()
    private var hoverTracking: NSTrackingArea?
    private var isHovered = false
    private var currentModel: PanelProject?
    private var performAction: ((NSMenuItem?, NSView) -> Void)?
    override init(frame frameRect: NSRect) {
        openButton = PanelButton(title: "", style: .row) { _ in }
        controlButton = PanelButton(title: "") { _ in }
        controlSurface = controlButton.makeActionSurface()
        moreButton = PanelButton(title: "", symbol: "ellipsis") { _ in }
        moreSurface = moreButton.makeActionSurface()
        super.init(frame: frameRect)
        identifier = Self.identifier

        openButton.handler = { [weak self] button in
            guard let self, let model = self.currentModel else { return }
            self.performAction?(model.open, button)
        }

        // Unavailable opening is an action state, not a disabled project title.
        titleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        openIndicator.image = NSImage(systemSymbolName: "arrow.up.forward.circle.fill", accessibilityDescription: nil)
        openIndicator.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        openIndicator.contentTintColor = .secondaryLabelColor
        openIndicator.setContentCompressionResistancePriority(.required, for: .horizontal)
        openIndicator.setAccessibilityElement(false)
        openIndicator.isHidden = true
        let titleRow = NSStackView(views: [titleLabel, openIndicator])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 4
        titleRow.detachesHiddenViews = true
        titleRow.heightAnchor.constraint(equalTo: titleLabel.heightAnchor).isActive = true

        detailLabel.font = .systemFont(ofSize: 12)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingHead
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 3
        labels.detachesHiddenViews = true
        labels.widthAnchor.constraint(greaterThanOrEqualToConstant: 100).isActive = true
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        labels.setContentHuggingPriority(.required, for: .vertical)
        labels.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        labels.addArrangedSubview(titleRow)
        labels.addArrangedSubview(detailLabel)
        titleRow.widthAnchor.constraint(lessThanOrEqualTo: labels.widthAnchor).isActive = true
        detailLabel.widthAnchor.constraint(equalTo: labels.widthAnchor).isActive = true

        controlButton.widthAnchor.constraint(equalToConstant: 76).isActive = true
        controlButton.handler = { [weak self] button in
            guard let self, let model = self.currentModel else { return }
            self.performAction?(model.control, button)
        }

        moreButton.handler = { [weak self] button in
            guard let self, let model = self.currentModel else { return }
            model.more.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.height), in: button)
        }

        content.orientation = .horizontal
        content.distribution = .fill
        content.alignment = .centerY
        content.spacing = 10
        content.detachesHiddenViews = true
        content.addArrangedSubview(iconView)
        content.addArrangedSubview(labels)
        content.addArrangedSubview(controlSurface)
        content.addArrangedSubview(moreSurface)

        addSubview(openButton)
        addSubview(content)
        openButton.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            openButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            openButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            openButton.topAnchor.constraint(equalTo: topAnchor),
            openButton.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        // Glass hosts participate in hit testing, including around their labels.
        if hit.isDescendant(of: moreSurface) { return moreButton }
        if !controlSurface.isHidden && hit.isDescendant(of: controlSurface) { return controlButton }
        return openButton.isHidden ? hit : openButton
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
        addTrackingArea(tracking)
        hoverTracking = tracking
        setHovered(window.map { visibleRect.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil)) } ?? false)
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func setHovered(_ hovered: Bool) {
        isHovered = hovered
        openIndicator.isHidden = !hovered || openButton.isHidden
    }

    var primaryAction: NSButton { controlButton }
    var moreAction: NSButton { moreButton }

    func focusPrimaryAction() {
        if !controlSurface.isHidden && controlButton.isEnabled { window?.makeFirstResponder(controlButton) }
    }

    func updateActions(_ model: PanelProject) {
        currentModel = model
    }

    func configure(with model: PanelProject, perform: @escaping (NSMenuItem?, NSView) -> Void) {
        currentModel = model
        performAction = perform
        iconView.image = model.icon
        iconView.isRunning = model.isRunning
        let canOpen = model.open?.isEnabled == true
        openButton.isHidden = !canOpen
        setHovered(isHovered)
        openButton.setAccessibilityLabel("打开 " + model.name)
        titleLabel.stringValue = model.name
        detailLabel.stringValue = model.typeLabel
        detailLabel.toolTip = model.detail == model.typeLabel ? nil : model.detail
        moreButton.toolTip = "\(model.name)的更多操作"
        moreButton.setAccessibilityLabel("\(model.name)的更多操作")

        if let action = model.control {
            let canStopWhileStarting = model.operation == "启动中" && action.isEnabled && action.action != nil
            let loading = model.operation != nil
            let label = loading && !canStopWhileStarting ? (model.operation ?? action.title) : action.title
            controlSurface.isHidden = false
            controlButton.title = label
            controlButton.toolTip = label
            controlButton.setAccessibilityLabel(label)
            controlButton.isEnabled = (!loading || canStopWhileStarting) && action.isEnabled && action.action != nil
            let symbol = model.isRunning || canStopWhileStarting ? "stop.fill" : "play.fill"
            controlButton.setActionLabel(symbol: symbol, loading: loading)
        } else {
            controlSurface.isHidden = true
        }
    }
}

@MainActor
enum PanelPreview {
    static func write(_ view: NSView, path: String) {
        view.window?.contentView?.layoutSubtreeIfNeeded()
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { preconditionFailure("Missing preview bitmap") }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = NSImage(size: view.bounds.size)
        image.lockFocus()
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            NSColor.windowBackgroundColor.setFill()
            view.bounds.fill()
        }
        let foreground = NSImage(size: view.bounds.size)
        foreground.addRepresentation(bitmap)
        foreground.draw(in: view.bounds, from: .zero, operation: .sourceOver, fraction: 1)
        image.unlockFocus()
        let result = NSBitmapImageRep(data: image.tiffRepresentation!)!
        try! result.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
}
