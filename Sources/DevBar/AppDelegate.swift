import AppKit
import Foundation

struct MenuSnapshot: Codable {
    let title: String
    let action: String?
    let value: String?
    let items: [MenuSnapshot]
    let hasIcon: Bool
    let iconIsTemplate: Bool?
    @MainActor init(_ item: NSMenuItem) {
        title = item.title
        action = item.action.map(NSStringFromSelector)
        value = item.representedObject as? String
        items = item.submenu?.items.map(MenuSnapshot.init) ?? []
        hasIcon = item.image != nil
        iconIsTemplate = item.image?.isTemplate
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var item: NSStatusItem!
    private let menu = NSMenu()
    private let panel = ProjectPanelView()
    private let panelWindow = ProjectPanelWindow()
    private let panelDismissal = PanelDismissalMonitor()
    private var timer: Timer?
    private var scanning = false
    private var projects: [Project] = []
    private var error: String?
    private var menuOpen = false
    private let store = ProjectStore()
    private let activityQueue = DispatchQueue(label: "local.devbar.activity", qos: .utility)
    private var saved: [SavedProject] = []
    private var runs: [String: RunRecord] = [:]
    private var presentation = ProjectPresentation()
    private var operations: [String: String] = [:]
    private var messages: [String: String] = [:]
    private var launchDeadlines: [String: Date] = [:]
    private struct PendingOpen {
        let token: String
        let kind: LaunchTarget.Kind?
        let deadline: Date
    }
    private var pendingOpens: [String: PendingOpen] = [:]
    private var lastScanStarted = Date.distantPast
    private var refreshRequested = false
    private var configRevision = 0
    private let iconLoader = ProjectIconLoader()
    private var iconAssets: [String: ProjectIconAsset] = [:]
    private var projectImages: [String: NSImage] = [:]
    private lazy var fallbackIcon: NSImage? = {
        let icon = NSImage(systemSymbolName: "folder", accessibilityDescription: "项目")
        icon?.size = NSSize(width: 16, height: 16)
        icon?.isTemplate = true
        return icon
    }()

    private func applyIcons(_ assets: [String: ProjectIconAsset]) {
        projectImages = projectImages.filter { assets[$0.key] != nil }
        for (path, asset) in assets where iconAssets[path]?.data != asset.data {
            if let image = NSImage(data: asset.data) {
                image.size = NSSize(width: 16, height: 16)
                image.isTemplate = false
                projectImages[path] = image
            }
        }
        iconAssets = assets
    }

    private var pollInterval: TimeInterval {
        if !operations.isEmpty || !pendingOpens.isEmpty || launchDeadlines.values.contains(where: { $0 > Date() }) { return 1 }
        return menuOpen ? 3 : 10
    }

    func snapshot(_ projects: [Project]) -> [MenuSnapshot] {
        self.projects = projects
        self.saved = (try? store.load()) ?? []
        let table = (try? ProcessTable.read()) ?? [:]
        presentation = ProjectPresentation.read(saved: saved, store: store, table: table)
        runs = presentation.runs
        applyIcons(iconLoader.load(paths: saved.map(\.path) + projects.map(\.path)))
        rebuild()
        return menu.items.map(MenuSnapshot.init)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // Packaged apps keep SwiftPM resources in Contents/Resources; direct
        // SwiftPM builds use the generated module bundle beside the executable.
        let statusResources = Bundle.main.url(forResource: "DevBar_DevBar", withExtension: "bundle")
            .flatMap { Bundle(url: $0) } ?? Bundle.module
        let statusIcon = statusResources.url(forResource: "StatusBarIconTemplate", withExtension: "png")
            .flatMap { NSImage(contentsOf: $0) }
        statusIcon?.size = NSSize(width: 18, height: 18)
        statusIcon?.isTemplate = true
        statusIcon?.accessibilityDescription = "DevBar · 本地项目"
        item.button?.image = statusIcon
        item.button?.imagePosition = .imageLeading
        item.button?.title = " …"
        item.button?.toolTip = "DevBar · 本地项目"
        menu.delegate = self
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        preparePanel()
        rebuild()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.scanning, Date().timeIntervalSince(self.lastScanStarted) >= self.pollInterval { self.refresh() }
            }
        }
        RunLoop.main.add(timer!, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private func preparePanel() {
        panelWindow.install(panel)
        panel.onAdd = { [weak self] in self?.addProject() }
        panel.onRefresh = { [weak self] in self?.refresh() }
        panel.onMore = { [weak self] anchor in
            guard let self else { return }
            let options = NSMenu()
            self.add("关于 DevBar…", action: #selector(self.showAbout), to: options)
            options.addItem(.separator())
            self.add("退出 DevBar", action: #selector(self.quit), to: options).keyEquivalent = "q"
            options.popUp(positioning: nil, at: NSPoint(x: 0, y: anchor.bounds.height), in: anchor)
        }
        panel.onClose = { [weak self] in self?.closePanel() }
        panel.onResize = { [weak self] size in self?.panelWindow.resizeContent(size) }
        panelWindow.onClose = { [weak self] in
            self?.panelDismissal.stop()
            self?.menuOpen = false
        }
    }

    private func closePanel() {
        menu.cancelTracking()
        panelWindow.performClose(nil)
    }

    @objc private func togglePanel() {
        if panelWindow.isVisible { closePanel(); return }
        guard let button = item?.button else { return }
        showPanel(below: button)
    }

    private func showPanel(below button: NSView) {
        menuOpen = true
        panelWindow.show(below: button)
        panelDismissal.start(panel: panelWindow, status: button.window) { [weak self] in self?.closePanel() }
        refresh()
    }

    @objc private func wake() { refresh() }

    @objc private func openOwnPanel() {
        if panelWindow.isVisible { panelWindow.makeKeyAndOrderFront(nil) }
        else { togglePanel() }
    }
    func menuWillOpen(_ menu: NSMenu) { rebuild(); menuOpen = true; refresh() }
    func menuDidClose(_ menu: NSMenu) { menuOpen = false; rebuild() }

    @objc private func refresh() {
        guard !scanning else { refreshRequested = true; return }
        scanning = true
        lastScanStarted = Date()
        let revision = configRevision
        let store = self.store
        let iconLoader = self.iconLoader
        DispatchQueue.global(qos: .utility).async {
            let result = Result { () -> ([Project], [SavedProject], ProjectPresentation, [String: ProjectIconAsset]) in
                let known = try store.load()
                let scanned = try Discovery.scanWithTable(knownPaths: known.map(\.path))
                var projects = try store.visible(scanned.projects)
                let saved = known
                let table = scanned.table
                let presentation = ProjectPresentation.read(saved: saved, store: store, table: table)
                let runs = presentation.runs
                let allRuns = store.runsByProjectID(for: Set(saved.map(\.id)))
                for config in saved {
                    if runs[config.id].map({ ProjectRunner.active($0, path: config.path, table: table) }) == true, !projects.contains(where: { $0.path == config.path }), let run = runs[config.id] {
                        projects.append(Project(path: config.path, name: config.name, listeners: [], processes: [
                            ProjectProcess(pid: run.pid, executable: "zsh", category: .project, label: "启动命令", canStop: true)
                        ], entryPoints: [], auxiliaryServices: [], freshness: RuntimeFreshness(state: run.targetID == nil ? .current : .starting, reason: "正在确认运行状态")))
                    }
                }
                let savedByPath = Dictionary(uniqueKeysWithValues: saved.map { ($0.path, $0) })
                for index in projects.indices {
                    guard let config = savedByPath[projects[index].path] else { continue }
                    if let phase = RuntimeFreshnessInspector.inspect(projects[index], persist: true, table: table, saved: saved, runs: allRuns[config.id]) {
                        projects[index].freshness = phase
                    }
                }
                let icons = iconLoader.load(paths: saved.map(\.path) + projects.map(\.path))
                return (projects.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, saved, presentation, icons)
            }
            DispatchQueue.main.async {
                self.scanning = false
                guard revision == self.configRevision else {
                    self.refreshRequested = false
                    self.refresh()
                    return
                }
                switch result {
                case .success(let state):
                    self.projects = state.0; self.saved = state.1; self.presentation = state.2; self.runs = state.2.runs
                    self.applyIcons(state.3)
                    self.openReadyProjects()
                    self.error = nil
                    for config in self.saved {
                        if let run = self.runs[config.id], run.exitCode == nil,
                           Date().timeIntervalSince(run.startedAt) < 30,
                           self.projects.contains(where: { $0.path == config.path && !$0.hasReadyEndpoint }) {
                            self.launchDeadlines[config.path] = run.startedAt.addingTimeInterval(30)
                        }
                    }
                    self.launchDeadlines = self.launchDeadlines.filter { path, deadline in
                        deadline > Date() && self.projects.contains(where: { $0.path == path && !$0.hasReadyEndpoint })
                    }
                case .failure(let error): self.error = ProjectFeedback.message(error)
                }
                self.item?.button?.title = self.error == nil ? " \(self.projects.filter(\.isRunning).count)" : " !"
                self.item?.button?.toolTip = "DevBar · \(self.projects.filter(\.isRunning).count) 个项目运行中"
                self.rebuild()
                if self.refreshRequested { self.refreshRequested = false; self.refresh() }
            }
        }
    }

    @discardableResult
    private func add(_ title: String, action: Selector? = nil, value: String? = nil, to targetMenu: NSMenu? = nil) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: action, keyEquivalent: "")
        row.target = self
        row.representedObject = value
        (targetMenu ?? menu).addItem(row)
        return row
    }

    private func rebuild() {
        synchronize(menu, with: makeMenu())
        updatePanel()
    }

    private func updatePanel() {
        let running = Dictionary(uniqueKeysWithValues: projects.map { ($0.path, $0) })
        let configs = Dictionary(uniqueKeysWithValues: saved.map { ($0.path, $0) })
        let models: [PanelProject] = menu.items.compactMap { row in
            guard let path = row.representedObject as? String, let child = row.submenu else { return nil }
            let project = running[path]
            let open = child.items.first { $0.identifier?.rawValue == "entry-0" && ($0.action != nil || $0.submenu != nil) }
            let control = child.items.first { $0.identifier?.rawValue == "control" }
            let activity = project.flatMap { project -> String? in
                guard project.isRunning else { return nil }
                return open?.action == #selector(openOwnPanel) ? "桌面应用" : project.activityDetail
            }
            let detail = messages[path] ?? operations[path]
                ?? activity
                ?? (project?.freshness?.state == .starting ? "启动中"
                    : (launchFailed(project, config: configs[path]) ? "运行失败" : "已停止"))
            let options = NSMenu()
            if let copied = child.copy() as? NSMenu {
                for entry in copied.items { copied.removeItem(entry); options.addItem(entry) }
            }
            return PanelProject(path: path, name: row.title, detail: detail,
                isRunning: project?.isRunning == true,
                icon: projectImages[path] ?? fallbackIcon,
                open: open, control: control, more: options,
                operation: operations[path] ?? (project?.freshness?.state == .starting && project?.isRunning != true ? "启动中" : nil))
        }
        panel.update(models, running: projects.filter(\.isRunning).count, error: error, scanning: scanning)
    }

    func renderPanel(_ projects: [Project], to path: String) throws {
        preparePanel()
        _ = snapshot(projects)
        panelWindow.resizeContent(panel.frame.size)
        panel.layoutSubtreeIfNeeded()
        guard let bitmap = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) else { throw failure("无法渲染面板") }
        panel.cacheDisplay(in: panel.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw failure("无法保存预览") }
        try data.write(to: URL(fileURLWithPath: path))
    }

    @discardableResult
    private func note(_ text: String, to menu: NSMenu) -> NSMenuItem {
        let row = add(text, to: menu)
        row.isEnabled = false
        return row
    }

    private func displayPath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private func projectRow(name: String, path: String, submenu: NSMenu, to parent: NSMenu) {
        let row = NSMenuItem(title: name, action: nil, keyEquivalent: "")
        row.identifier = NSUserInterfaceItemIdentifier("project-" + path)
        row.representedObject = path
        row.image = projectImages[path] ?? fallbackIcon
        row.submenu = submenu
        row.state = projects.contains { $0.path == path && $0.isRunning } ? .on : .off
        parent.addItem(row)
    }

    private func launchFailed(_ project: Project?, config: SavedProject?) -> Bool {
        guard project?.isRunning != true, project?.freshness?.state != .starting else { return false }
        if project?.freshness?.state == .failed { return true }
        guard let config, let run = runs[config.id] else { return false }
        let target = run.targetID ?? presentation.selectedTargets[config.path]
        if let target, presentation.targetPhases[config.path]?[target] == .failed { return true }
        return run.exitCode.map { ![0, 130, 143].contains($0) } ?? false
    }

    private func makeMenu() -> NSMenu {
        let root = NSMenu()
        let activity = presentation.activity
        func precedes(_ left: (String, String), _ right: (String, String)) -> Bool {
            let a = activity[left.0] ?? .distantPast, b = activity[right.0] ?? .distantPast
            if a != b { return a > b }
            let order = left.1.localizedStandardCompare(right.1)
            return order == .orderedSame ? left.0 < right.0 : order == .orderedAscending
        }
        if let error { note(error, to: root) }
        let running = Dictionary(uniqueKeysWithValues: projects.map { ($0.path, $0) })
        let configs = Dictionary(uniqueKeysWithValues: saved.map { ($0.path, $0) })
        let paths = Set(running.keys).union(configs.keys).sorted { left, right in
            let a = running[left]?.isRunning == true, b = running[right]?.isRunning == true
            if a != b { return a }
            return precedes((left, configs[left]?.name ?? running[left]?.name ?? left),
                            (right, configs[right]?.name ?? running[right]?.name ?? right))
        }
        for path in paths {
            let project = running[path]
            let managed = !(presentation.activeTargets[path] ?? []).isEmpty
            if let project, project.isRunning || project.freshness?.state == .starting || managed || configs[path] == nil {
                projectRow(name: configs[path]?.name ?? project.name, path: path, submenu: makeProjectMenu(project), to: root)
            } else if let config = configs[path] {
                projectRow(name: config.name, path: path, submenu: makeStoppedMenu(config, failed: launchFailed(project, config: config)), to: root)
            }
        }
        if paths.isEmpty && error == nil { note(scanning ? "扫描中…" : "暂无项目", to: root) }
        root.addItem(.separator())
        add("添加项目…", action: #selector(addProject), to: root).keyEquivalent = "n"
        let more = NSMenu()
        add("刷新", action: #selector(refresh), to: more).keyEquivalent = "r"
        add("关于 DevBar…", action: #selector(showAbout), to: more)
        add("退出 DevBar", action: #selector(quit), to: more).keyEquivalent = "q"
        addSubmenu("更多", child: more, to: root)
        return root
    }

    private func addOperationControl(_ operation: String, path: String, to menu: NSMenu) {
        let row = operation == "启动中"
            ? add("停止", action: #selector(stopProject(_:)), value: path, to: menu)
            : note(operation, to: menu)
        row.identifier = NSUserInterfaceItemIdentifier("control")
    }

    private func makeStoppedMenu(_ config: SavedProject, failed: Bool) -> NSMenu {
        let child = NSMenu()
        note(displayPath(config.path), to: child)
        if let message = messages[config.path] { note(message, to: child) }
        else if failed { note("运行失败", to: child) }
        child.addItem(.separator())
        if let operation = operations[config.path] { addOperationControl(operation, path: config.path, to: child) }
        else { add(failed ? "重试" : "运行", action: #selector(startProject(_:)), value: config.id, to: child).identifier = NSUserInterfaceItemIdentifier("control") }
        let logInline = failed && presentation.logs.contains(config.id)
        if logInline { add("查看日志", action: #selector(showLog(_:)), value: config.id, to: child) }
        let more = makeMoreMenu(path: config.path, config: config, includeLog: !logInline)
        child.addItem(.separator())
        addSubmenu("更多", child: more, to: child)
        return child
    }

    private func webpageURL(_ listener: Listener, config: SavedProject?) -> String {
        if let config, let target = presentation.selected(config), target.kind == .staticWeb, let file = target.container {
            let name = URL(fileURLWithPath: file).lastPathComponent.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "?#"))) ?? ""
            return listener.url + "/" + name
        }
        return listener.url
    }

    private func makeProjectMenu(_ project: Project) -> NSMenu {
        let config = saved.first(where: { $0.path == project.path })
        let expectsDesktop = config.flatMap { presentation.selected($0) }?.kind == .desktop
        let ownsThisApp = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path.hasPrefix(project.path + "/")
        let child = NSMenu()
        note(displayPath(project.path), to: child)
        if let message = messages[project.path] { note(message, to: child) }
        child.addItem(.separator())
        if ownsThisApp {
            add("打开应用", action: #selector(openOwnPanel), value: project.path, to: child).identifier = NSUserInterfaceItemIdentifier("entry-0")
        } else if let session = project.session {
            let row = add(session.kind == .browserExtension ? "打开插件" : session.kind == .ios ? "打开模拟器" : "打开应用", action: #selector(openTargetSession(_:)), value: project.path, to: child)
            row.identifier = NSUserInterfaceItemIdentifier("entry-0")
        } else if let desktop = project.desktop, desktop.canOpen {
            let row = add("打开应用", action: #selector(openDesktop(_:)), value: project.path, to: child)
            row.identifier = NSUserInterfaceItemIdentifier("entry-0")
            row.isEnabled = desktop.canOpen
        } else if !expectsDesktop, project.entryPoints.count > 1 {
            let addresses = NSMenu()
            for listener in project.entryPoints {
                add("localhost:\(listener.port)", action: #selector(openURL(_:)), value: webpageURL(listener, config: config), to: addresses)
            }
            addSubmenu("打开网页", child: addresses, to: child)
            child.items.last?.identifier = NSUserInterfaceItemIdentifier("entry-0")
        } else if !expectsDesktop, let listener = project.entryPoints.first {
            add("打开网页", action: #selector(openURL(_:)), value: webpageURL(listener, config: config), to: child).identifier = NSUserInterfaceItemIdentifier("entry-0")
        }
        let managed = !(presentation.activeTargets[project.path] ?? []).isEmpty
        let failed = launchFailed(project, config: config)
        if project.freshness?.state == .starting, !project.isRunning, operations[project.path] == nil {
            note("启动中", to: child).identifier = NSUserInterfaceItemIdentifier("entry-0")
        }
        if let operation = operations[project.path] {
            addOperationControl(operation, path: project.path, to: child)
        } else if managed, let config, let run = runs[config.id] {
            let count = presentation.activeTargets[config.path]?.count ?? 0
            let retry = failed && count == 1 && (run.targetID == nil || run.targetID == presentation.selectedTargets[config.path])
            let value = project.path
            let row = add(retry ? "重试" : "停止", action: retry ? #selector(restartProject(_:)) : #selector(stopProject(_:)),
                          value: retry ? config.id : value, to: child)
            row.identifier = NSUserInterfaceItemIdentifier("control")
        } else {
            let row = add("停止", action: #selector(stopProject(_:)), value: project.path, to: child)
            row.identifier = NSUserInterfaceItemIdentifier("control")
            row.isEnabled = !project.controlProcesses.isEmpty
            if !row.isEnabled { row.toolTip = "暂时无法确认运行进程，请刷新后重试" }
        }
        child.addItem(.separator())
        let more = NSMenu()
        if (project.desktop?.pid != nil || project.session != nil), !project.entryPoints.isEmpty {
            let pages = NSMenu()
            for listener in project.entryPoints {
                add(listener.url, action: #selector(openURL(_:)), value: listener.url, to: pages)
            }
            addSubmenu("附属网页", child: pages, to: more)
        }
        for listener in project.entryPoints {
            let title = project.entryPoints.count == 1 ? "复制地址" : "复制 :\(listener.port)"
            add(title, action: #selector(copyURL(_:)), value: listener.url, to: more)
        }
        if !project.entryPoints.isEmpty { more.addItem(.separator()) }
        if child.items.contains(where: { $0.identifier?.rawValue == "control" && $0.action == #selector(restartProject(_:)) }) {
            add("停止", action: #selector(stopProject(_:)), value: project.path, to: more)
        }
        let management = makeMoreMenu(path: project.path, config: config)
        for row in management.items { management.removeItem(row); more.addItem(row) }
        addSubmenu("更多", child: more, to: child)
        return child
    }

    private func makeMoreMenu(path: String, config: SavedProject?, includeLog: Bool = true) -> NSMenu {
        let more = NSMenu()
        if let config {
            if projects.contains(where: { $0.path == path }), operations[path] == nil {
                add("重启", action: #selector(restartProject(_:)), value: config.id, to: more)
            }
            let targets = presentation.profiles[path]?.targets ?? []
            if targets.count > 1 || config.targetID.map({ id in !targets.contains { $0.id == id } }) == true
                || !config.command.isEmpty && !targets.isEmpty && presentation.selected(config) == nil {
                let choices = NSMenu()
                for target in targets {
                    let active = presentation.activeTargets[path]?.contains(target.id) == true
                    let phase = presentation.targetPhases[path]?[target.id]
                    let status = phase == .failed ? "运行失败" : (phase == .starting ? "启动中" : (active ? "运行中" : "已停止"))
                    let chooseOnly = projects.contains(where: { $0.path == path }) && (presentation.activeTargets[path] ?? []).isEmpty
                    let row = add(chooseOnly ? target.title : target.title + " · " + status,
                        action: chooseOnly ? #selector(selectTarget(_:)) : #selector(toggleTarget(_:)), value: config.id + "\n" + target.id, to: choices)
                    if chooseOnly { row.state = config.targetID == target.id || config.command == target.command ? .on : .off }
                    row.isEnabled = operations[path] == nil
                    row.toolTip = target.environmentIssue.map { ProjectFeedback.message($0) }
                }
                addSubmenu("运行方式", child: choices, to: more)
                more.addItem(.separator())
            }
        }

        if config == nil, projects.contains(where: { $0.path == path }) {
            add("重启", action: #selector(restartObservedProject(_:)), value: path, to: more).isEnabled = operations[path] == nil
            add("设置…", action: #selector(editObservedProject(_:)), value: path, to: more).isEnabled = operations[path] == nil
        }

        if let config, let target = presentation.selected(config) {
            if target.kind == .miniapp {
                add("开发工具", action: #selector(openProjectTool(_:)), value: config.id, to: more)
            } else if target.container?.hasSuffix("xcodeproj") == true || target.container?.hasSuffix("xcworkspace") == true {
                add("打开工程", action: #selector(openProjectTool(_:)), value: config.id, to: more)
            }
        }
        add("打开目录", action: #selector(reveal(_:)), value: path, to: more)
        if let config {
            if operations[path] == nil { add("设置…", action: #selector(editProject(_:)), value: config.id, to: more) }
            if includeLog && presentation.logs.contains(config.id) {
                add("查看日志", action: #selector(showLog(_:)), value: config.id, to: more)
            }
            if operations[path] == nil {
                more.addItem(.separator())
                let remove = add("移除", action: #selector(removeProject(_:)), value: config.id, to: more)
                remove.isEnabled = (presentation.activeTargets[path] ?? []).isEmpty
                if !remove.isEnabled { remove.toolTip = "请先停止项目" }
            }
        }
        return more
    }

    private func updateProjectMenus() { rebuild() }

    private func synchronize(_ current: NSMenu, with desired: NSMenu) {
        func keys(_ items: [NSMenuItem]) -> [String] {
            var separator = 0
            var occurrences: [String: Int] = [:]
            return items.map { item in
                let key: String
                if item.isSeparatorItem { separator += 1; key = "separator-\(separator)" }
                else if let id = item.identifier { key = id.rawValue }
                else if item.submenu != nil { key = "submenu-" + item.title.components(separatedBy: " · ")[0] }
                else { key = "\(item.action.map(NSStringFromSelector) ?? "label")-\(item.representedObject as? String ?? item.title)" }
                occurrences[key, default: 0] += 1
                return "\(key)#\(occurrences[key]!)"
            }
        }
        let originals = Dictionary(uniqueKeysWithValues: zip(keys(current.items), current.items))
        let desiredKeys = keys(desired.items)
        for (index, source) in desired.items.enumerated() {
            if let target = originals[desiredKeys[index]] {
                let action = source.action
                let owner = source.target
                target.title = source.title
                target.attributedTitle = source.attributedTitle
                target.representedObject = source.representedObject
                target.isEnabled = source.isEnabled
                target.keyEquivalent = source.keyEquivalent
                target.state = source.state
                target.image = source.image
                target.toolTip = source.toolTip
                if let existing = target.submenu, let replacement = source.submenu { synchronize(existing, with: replacement) }
                else {
                    let replacement = source.submenu
                    source.submenu = nil
                    target.submenu = replacement
                }
                target.action = action
                target.target = owner
                let position = current.index(of: target)
                if position != index { current.removeItem(target); current.insertItem(target, at: index) }
            } else {
                desired.removeItem(source)
                current.insertItem(source, at: index)
            }
        }
        let wanted = Set(desiredKeys)
        for (key, item) in originals where !wanted.contains(key) { current.removeItem(item) }
        current.update()
    }

    func verifyNativeMenu() {
        let first = SavedProject(name: "Web project", path: "/fixture/web", command: "npm run dev")
        let second = SavedProject(name: "API service", path: "/fixture/api", command: "python app.py")
        saved = [first, second]
        projects = []
        rebuild()
        func assertSystemItems(_ current: NSMenu) {
            for row in current.items {
                precondition(row.view == nil && row.attributedTitle == nil,
                             "Production menus must use system-rendered items without custom views or styling")
                if let child = row.submenu { assertSystemItems(child) }
            }
        }
        assertSystemItems(menu)
        precondition(menu.items.filter { $0.representedObject is String && $0.submenu != nil }.count == 2)
        assertSystemItems(menu)
        let listener = Listener(pid: 101, port: 5173, process: "node")
        let run = RunRecord(token: "auto-open", pid: 101, signature: "fixture", startedAt: Date(), exitCode: nil, targetID: "dev")
        runs[first.id] = run
        presentation.activeTargets[first.path] = ["dev"]
        projects = [Project(path: first.path, name: first.name, listeners: [], processes: [], entryPoints: [], auxiliaryServices: [])]
        pendingOpens[first.path] = PendingOpen(token: run.token, kind: .web, deadline: Date().addingTimeInterval(180))
        precondition(takeReadyOpen(path: first.path) == nil && pendingOpens[first.path] != nil,
                     "Wait for a verified webpage entry")
        projects[0] = Project(path: first.path, name: first.name, listeners: [listener], processes: [], entryPoints: [listener], auxiliaryServices: [])
        let automatic = takeReadyOpen(path: first.path)
        precondition(automatic?.action == #selector(openURL(_:)) && automatic?.representedObject as? String == listener.url)
        precondition(takeReadyOpen(path: first.path) == nil, "Auto-open once per launch")
        pendingOpens[first.path] = PendingOpen(token: run.token, kind: .desktop, deadline: Date().addingTimeInterval(180))
        precondition(takeReadyOpen(path: first.path) == nil, "Desktop launches must not open their development server")
        projects[0].desktop = DesktopTarget(runtime: "Electron", pid: 101)
        precondition(takeReadyOpen(path: first.path)?.action == #selector(openDesktop(_:)),
                     "Desktop readiness must immediately select the application window")
        precondition(takeReadyOpen(path: first.path) == nil, "Open a desktop window only once per launch")
        projects[0].desktop = nil
        pendingOpens[first.path] = PendingOpen(token: run.token, kind: .service, deadline: .distantFuture)
        awaitReadyOpen(path: first.path, token: run.token)
        precondition(pendingOpens[first.path] == nil, "Background services must not poll for or open a browser window")
        pendingOpens[first.path] = PendingOpen(token: "previous-launch", kind: .web, deadline: Date().addingTimeInterval(180))
        precondition(takeReadyOpen(path: first.path) == nil && pendingOpens[first.path] == nil, "Ignore superseded launches")
        pendingOpens[first.path] = PendingOpen(token: run.token, kind: .web, deadline: .distantPast)
        precondition(takeReadyOpen(path: first.path) == nil && pendingOpens[first.path] == nil, "Expire delayed launches")
        pendingOpens[first.path] = PendingOpen(token: run.token, kind: .web, deadline: .distantFuture)
        presentation.targetPhases[first.path] = ["dev": .failed]
        precondition(takeReadyOpen(path: first.path) == nil && pendingOpens[first.path] == nil, "Do not open failed launches")
        print("PASS: automatic opening waits for readiness, opens once, ignores failed/expired/superseded starts and desktop dev servers; no windows opened")
        print("PASS: standard NSMenu action routing without custom menu views or attributed styling; project submenus retained")
        let desktopTarget = LaunchTarget(id: "dev", title: "桌面端", kind: .desktop, directory: first.path, command: first.command)
        presentation.profiles[first.path] = ProjectProfile(path: first.path, targets: [desktopTarget], notes: [])
        precondition(!makeProjectMenu(projects[0]).items.contains { $0.action == #selector(openURL(_:)) },
                     "A selected desktop target must not silently open its renderer in a browser")
        let ownPath = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().path
        let own = Project(path: ownPath, name: "DevBar", listeners: [], processes: [], entryPoints: [], auxiliaryServices: [])
        precondition(makeProjectMenu(own).items.contains { $0.action == #selector(openOwnPanel) })
        print("PASS: selected desktop entries never fall back to browser renderers; DevBar opens its own panel")
    }

    func verifyMenuRefresh() {
        let path = "/devbar/menu-refresh-fixture"
        let config = SavedProject(name: "Fixture", path: path, command: "npm run dev")
        let process = ProjectProcess(pid: 101, executable: "node", category: .project, label: "Vite", canStop: true)
        var initial = Project(path: path, name: "Fixture", listeners: [], processes: [process], entryPoints: [], auxiliaryServices: [])
        initial.freshness = RuntimeFreshness(state: .starting, reason: "启动中")
        saved = [config]
        runs = [config.id: RunRecord(token: "fixture", pid: 101, signature: "test", startedAt: Date(), exitCode: nil, targetID: "dev")]
        presentation.activeTargets[path] = ["dev"]
        presentation.selectedTargets[path] = "dev"
        projects = [initial]
        rebuild()
        let child = menu.items.first(where: { $0.representedObject as? String == path })!.submenu!
        let placeholder = child.items.first(where: { $0.identifier?.rawValue == "entry-0" })!
        let stop = child.items.first(where: { $0.action == #selector(stopProject(_:)) })!
        precondition(placeholder.title.contains("启动中"))
        for port in [5112, 6001] {
            let listener = Listener(pid: 101, port: port, process: "node")
            projects = [Project(path: path, name: "Fixture", listeners: [listener], processes: [process], entryPoints: [listener], auxiliaryServices: [])]
            updateProjectMenus()
            precondition(child.items.contains(where: { $0 === placeholder && $0.title == "打开网页" && $0.representedObject as? String == listener.url }))
            let more = child.items.first(where: { $0.title == "更多" })!.submenu!
            precondition(more.items.filter { $0.title == "复制地址" && $0.representedObject as? String == listener.url }.count == 1)
            precondition(child.items.contains(where: { $0 === stop && $0.action == #selector(stopProject(_:)) }))
        }
        let endpoints = [5112, 6001].map { Listener(pid: 101, port: $0, process: "node") }
        projects = [Project(path: path, name: "Fixture", listeners: endpoints, processes: [process], entryPoints: endpoints, auxiliaryServices: [])]
        rebuild()
        precondition(child.items.filter { $0.title == "打开网页" }.count == 1)
        precondition(placeholder.submenu?.items.count == 2)
        let endpoint = endpoints[0]
        projects = [Project(path: path, name: "Fixture", listeners: [endpoint], processes: [process], entryPoints: [endpoint], auxiliaryServices: [])]
        rebuild()
        precondition(placeholder.submenu == nil && placeholder.action == #selector(openURL(_:)))
        var inactiveDesktop = projects[0]
        inactiveDesktop.desktop = DesktopTarget(runtime: "Electron", identifier: "fixture.desktop")
        precondition(inactiveDesktop.activityDetail == "localhost:5112")
        projects = [inactiveDesktop]
        rebuild()
        precondition(placeholder.isEnabled && placeholder.action == #selector(openURL(_:)))
        precondition(stop.title == "停止")
        inactiveDesktop.desktop?.pid = 101
        inactiveDesktop.freshness = RuntimeFreshness(state: .failed, reason: "上一次命令已退出")
        precondition(inactiveDesktop.activityDetail == "桌面应用")
        projects = [inactiveDesktop]
        rebuild()
        precondition(placeholder.isEnabled && placeholder.action == #selector(openDesktop(_:)))
        precondition(!launchFailed(inactiveDesktop, config: config) && stop.title == "停止")
        projects = [initial]
        updateProjectMenus()
        precondition(placeholder.title.contains("启动中"))
        precondition(!child.items.first(where: { $0.title == "更多" })!.submenu!.items.contains(where: { $0.title == "复制地址" }))
        operations[path] = "停止中…"
        rebuild()
        precondition(stop.action == nil && !stop.isEnabled)
        operations[path] = nil
        projects = []
        rebuild()
        let stoppedChild = menu.items.first(where: { $0.representedObject as? String == path })!.submenu!
        precondition(stoppedChild === child)
        precondition(stop.title == "运行" && stop.action == #selector(startProject(_:)))
        let failed = Project(path: path, name: "Fixture", listeners: [], processes: [], entryPoints: [], auxiliaryServices: [],
                             freshness: RuntimeFreshness(state: .failed, reason: "命令已退出"))
        presentation.activeTargets[path] = []
        projects = [failed]
        rebuild()
        precondition(launchFailed(failed, config: config) && stop.title == "重试" && stop.action == #selector(startProject(_:)))
        precondition(pollInterval == 10)
        menuOpen = true
        precondition(pollInterval == 3)
        launchDeadlines[path] = Date().addingTimeInterval(10)
        precondition(pollInterval == 1)
        projects = [inactiveDesktop]
        presentation.activeTargets[path] = []
        rebuild()
        precondition(child.items.contains { $0.title == "停止" && $0.action == #selector(stopProject(_:)) })
        precondition(!child.items.contains { $0.title.contains("其他应用") || $0.title.contains("启动它") })
        print("PASS: live startup/port/stop/run transitions preserve menu items, disable duplicate actions and use adaptive polling")
    }

    func verifyAddedProjectLifecycle(_ config: SavedProject) {
        func wait(_ reason: String, until condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(30)
            while !condition() && Date() < deadline { CommandExecution.pump(0.02) }
            if !condition() {
                let model = panel.visible.first { $0.path == config.path }
                fputs("Lifecycle timeout: " + reason + "; window=\(panelWindow.isVisible), row=\(model?.detail ?? "missing"), " +
                      "operation=\(operations[config.path] ?? "idle"), pendingOpen=\(pendingOpens[config.path] != nil), " +
                      "active=\(presentation.activeTargets[config.path] ?? []), message=\(messages[config.path] ?? "")\n", stderr)
                preconditionFailure(reason)
            }
        }
        preparePanel()
        panelWindow.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        let anchor = NSView()
        saveNewProject(config, below: anchor)
        let path = config.path
        wait("Saving must reopen the panel on the new row") {
            panelWindow.isVisible && panel.visible.contains { $0.path == path }
        }
        defer { closePanel() }
        for waitForReceipt in [false, true] {
            panel.verifyPrimaryAction(path: path, label: "运行", enabled: true, click: true)
            if waitForReceipt {
                wait("Expected a controllable launch still waiting for its webpage") {
                    self.operations[path] == nil && self.pendingOpens[path] != nil
                }
            }
            panel.verifyPrimaryAction(path: path, label: "停止", enabled: true, click: true)
            panel.verifyPrimaryAction(path: path, label: "停止中…", enabled: false)
            wait("Stop must finish and preserve the project") { self.operations[path] == nil }
            precondition(messages[path] == nil && pendingOpens[path] == nil)
            precondition((presentation.activeTargets[path] ?? []).isEmpty)
            panel.verifyPrimaryAction(path: path, label: "运行", enabled: true)
        }
        print("PASS: add returns to the new row; real row stops both queued and recorded starts, disables duplicate stops and suppresses automatic opening")
    }

    func verifyInteractionLatency(saved: [SavedProject], state: ProjectPresentation, stopping path: String?, target: String?) {
        self.saved = saved
        presentation = state
        runs = state.runs
        projects = saved.compactMap { config in
            guard let run = runs[config.id], run.exitCode == nil else { return nil }
            return Project(path: config.path, name: config.name, listeners: [], processes: [
                ProjectProcess(pid: run.pid, executable: "zsh", category: .project, label: "开发会话", canStop: true)
            ], entryPoints: [], auxiliaryServices: [])
        }
        if let path, var current = try? Discovery.scan(knownPaths: [path], light: true, onlyPaths: [path]).first(where: { $0.path == path }) {
            current.freshness = RuntimeFreshnessInspector.inspect(current, persist: false)
            projects.removeAll { $0.path == path }
            projects.append(current)
        }
        var longest = 0.0
        for _ in 0..<8 {
            let start = ProcessInfo.processInfo.systemUptime
            rebuild()
            longest = max(longest, ProcessInfo.processInfo.systemUptime - start)
        }
        precondition(longest < 0.25, "Panel rebuild blocked the main thread: \(longest)s")
        print(String(format: "PASS: %d projects, maximum panel rebuild %.1fms", saved.count, longest * 1000))
        guard let path else { return }
        refresh()
        // Exercise the actual panel stop action and its asynchronous completion,
        // including the explicit target route used by the normal stop button.
        let sender = NSMenuItem()
        sender.representedObject = target.map { path + "\n" + $0 } ?? path
        let start = ProcessInfo.processInfo.systemUptime
        stopProject(sender)
        let feedback = ProcessInfo.processInfo.systemUptime - start
        precondition(operations[path] == "停止中…" && feedback < 0.25)
        let deadline = Date().addingTimeInterval(8)
        while operations[path] != nil && Date() < deadline { CommandExecution.pump(0.01) }
        precondition(operations[path] == nil && messages[path] == nil, messages[path] ?? "Stop timed out")
        let active = presentation.activeTargets[path] ?? []
        precondition(target.map { !active.contains($0) } ?? active.isEmpty)
        if active.isEmpty { precondition(!projects.contains { $0.path == path }) }
        print(String(format: "PASS: stop feedback %.1fms, completion %.2fs; target state updated before discovery", feedback * 1000, ProcessInfo.processInfo.systemUptime - start))
        let refreshDeadline = Date().addingTimeInterval(30)
        var longestTick = 0.0
        while scanning && Date() < refreshDeadline {
            let tick = ProcessInfo.processInfo.systemUptime
            CommandExecution.pump(0.01)
            longestTick = max(longestTick, ProcessInfo.processInfo.systemUptime - tick)
        }
        precondition(!scanning && longestTick < 0.25, "Background refresh blocked panel events")
        precondition(target.map { presentation.activeTargets[path]?.contains($0) != true } ?? (presentation.activeTargets[path] ?? []).isEmpty)
        if active.isEmpty { precondition(!projects.contains { $0.path == path }) }
        print(String(format: "PASS: concurrent discovery did not restore stopped target; longest main-loop tick %.1fms", longestTick * 1000))
    }

    private func report(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = ProjectFeedback.message(error)
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func noteActivity(_ path: String) {
        let now = Date()
        presentation.activity[path] = now
        let store = self.store
        activityQueue.async {
            try? store.recordActivity(path: path, at: now)
        }
    }

    private func saveNewProject(_ config: SavedProject, below anchor: NSView) {
        let store = self.store
        perform(path: config.path, message: "保存中…", reportFailure: true, onSuccess: { [weak self] in
            guard let self else { return }
            if !self.panelWindow.isVisible { self.showPanel(below: anchor) }
            self.panel.revealProject(config.path)
        }) { try store.save(config) }
    }

    private func saveEditor(_ config: SavedProject, existingOnly: Bool) {
        let store = self.store
        perform(path: config.path, message: "保存中…", reportFailure: true) {
            try store.save(config, existingOnly: existingOnly)
        }
    }

    @objc private func addProject() {
        closePanel()
        if let config = ProjectEditor.add(), let button = item?.button { saveNewProject(config, below: button) }
    }

    @objc private func editProject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let config = saved.first(where: { $0.id == id }), operations[config.path] == nil else { return }
        closePanel()
        if let edited = ProjectEditor.edit(config) { saveEditor(edited, existingOnly: true) }
    }

    @objc private func removeProject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let config = saved.first(where: { $0.id == id }), operations[config.path] == nil else { return }
        let store = self.store
        perform(path: config.path, message: "移除中…", reportFailure: true) { try store.remove(id) }
    }

    @objc private func showLog(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let project = saved.first(where: { $0.id == id }) else { return }
        if NSWorkspace.shared.open(store.logURL(id)) { noteActivity(project.path); rebuild() }
    }

    private func perform(path: String, message: String, opensWhenReady: Bool = false, reportFailure: Bool = false, onSuccess: (() -> Void)? = nil, work: @escaping () throws -> Void) {
        guard operations[path] == nil else { return }
        let store = self.store
        operations[path] = message
        pendingOpens[path] = nil
        configRevision += 1
        messages[path] = nil
        rebuild()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { () -> ([RunRecord], [SavedProject], ProjectPresentation) in
                do { try work() }
                catch { store.logIssue(path: path, error: error); throw error }
                let configs = try store.load()
                let table = try ProcessTable.read()
                let state = ProjectPresentation.read(saved: configs, store: store, table: table)
                let active = configs.first(where: { $0.path == path }).map { config in
                    store.runs(config.id).filter { ProjectRunner.active($0, path: path, table: table) }
                } ?? []
                return (active, configs, state)
            }
            DispatchQueue.main.async {
                let stopRequested = opensWhenReady && self.operations[path] == "停止中…"
                self.operations[path] = nil
                self.configRevision += 1
                if case .success(let (_, configs, state)) = result {
                    self.saved = configs; self.presentation = state; self.runs = state.runs
                }
                // Before a start has published its receipt, stop is queued on this operation.
                // Never auto-open a launch whose stop was already requested.
                if stopRequested, case .success(let (active, _, _)) = result, !active.isEmpty {
                    let stop = NSMenuItem()
                    stop.representedObject = path
                    self.stopProject(stop)
                    return
                }
                if opensWhenReady, !stopRequested, case .success(let (activeRuns, _, state)) = result,
                   let config = self.saved.first(where: { $0.path == path }),
                   let run = activeRuns.first(where: { $0.targetID == state.selected(config)?.id })
                    ?? activeRuns.max(by: { $0.startedAt < $1.startedAt }) {
                    self.launchDeadlines[path] = Date().addingTimeInterval(30)
                    self.pendingOpens[path] = PendingOpen(token: run.token, kind: state.selected(config)?.kind,
                        deadline: Date().addingTimeInterval(180))
                    self.presentation.activity[path] = Date()
                    self.runs[config.id] = run
                    self.presentation.activeTargets[path] = Set(activeRuns.compactMap(\.targetID))
                    self.presentation.selectedTargets[path] = run.targetID
                    self.presentation.logs.insert(config.id)
                    self.awaitReadyOpen(path: path, token: run.token)
                    let phase = run.targetID.flatMap { state.targetPhases[path]?[$0] }
                    let freshness = RuntimeFreshness(state: phase == .failed ? .failed : .starting, reason: "正在确认运行状态")
                    if let index = self.projects.firstIndex(where: { $0.path == path }) {
                        if !self.projects[index].isRunning { self.projects[index].freshness = freshness }
                    } else {
                        self.projects.append(Project(path: path, name: config.name, listeners: [], processes: [
                            ProjectProcess(pid: run.pid, executable: "zsh", category: .project, label: "启动命令", canStop: true)
                        ], entryPoints: [], auxiliaryServices: [], freshness: freshness))
                    }
                } else { self.launchDeadlines[path] = nil }
                if case .failure(let error) = result {
                    self.messages[path] = error.localizedDescription.contains("已经运行") ? nil : ProjectFeedback.message(error)
                    if let config = self.saved.first(where: { $0.path == path }) { self.presentation.logs.insert(config.id) }
                    if reportFailure { self.report(error) }
                }
                self.rebuild()
                if case .success = result { onSuccess?() }
                self.refresh()
            }
        }
    }

    /// Explicit launches watch their own readiness independently of the full
    /// project-list refresh, so unrelated slow services cannot delay opening.
    private func awaitReadyOpen(path: String, token: String) {
        guard let request = pendingOpens[path], request.token == token else { return }
        if [.service, .script, .tool].contains(request.kind) {
            pendingOpens[path] = nil
            return
        }
        guard request.deadline > Date() else { pendingOpens[path] = nil; return }
        let store = self.store
        DispatchQueue.global(qos: .userInitiated).async {
            let scanned = try? Discovery.scanWithTable(knownPaths: [path], onlyPaths: [path])
            let project = scanned?.projects.first { $0.path == path }
            let configs = (try? store.load()) ?? []
            let table = scanned?.table ?? (try? ProcessTable.read()) ?? [:]
            let state = ProjectPresentation.read(saved: configs.filter { $0.path == path }, store: store, table: table)
            DispatchQueue.main.async {
                guard self.pendingOpens[path]?.token == token, self.operations[path] == nil else { return }
                if let config = self.saved.first(where: { $0.path == path }), let run = state.runs[config.id], run.token == token {
                    self.runs[config.id] = run
                    self.presentation.activeTargets[path] = state.activeTargets[path]
                    self.presentation.targetPhases[path] = state.targetPhases[path]
                }
                if let project {
                    if let index = self.projects.firstIndex(where: { $0.path == path }) { self.projects[index] = project }
                    else { self.projects.append(project) }
                }
                if let entry = self.takeReadyOpen(path: path), let action = entry.action {
                    NSApp.sendAction(action, to: self, from: entry)
                    return
                }
                guard self.pendingOpens[path]?.token == token else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    self.awaitReadyOpen(path: path, token: token)
                }
            }
        }
    }

    // Consume only requests created by an explicit Start/Restart in this app.
    // Routine scans and previously running projects must never reopen windows.
    private func takeReadyOpen(path: String, now: Date = Date()) -> NSMenuItem? {
        guard let request = pendingOpens[path] else { return nil }
        guard request.deadline > now,
              let config = saved.first(where: { $0.path == path }),
              let run = runs[config.id], run.token == request.token, run.exitCode == nil,
              let target = run.targetID,
              presentation.activeTargets[path]?.contains(target) == true,
              presentation.targetPhases[path]?[target] != .failed else {
            pendingOpens[path] = nil
            return nil
        }
        guard operations[path] == nil, let project = projects.first(where: { $0.path == path }),
              project.freshness?.state != .failed else { return nil }
        switch request.kind {
        case .desktop:
            guard project.desktop?.pid != nil || project.session?.kind == .desktop else { return nil }
        case .ios, .browserExtension:
            guard project.session?.kind == request.kind else { return nil }
        case .web, .staticWeb:
            guard let listener = project.entryPoints.first else { return nil }
            pendingOpens[path] = nil
            let entry = NSMenuItem(title: "打开网页", action: #selector(openURL(_:)), keyEquivalent: "")
            entry.representedObject = webpageURL(listener, config: config)
            return entry
        case .service, .script, .tool:
            pendingOpens[path] = nil
            return nil
        default: break
        }
        let menu = makeProjectMenu(project)
        guard let entry = menu.items.first(where: { $0.identifier?.rawValue == "entry-0" }),
              let action = entry.submenu?.items.first(where: { $0.action != nil && $0.isEnabled }) ?? (entry.action != nil ? entry : nil),
              action.isEnabled else { return nil }
        // Remove before dispatch so subsequent refreshes cannot open twice.
        pendingOpens[path] = nil
        return action
    }

    private func openReadyProjects() {
        for path in Array(pendingOpens.keys) {
            guard let entry = takeReadyOpen(path: path), let action = entry.action else { continue }
            NSApp.sendAction(action, to: self, from: entry)
        }
    }

    @objc private func openProjectTool(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let config = saved.first(where: { $0.id == id }), let target = ProjectProfiles.selected(config) else { return }
        if target.kind == .miniapp {
            let cli = "/Applications/wechatwebdevtools.app/Contents/MacOS/cli"
            guard FileManager.default.isExecutableFile(atPath: cli) else { messages[config.path] = "需要微信开发者工具"; rebuild(); return }
            perform(path: config.path, message: "打开中…") { try TargetRuntime.run(cli, ["open", "--project", target.directory]) }
        } else if let file = target.container {
            guard FileManager.default.fileExists(atPath: file) else { messages[config.path] = "请先运行以生成工程"; rebuild(); return }
            NSWorkspace.shared.open(URL(fileURLWithPath: file))
        }
    }

    @objc private func selectTarget(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        let parts = value.components(separatedBy: "\n")
        guard parts.count == 2, var config = saved.first(where: { $0.id == parts[0] }),
              let target = presentation.profiles[config.path]?.targets.first(where: { $0.id == parts[1] }) else { return }
        config.targetID = target.id
        config.command = target.command
        let store = self.store
        noteActivity(config.path)
        perform(path: config.path, message: "保存中…", reportFailure: true) { try store.save(config, existingOnly: true) }
    }

    @objc private func toggleTarget(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        let parts = value.components(separatedBy: "\n")
        guard parts.count == 2, var config = saved.first(where: { $0.id == parts[0] }),
              let target = presentation.profiles[config.path]?.targets.first(where: { $0.id == parts[1] }) else { return }
        if presentation.activeTargets[config.path]?.contains(target.id) == true, presentation.targetPhases[config.path]?[target.id] != .failed {
            let legacy = runs[config.id]?.targetID == nil
            let item = NSMenuItem(); item.representedObject = legacy ? config.path : config.path + "\n" + target.id; stopProject(item)
        } else {
            config.targetID = target.id; config.command = target.command
            let store = self.store
            perform(path: config.path, message: "启动中", opensWhenReady: true) {
                try store.save(config, existingOnly: true)
                try ProjectRunner.start(config, store: store)
            }
        }
    }

    @objc private func openTargetSession(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, operations[path] == nil, let session = projects.first(where: { $0.path == path })?.session else { return }
        operations[path] = "打开中…"
        rebuild()
        TargetRuntime.openSession(session) { [weak self] error in
            guard let self else { return }
            self.operations[path] = nil
            if let error { self.messages[path] = ProjectFeedback.message(error) } else { self.noteActivity(path); self.closePanel() }
            self.rebuild()
        }
    }

    @objc private func startProject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let config = saved.first(where: { $0.id == id }) else { return }
        let store = self.store
        perform(path: config.path, message: "启动中", opensWhenReady: true) { try ProjectRunner.start(config, store: store) }
    }

    @objc private func restartProject(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let config = saved.first(where: { $0.id == id }) else { return }
        let store = self.store
        let observed = projects.first { $0.path == config.path }
        perform(path: config.path, message: "启动中", opensWhenReady: true) { try ProjectRunner.restartProject(config, store: store, observed: observed) }
    }

    @objc private func restartObservedProject(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, let observed = projects.first(where: { $0.path == path }) else { return }
        let store = self.store
        perform(path: path, message: "启动中", opensWhenReady: true) {
            let existing = try store.load().first { $0.path == path }
            let config = existing ?? SavedProject(name: observed.name, path: path, command: "")
            if existing == nil { try store.save(config) }
            try ProjectRunner.restartProject(config, store: store, observed: observed)
        }
    }

    @objc private func editObservedProject(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, operations[path] == nil else { return }
        closePanel()
        if let config = ProjectEditor.edit(path: path) { saveEditor(config, existingOnly: false) }
    }

    @objc private func stopProject(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        let parts = value.components(separatedBy: "\n")
        let path = parts[0]
        let targetID = parts.count == 2 ? parts[1] : nil
        if operations[path] == "启动中", targetID == nil {
            operations[path] = "停止中…"
            pendingOpens[path] = nil
            rebuild()
            return
        }
        guard operations[path] == nil else { return }
        let store = self.store
        let observed = projects.first { $0.path == path }
        // Paint feedback before signalling the recorded process on a worker.
        operations[path] = "停止中…"
        pendingOpens[path] = nil
        configRevision += 1
        messages[path] = nil
        rebuild()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { () -> (ProjectRunner.StopOutcome, [RunRecord], [SavedProject]) in
                do {
                    if let observed, try store.load().first(where: { $0.path == path }) == nil {
                        try? store.save(SavedProject(name: observed.name, path: path, command: ""))
                    }
                    let config = try store.load().first { $0.path == path }
                    let before = try ProcessTable.read()
                    let owned = config.map { store.runs($0.id).filter { ProjectRunner.active($0, path: path, table: before) } } ?? []
                    let targets: [String?] = targetID.map { [$0] } ?? (owned.isEmpty ? (observed == nil ? [nil] : []) : Array(Set(owned.map(\.targetID))))
                    var forced = false, waiting = false, residual = Set<Int>()
                    for target in targets {
                        switch try ProjectRunner.stop(path: path, store: store, targetID: target).outcome {
                        case .stopped: break
                        case .forceStopped(let remaining): forced = true; residual.formUnion(remaining)
                        case .stillRunning: waiting = true
                        }
                    }
                    if targetID == nil, let observed, !waiting {
                        guard !observed.controlProcesses.isEmpty || !owned.isEmpty else { throw failure("暂时无法确认运行进程，请刷新后重试") }
                        if case .stillRunning = try ProjectRunner.stopObserved(observed) { waiting = true }
                    }
                    let table = try ProcessTable.read()
                    let active = config.map { store.runs($0.id).filter { ProjectRunner.active($0, path: path, table: table) } } ?? []
                    let outcome: ProjectRunner.StopOutcome = waiting ? .stillRunning : (forced ? .forceStopped(residual: residual.sorted()) : .stopped)
                    return (outcome, active, try store.load())
                } catch { store.logIssue(path: path, error: error); throw error }
            }
            DispatchQueue.main.async {
                self.operations[path] = nil
                self.configRevision += 1
                self.launchDeadlines[path] = nil
                switch result {
                case .success(let (outcome, active, configs)):
                    self.saved = configs
                    self.presentation.activity[path] = Date()
                    self.presentation.activeTargets[path] = Set(active.compactMap(\.targetID))
                    self.presentation.targetPhases[path] = self.presentation.targetPhases[path]?.filter { key, _ in active.contains { $0.targetID == key } }
                    if let config = self.saved.first(where: { $0.path == path }) {
                        self.runs[config.id] = active.first
                    }
                    switch outcome {
                    case .stopped:
                        // Flip the row to "已停止" right away instead of waiting
                        // for the next multi-second scan to observe the exit.
                        if active.isEmpty { self.projects.removeAll { $0.path == path } }
                    case .forceStopped(let residual):
                        if active.isEmpty && residual.isEmpty { self.projects.removeAll { $0.path == path } }
                        if !residual.isEmpty { self.messages[path] = "正在完成停止，请稍后刷新" }
                    case .stillRunning:
                        self.messages[path] = "尚未停止，请保存当前工作后重试"
                    }
                case .failure(let error):
                    self.messages[path] = ProjectFeedback.message(error)
                    if let config = self.saved.first(where: { $0.path == path }) { self.presentation.logs.insert(config.id) }
                }
                self.rebuild()
                self.refresh()
            }
        }
    }

    private func addSubmenu(_ title: String, child: NSMenu, to parent: NSMenu) {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        row.submenu = child
        parent.addItem(row)
    }

    @objc private func openDesktop(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String, operations[path] == nil else { return }
        closePanel()
        operations[path] = "打开中…"
        messages[path] = nil
        rebuild()
        DispatchQueue.global(qos: .userInitiated).async {
            let discovered = try? Discovery.scan(knownPaths: [path], onlyPaths: [path]).first { $0.path == path }
            let target = discovered?.desktop ?? DesktopApplications.resolve(path: path, processes: [], commands: [:],
                directories: [:], candidates: DesktopApplications.candidates())
            DispatchQueue.main.async {
                guard let target else {
                    self.operations[path] = nil
                    self.messages[path] = "未找到桌面应用，请先启动桌面端"
                    self.rebuild()
                    return
                }
                DesktopApplications.open(target) { error in
                    self.operations[path] = nil
                    if let error { self.messages[path] = ProjectFeedback.message(error) } else { self.noteActivity(path) }
                    self.rebuild()
                    self.refresh()
                }
            }
        }
    }

    @objc private func openURL(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let url = URL(string: value),
              let project = projects.first(where: { $0.entryPoints.contains { $0.port == url.port && $0.scheme == url.scheme } }),
              let listener = project.entryPoints.first(where: { $0.port == url.port && $0.scheme == url.scheme }), operations[project.path] == nil else { return }
        guard let identity = project.processes.first(where: { $0.pid == listener.pid })?.identity
            ?? project.controlProcesses.first(where: { $0.pid == listener.pid }) else {
            messages[project.path] = "请刷新项目状态后重试"; rebuild(); refresh(); return
        }
        var observation = project
        observation.controlProcesses = [identity]
        operations[project.path] = "打开中…"
        messages[project.path] = nil
        rebuild()
        DispatchQueue.global(qos: .userInitiated).async {
            let current = (try? ProcessTable.read(identity.pid)) ?? [:]
            let valid = !ProjectRunner.verifiedControls(observation, table: current).isEmpty
            DispatchQueue.main.async {
                self.operations[project.path] = nil
                if valid, NSWorkspace.shared.open(url) {
                    self.noteActivity(project.path)
                    self.closePanel()
                } else { self.messages[project.path] = "运行入口已改变，请刷新后重试" }
                self.rebuild()
                self.refresh()
            }
        }
    }

    @objc private func copyURL(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    @objc private func reveal(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        noteActivity(path); rebuild()
    }

    @objc private func showAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [.applicationName: "DevBar"])
    }

    @objc private func quit() { NSApp.terminate(nil) }
}
