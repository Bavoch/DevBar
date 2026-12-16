import AppKit
import Foundation
import ImageIO

let cliArguments = CommandLine.arguments
func cliValue(_ flag: String) -> String? {
    guard let index = cliArguments.firstIndex(of: flag), index + 1 < cliArguments.count else { return nil }
    return cliArguments[index + 1]
}

if cliArguments.count == 2 && ["--version", "version"].contains(cliArguments[1]) {
    print(AppInfo().commandLineVersion)
} else if let path = cliValue("--runtime-source"), let target = cliValue("--target") {
    do {
        let plan = try ManagedSync.plan(path: path, target: target)
        let source = try ManagedSync.source(plan)
        let pid = Int(ProcessInfo.processInfo.environment["DEVBAR_WITNESS_PID"] ?? "") ?? 0
        guard let live = try ProcessTable.read(pid)[pid], live.uid == Int(getuid()) else { throw failure("运行实例不存在") }
        let value: [String: Any] = ["sourceDigest": source, "instanceID": "\(pid):\(live.signature)"]
        print(String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)); exit(0)
    } catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }

} else if let path = cliValue("--run-workspace") {
    do { try ProjectProfiles.profile(path).runWorkspace() }
    catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if let path = cliValue("--develop-project"), let command = cliValue("--development-command") {
    do { try DevelopmentRuntime.run(path: path, command: command) }
    catch let error as DevelopmentRuntime.CommandExit { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(Int32(error.code)) }
    catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if ["sync", "status", "doctor", "inventory", "init", "stop"].contains(cliArguments.dropFirst().first ?? "") || cliArguments.contains("--sync-project") || cliArguments.contains("--sync-status") {
    let action = cliArguments.contains("--sync-status") ? "status" : cliArguments.contains("--sync-project") ? "sync" : cliArguments[1]
    let positional = cliArguments.count > 2 && !cliArguments[2].hasPrefix("-") ? cliArguments[2] : nil
    let path = cliValue("--sync-project") ?? cliValue("--sync-status") ?? positional
    do {
        guard let path else { throw failure("用法：devbar sync|status|doctor|inventory|init|stop 项目目录 [--target ID] [--json] [--plan]") }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: ProjectSync.canonical(path), isDirectory: &directory), directory.boolValue else { throw failure("项目目录不存在") }
        let options = Array(cliArguments.dropFirst(3))
        let supported: Set<String> = ["sync": ["--target", "--json", "--plan"], "status": ["--target", "--json"],
            "doctor": ["--json"], "inventory": ["--json"], "init": ["--target", "--json", "--plan", "--write"], "stop": ["--target", "--json"]][action] ?? []
        var index = 0
        while index < options.count {
            let option = options[index]
            guard supported.contains(option) else { throw failure("命令 \(action) 不支持参数：\(option)") }
            if option == "--target" { index += 1; guard index < options.count, !options[index].hasPrefix("--") else { throw failure("--target 缺少目标 ID") } }
            index += 1
        }
        let output: (String, Int32)
        if action == "doctor" {
            let diagnosis = ProjectDiagnostics.inspect(path)
            let blocked = diagnosis.issues.contains(where: { $0.severity == "error" }) || diagnosis.capabilities.contains(where: { $0.launch == "blocked" })
            output = try SyncRouter.encode(diagnosis, state: blocked ? "unconfirmed" : "ready")
        } else if action == "inventory" {
            let inventory = try ProjectDiagnostics.inventory(path)
            let blocked = !inventory.issues.isEmpty || inventory.projects.contains { project in
                project.issues.contains { $0.severity == "error" } || project.capabilities.contains { $0.launch == "blocked" }
            }
            output = try SyncRouter.encode(inventory, state: blocked ? "unconfirmed" : "ready")
        } else if action == "init" {
            output = try SyncRouter.draft(path: path, target: cliValue("--target"), write: cliArguments.contains("--write") && !cliArguments.contains("--plan"))
        } else if action == "stop" {
            output = try ManagedSync.stopTarget(path: path, target: cliValue("--target"))
        } else {
            output = MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.prohibited)
                return SyncRouter.execute(action: action, path: path, target: cliValue("--target"), planOnly: cliArguments.contains("--plan"))
            }
        }
        print(output.0); exit(output.1)
    } catch {
        let output = try SyncRouter.encode(SyncReport(state: "setupRequired", reason: error.localizedDescription), state: "setupRequired")
        print(output.0); exit(output.1)
    }
} else if let path = cliValue("--profile-project") {
    do {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        print(String(decoding: try encoder.encode(ProjectProfiles.profile(path)), as: UTF8.self))
    } catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if let path = cliValue("--run-target") {
    do {
        if ProcessInfo.processInfo.environment["DEVBAR_DEVELOPMENT"] == "1" {
            try TargetRuntime.launch(path: path, id: cliValue("--target") ?? "", headless: cliArguments.contains("--headless") || ProcessInfo.processInfo.environment["DEVBAR_HEADLESS"] == "1")
        } else {
            let id = cliValue("--target") ?? ""
            let command = ProjectProfiles.runner(path, id: id) + (cliArguments.contains("--headless") ? " --headless" : "")
            try DevelopmentRuntime.run(path: path, command: command)
        }
    }
    catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if let path = cliValue("--freshness-project") ?? cliValue("--record-runtime") {
    do {
        let store = ProjectStore()
        let saved = try store.load()
        let scanned = try Discovery.scanWithTable(knownPaths: saved.map(\.path) + [path])
        guard let project = scanned.projects.first(where: { $0.path == URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path }) else { throw failure("项目未运行") }
        let report = RuntimeFreshnessInspector.inspect(project, persist: cliValue("--record-runtime") != nil, table: scanned.table, saved: saved)
        if let report { print(String(decoding: try JSONEncoder().encode(report), as: UTF8.self)) }
        else { print("{\"state\":\"none\",\"reason\":\"无开发会话或受管回执，不显示版本徽章\"}") }
    } catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if let path = cliValue("--desktop-project") ?? cliValue("--open-desktop-project") {
    do {
        let project = try Discovery.scan(knownPaths: [path], onlyPaths: [path]).first { $0.path == path }
        let target = project?.desktop ?? DesktopApplications.resolve(path: path, processes: [], commands: [:], directories: [:], candidates: DesktopApplications.candidates())
        if cliValue("--open-desktop-project") != nil {
            guard let target else { throw failure("未找到桌面应用") }
            try MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.prohibited)
                var done = false
                var openingError: Error?
                DesktopApplications.open(target) { error in openingError = error; done = true }
                let deadline = Date().addingTimeInterval(15)
                while !done && Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }
                guard done else { throw failure("打开应用超时") }
                if let openingError { throw openingError }
                print("Opened desktop application")
            }
        } else {
            let data = try JSONEncoder().encode(target)
            print(String(decoding: data, as: UTF8.self))
        }
    } catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--remember-running") {
    do {
        let store = ProjectStore()
        let saved = try store.load()
        let only = cliValue("--project").map { URL(fileURLWithPath: $0).standardizedFileURL.resolvingSymlinksInPath().path }
        var projects = try Discovery.scan(knownPaths: saved.map(\.path) + (only.map { [$0] } ?? []))
        if let only { projects = projects.filter { $0.path == only } }
        let result = try store.rememberDiscovered(projects)
        print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
    } catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--self-test-desktop") {
    try DesktopApplications.verify()
} else if let path = cliValue("--icon-project") {
    let asset = ProjectIconResolver.resolve(path)
    var diagnostic: [String: Any] = ["path": path, "found": asset != nil]
    if let asset {
        diagnostic["source"] = asset.source
        if let image = CGImageSourceCreateWithData(asset.data as CFData, nil),
           let bitmap = CGImageSourceCreateImageAtIndex(image, 0, nil) {
            diagnostic["pixels"] = [bitmap.width, bitmap.height]
        }
    }
    let data = try JSONSerialization.data(withJSONObject: diagnostic, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
} else if ["--add-project", "--start-project", "--restart-project", "--stop-project", "--remove-project", "--list-projects", "--select-target"].contains(where: cliArguments.contains) {
    do {
        let store = ProjectStore()
        if let path = cliValue("--add-project") {
            var config = SavedProject(name: cliValue("--name") ?? URL(fileURLWithPath: path).lastPathComponent,
                path: path, command: cliValue("--command") ?? ProjectStore.suggestion(path))
            config.customDevelopmentCommand = cliValue("--command") != nil ? true : nil
            try store.save(config)
            print(config.id)
        } else if let id = cliValue("--select-target") {
            guard var config = try store.load().first(where: { $0.id == id }),
                  let target = ProjectProfiles.profile(config.path).targets.first(where: { $0.id == cliValue("--target") }) else { throw failure("请选择有效运行目标") }
            config.targetID = target.id; config.command = target.command
            config.customDevelopmentCommand = true
            try store.save(config, existingOnly: true); print("Selected")
        } else if cliArguments.contains("--list-projects") {
            let data = try JSONEncoder().encode(store.load())
            print(String(decoding: data, as: UTF8.self))
        } else {
            let id = cliValue("--start-project") ?? cliValue("--restart-project") ?? cliValue("--stop-project") ?? cliValue("--remove-project") ?? ""
            guard var config = try store.load().first(where: { $0.id == id }) else { throw failure("项目不存在") }
            if let targetID = cliValue("--target"), cliArguments.contains("--start-project") || cliArguments.contains("--restart-project") {
                guard let target = ProjectProfiles.profile(config.path).targets.first(where: { $0.id == targetID }) else { throw failure("运行目标不存在") }
                config.targetID = target.id; config.command = target.command
            }
            if cliArguments.contains("--start-project") || cliArguments.contains("--restart-project") {
                if cliValue("--target") == nil { config = ProjectProfiles.profile(config.path).developmentConfiguration(config) }
                if cliArguments.contains("--restart-project"), cliValue("--target") == nil {
                    let observed = try Discovery.scan(knownPaths: [config.path], light: true, onlyPaths: [config.path]).first { $0.path == config.path }
                    try ProjectRunner.restartProject(config, store: store, observed: observed)
                } else if cliArguments.contains("--restart-project") { try ProjectRunner.restart(config, store: store) }
                else { try ProjectRunner.start(config, store: store) }
                print("Started")
                fflush(stdout)
                if cliArguments.contains("--wait") {
                    while ProcessTable.active(store.targetRun(id, ProjectRunner.targetID(config)), table: try ProcessTable.read()) { Thread.sleep(forTimeInterval: 0.1) }
                    Thread.sleep(forTimeInterval: 0.2)
                }
            } else if cliArguments.contains("--stop-project") {
                let outcome: ProjectRunner.StopOutcome
                if let target = cliValue("--target") {
                    outcome = try ProjectRunner.stop(path: config.path, store: store, targetID: target).outcome
                } else {
                    outcome = try ProjectRunner.stopProject(path: config.path, store: store)
                }
                if case .forceStopped(let remaining) = outcome, !remaining.isEmpty { throw failure("尚有项目进程正在停止，请稍后重试") }
                if case .stillRunning = outcome { throw failure("尚未停止，请保存当前工作后重试") }
                print("Stopped")
            } else {
                try store.remove(id)
                print("Removed")
            }
        }
    } catch { fputs("DevBar: \(error.localizedDescription)\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--scan-json") || CommandLine.arguments.contains("--menu-json") || cliValue("--render-panel") != nil {
    do {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let store = ProjectStore()
        let saved = try store.load()
        let scanned = try Discovery.scanWithTable(knownPaths: saved.map(\.path))
        var projects = try store.visible(scanned.projects)
        let table = scanned.table
        let allRuns = store.runsByProjectID(for: Set(saved.map(\.id)))
        for config in saved {
            if let run = (allRuns[config.id] ?? []).first(where: { ProjectRunner.active($0, path: config.path, table: table) }), !projects.contains(where: { $0.path == config.path }) {
                projects.append(Project(path: config.path, name: config.name, listeners: [], processes: [
                    ProjectProcess(pid: run.pid, executable: "zsh", category: .project, label: "启动命令", canStop: true)
                ], entryPoints: [], auxiliaryServices: [], freshness: RuntimeFreshness(state: run.targetID == nil ? .current : .starting, reason: "正在确认运行状态")))
            }
        }
        let savedByPath = Dictionary(uniqueKeysWithValues: saved.map { ($0.path, $0) })
        for index in projects.indices {
            guard let config = savedByPath[projects[index].path] else { continue }
            if let phase = RuntimeFreshnessInspector.inspect(projects[index], persist: false, table: table, saved: saved, runs: allRuns[config.id]) {
                projects[index].freshness = phase
            }
        }
        projects = ProjectIdentity.projects(projects, owners: ProjectIdentity.owners(saved: saved))
        if let output = cliValue("--render-panel") {
            try MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.prohibited)
                let delegate = AppDelegate()
                try withExtendedLifetime(delegate) { try delegate.renderPanel(projects, to: output) }
            }
            exit(0)
        }
        let data: Data
        if CommandLine.arguments.contains("--menu-json") {
            data = try MainActor.assumeIsolated {
                NSApplication.shared.setActivationPolicy(.prohibited)
                let delegate = AppDelegate()
                return try withExtendedLifetime(delegate) { try encoder.encode(delegate.snapshot(projects)) }
            }
        } else {
            data = try encoder.encode(projects)
        }
        print(String(decoding: data, as: UTF8.self))
    } catch {
        fputs("DevBar: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
} else if CommandLine.arguments.contains("--self-test-freshness") {
    RuntimeFreshnessInspector.verify()
} else if CommandLine.arguments.contains("--self-test-native-menu")
    || CommandLine.arguments.contains("--self-test-panel")
    || CommandLine.arguments.contains("--self-test-dismissal") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        AppDelegate().verifyNativeMenu()
        ProjectPanelView.verify(output: cliValue("--preview"))
    }
} else if let path = cliValue("--self-test-added-project"), ProcessInfo.processInfo.environment["DEVBAR_HEADLESS"] == "1",
          ProcessInfo.processInfo.environment["DEVBAR_DATA_DIR"] != nil, let config = ProjectStore.detectedProject(path) {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        AppDelegate().verifyAddedProjectLifecycle(config)
    }
} else if CommandLine.arguments.contains("--self-test-interaction-latency") {
    let store = ProjectStore()
    let saved = try store.load()
    let state = ProjectPresentation.read(saved: saved, store: store, table: try ProcessTable.read())
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let delegate = AppDelegate()
        withExtendedLifetime(delegate) {
            delegate.verifyInteractionLatency(saved: saved, state: state, stopping: cliValue("--stop-fixture"), target: cliValue("--target"))
        }
    }
} else if CommandLine.arguments.contains("--self-test-menu-refresh") {
    MainActor.assumeIsolated {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let delegate = AppDelegate()
        withExtendedLifetime(delegate) { delegate.verifyMenuRefresh() }
    }
} else if CommandLine.arguments.contains("--self-test") {
    EntryPointSelector.verify()
    ProjectRunner.verifyObservedControls()
    let embedded = "workerd serve --socket-addr=entry=127.0.0.1:0 --control-fd=3"
    precondition(Discovery.orphanedEmbeddedRuntime(executable: "/project/node_modules/workerd", command: embedded, parent: 1))
    precondition(!Discovery.orphanedEmbeddedRuntime(executable: "workerd", command: embedded, parent: 42))
    precondition(!Discovery.orphanedEmbeddedRuntime(executable: "workerd", command: "workerd --socket-addr=entry=127.0.0.1:8787 --control-fd=3", parent: 1))
    let listeners = Discovery.parseListeners("p101\ncnode\nf5\nn[::1]:5173\nf6\nn127.0.0.1:5173\np102\ncpython\nn*:8000\n")
    precondition(listeners.count == 2, "IPv4/IPv6 listeners must deduplicate")
    precondition(listeners[0].port == 5173 && listeners[1].pid == 102)
    precondition(Discovery.parseListeners("p0\nn*:bad\n").isEmpty)
    precondition(Discovery.parseDirectories("p101\nfcwd\nn/a path/project\n")[101] == "/a path/project")
    precondition(Discovery.projectRoot("/Applications/Example.app/Contents") == nil)
    for folder in ["Documents", "Desktop", "Downloads", "Library/Mobile Documents", "Library/CloudStorage"] {
        precondition(Discovery.projectRoot(NSHomeDirectory() + "/" + folder + "/unselected-project") == nil)
    }
    // A bundle outside /Applications is still an artifact. Bundled manifests
    // must not create Contents/Resources projects; source ancestors remain valid.
    let detectionFixture = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("DevBarBundleDetection-" + UUID().uuidString)
    do {
        defer { try? FileManager.default.removeItem(at: detectionFixture) }
        let fm = FileManager.default
        let contents = detectionFixture.appendingPathComponent("Applications/QuiX Dev.app/Contents")
        try fm.createDirectory(at: contents.appendingPathComponent("Resources/app"), withIntermediateDirectories: true)
        try Data("<plist><dict/></plist>".utf8).write(to: contents.appendingPathComponent("Info.plist"))
        try Data("{}".utf8).write(to: contents.appendingPathComponent("Resources/app/package.json"))
        precondition(Discovery.projectRoot(contents.path) == nil)
        precondition(Discovery.projectRoot(contents.appendingPathComponent("Resources/app").path) == nil)
        let alias = detectionFixture.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: contents)
        precondition(Discovery.projectRoot(alias.path) == nil)
        precondition(ProjectProfiles.isApplicationBundlePath(alias.path))
        let source = detectionFixture.appendingPathComponent("Source")
        let built = source.appendingPathComponent("out/Example.APP/Contents")
        try fm.createDirectory(at: built, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: source.appendingPathComponent("package.json"))
        try Data("<plist><dict/></plist>".utf8).write(to: built.appendingPathComponent("Info.plist"))
        precondition(Discovery.projectRoot(built.path) == source.path)
        let normalContents = source.appendingPathComponent("Contents")
        try fm.createDirectory(at: normalContents, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: normalContents.appendingPathComponent("package.json"))
        precondition(Discovery.projectRoot(normalContents.path) == normalContents.path)
    } catch { fatalError("Bundle detection fixture failed: \(error)") }
    precondition(Discovery.projectRoot(NSHomeDirectory() + "/Library/Application Support/tool") == nil)
    precondition(Discovery.projectRoot("node") == nil, "Relative process titles must not resolve against DevBar's directory")
    precondition(Discovery.projectRoot("/opt/homebrew/bin/postgres") == nil)
    precondition(Discovery.projectRoot("/var/folders/example/T/runtime") == nil)
    precondition(Discovery.classify("node /tmp/agentation-mcp/index.js", executable: "node").0 == .tool)
    precondition(Discovery.classify("node /project/node_modules/tsx/dist/cli.mjs /project/server/mcp.ts", executable: "node").0 == .tool)
    precondition(Discovery.classify("node --require /project/preflight.cjs --import file:///project/loader.mjs /project/server/mcp.ts", executable: "node").0 == .tool)
    precondition(Discovery.classify("node /project/mcp-dashboard/server.js", executable: "node").0 == .project)
    precondition(Discovery.classify("node /project/server/mcp.ts.backup.js", executable: "node").0 == .project)
    precondition(Discovery.classify("python3 /project/tools/mcp_server.py", executable: "/usr/bin/python3").0 == .tool)
    precondition(Discovery.classify("deno run /project/mcp-server.ts", executable: "deno").0 == .tool)
    precondition(Discovery.classify("python3 /project/server_mcp.py", executable: "python3").0 == .tool)
    precondition(Discovery.classify("python3 /project/mcp_client.py", executable: "python3").0 == .project)
    for name in ["rust-analyzer", "sourcekit-lsp", "gopls", "clangd", "basedpyright-langserver"] {
        precondition(Discovery.classify("/project/bin/" + name, executable: "/project/bin/" + name).0 == .tool)
    }
    precondition(Discovery.classify("/project/Electron --type=gpu-process", executable: "/project/Electron").0 == .helper)
    precondition(Discovery.classify("/project/Electron .", executable: "/project/Electron").0 == .project)
    precondition(Discovery.classify("/project/Electron Helper (Renderer) --type=renderer", executable: "/project/Electron Helper (Renderer)").0 == .helper)
    precondition(Discovery.classify("/project/chrome_crashpad_handler --monitor-self", executable: "/project/chrome_crashpad_handler").0 == .helper)
    precondition(Discovery.classify("zsh -c 'node agentation-mcp'", executable: "/bin/zsh").0 == .project)
    precondition(Discovery.classify("node /Users/test/Documents/Codex/app/server.js", executable: "node").0 == .project)
    precondition(Discovery.classify("node /app/node_modules/.bin/vite", executable: "node").1 == "Vite")
    precondition(Discovery.classify("node /Users/test/nextgen/server.js", executable: "node").1 == "node")
    precondition(Discovery.classify("node /Users/test/vite-notes/server.js", executable: "node").1 == "node")
    precondition(Discovery.classify("node /Users/test/wrangler-app/api.js", executable: "node").1 == "node")
    let agent = "/Applications/WorkBuddy.app/Contents/MacOS/Electron /Applications/WorkBuddy.app/Contents/Resources/app.asar.unpacked/cli/bin/codebuddy --serve --system-prompt build with vite --port 5111"
    precondition(Discovery.classify(agent, executable: "/Applications/WorkBuddy.app/Contents/MacOS/Electron").0 == .tool)
    precondition(Discovery.classify("node /app/server.js --system-prompt vite --port 5111", executable: "node").1 == "node")
    precondition(Discovery.classify("node node_modules/@deepseek-ai/dsh/lib/bin.js --serve", executable: "node").0 == .tool)
    precondition(Discovery.classify("dsh --serve", executable: "/usr/local/bin/dsh").0 == .tool)
    precondition(Discovery.classify("node /app/dsh-client-lab/server.js", executable: "node").0 == .project)
    precondition(!Discovery.launchText(agent).contains("vite"))
    precondition(EntryPointSelector.declaredPorts(Discovery.launchText(agent)).isEmpty)
    precondition(Discovery.classify("bun /global/@oh-my-pi/pi-coding-agent/dist/cli.js __omp_worker_js_eval_process", executable: "bun").0 == .tool)
    print("Discovery parser and exclusion checks passed")
} else if cliArguments.count > 1 && !cliArguments.dropFirst().allSatisfy({ $0.hasPrefix("-psn_") }) {
    let output = try SyncRouter.encode(SyncReport(state: "setupRequired", reason: "未知命令或参数；请使用 devbar --help"), state: "setupRequired")
    print(output.0); exit(output.1)
} else {
    MainActor.assumeIsolated {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
