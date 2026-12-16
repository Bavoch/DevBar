import Foundation
import Darwin

struct Listener: Hashable, Codable {
    let pid: Int
    let port: Int
    let process: String
    var scheme = "http"
    var path: String? = nil
    var runToken: String? = nil
    var url: String { "\(scheme)://localhost:\(port)" + (path ?? "") }
}

struct Project: Codable {
    let path: String
    let name: String
    let listeners: [Listener]
    let processes: [ProjectProcess]
    let entryPoints: [Listener]
    let auxiliaryServices: [Listener]
    var portDetails: [PortAssessment] = []
    var desktop: DesktopTarget? = nil
    var freshness: RuntimeFreshness? = nil
    var controlProcesses: [LiveProcess] = []
    var session: TargetSession? = nil
    var isRunning: Bool {
        if freshness?.state == .failed { return !controlProcesses.isEmpty || hasReadyEndpoint || desktop?.pid != nil || session != nil }
        if freshness?.state == .starting { return hasReadyEndpoint || desktop?.pid != nil || session != nil }
        return true
    }
    var hasReadyEndpoint: Bool { !entryPoints.isEmpty || portDetails.contains { [.api, .service].contains($0.role) } }
    var primaryService: PortAssessment? {
        portDetails.first { $0.role == .api } ?? portDetails.first { $0.role == .service } ?? portDetails.first { $0.role == .unknown }
    }
    /// Display the evidence for the activity that actually exists, not a detected but stopped target.
    var activityDetail: String {
        if let session { return session.kind == .browserExtension ? "插件测试会话" : session.kind == .ios ? "iOS 模拟器" : "原生应用" }
        if desktop?.pid != nil { return "桌面应用" }
        if let entry = entryPoints.first { return "localhost:\(entry.port)" + (entryPoints.count > 1 ? " · \(entryPoints.count) 个入口" : "") }
        if let service = primaryService { return "\(service.role.label) · :\(service.listener.port)" }
        return "本地进程"
    }
}

enum ProcessCategory: String, Codable { case project, tool, helper }

struct ProjectProcess: Codable {
    let pid: Int
    let executable: String
    let category: ProcessCategory
    let label: String
    var canStop = false
    var identity: LiveProcess? = nil
    var name: String { URL(fileURLWithPath: executable).lastPathComponent }
}

enum Discovery {
    static let runtimeServices: Set<String> = ["Vite", "Next.js", "Astro", "Wrangler", "Workers", "HTTP 服务", "Uvicorn", "Gunicorn", "Flask", "Go"]

    private static let launchTextRegex = try! NSRegularExpression(pattern: #"\s(?:--(?:system-prompt|append-system-prompt|prompt|mcp-config|settings|tools|allowedTools|message|input)|-[ce])(?:=|\s)"#)
    private static let scriptSuffixRegex = try! NSRegularExpression(pattern: #"^[^\n]*?\.(?:py|js|mjs|cjs|ts|tsx|rb|php|jar|swift|go)(?=[\s"']|$)"#)
    private static let venvBinRegex = try! NSRegularExpression(pattern: #"^/[^\n]*?/\.venv/bin/[^\s"']+"#)
    private static let electronHelperRegex = try! NSRegularExpression(pattern: #"(?:^|\s)--type=(?:renderer|gpu-process|utility|zygote)(?=\s|$)"#)
    private static let mcpScriptRegex = try! NSRegularExpression(pattern: #"(?:^|[\s/])(?:mcp|mcp[-_]server|server[-_]mcp)\.(?:[cm]?js|[cm]?ts|py)(?=[\s\"']|$)"#)
    private static let packageLauncherRegex = try! NSRegularExpression(pattern: #"(?:^|[\s/])(?:npm(?:-cli\.js)?|pnpm(?:\.[cm]?js)?|yarn(?:\.[cm]?js)?)\s+(?:run\s+)?(?:dev|start|serve|watch)(?:[:\s]|$)"#)
    private static let serviceRegexes: [(NSRegularExpression, String)] = [
        (#"(?:^|[\s/])vite(?:\.[cm]?js)?(?=[\s\"']|$)"#, "Vite"),
        (#"(?:^|[\s/])next(?:\.[cm]?js)?(?=[\s\"']|$)"#, "Next.js"),
        (#"(?:^|[\s/])astro(?:\.[cm]?js)?(?=[\s\"']|$)"#, "Astro"),
        (#"(?:^|[\s/])wrangler(?:\.[cm]?js)?(?=[\s\"']|$)"#, "Wrangler"),
        (#"(?:^|[\s/])workerd(?=[\s\"']|$)"#, "Workers"),
        (#"(?:^|\s)http\.server(?=\s|$)"#, "HTTP 服务"),
        (#"(?:^|[\s/])uvicorn(?=\s|$)"#, "Uvicorn"),
        (#"(?:^|[\s/])gunicorn(?=\s|$)"#, "Gunicorn"),
        (#"(?:^|[\s/])flask(?:\s+run|\s+--app)"#, "Flask"),
        (#"(?:^|[\s/])go\s+run\b"#, "Go"),
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    private static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func firstRange(_ regex: NSRegularExpression, in text: Substring) -> Range<Substring.Index>? {
        let nsRange = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: String(text), range: NSRange(location: 0, length: nsRange.length)) else { return nil }
        let start = text.utf16.index(text.utf16.startIndex, offsetBy: match.range.location)
        let end = text.utf16.index(start, offsetBy: match.range.length)
        return start..<end
    }

    /// A reparented, control-fd-only embedded worker is not evidence that its host application is running.
    static func orphanedEmbeddedRuntime(executable: String, command: String, parent: Int) -> Bool {
        URL(fileURLWithPath: executable).lastPathComponent.lowercased() == "workerd"
            && parent == 1 && command.contains("--control-fd") && command.contains("--socket-addr")
            && EntryPointSelector.workerPorts(command).isEmpty
    }

    static func launchText(_ command: String) -> String {
        // Agent prompts/configuration are data, never evidence of a running server.
        guard let match = launchTextRegex.firstMatch(in: command, range: NSRange(command.startIndex..., in: command)),
              let range = Range(match.range, in: command) else { return command }
        return String(command[..<range.lowerBound])
    }

    static func scriptPaths(_ command: String, cwd: String) -> [String] {
        let command = String(command.prefix(32_768))
        var candidates: [String] = []
        for index in command.indices where command[index] == "/" {
            guard index == command.startIndex || command[command.index(before: index)].isWhitespace || ["\"", "'"].contains(command[command.index(before: index)]) else { continue }
            let slice = command[index...]
            if let range = firstRange(scriptSuffixRegex, in: slice) { candidates.append(String(slice[range])) }
            if let range = firstRange(venvBinRegex, in: slice) { candidates.append(String(slice[range])) }
            if candidates.count >= 32 { break }
        }
        candidates += (ProjectProfiles.shellWords(command) ?? []).filter { value in
            ["py", "js", "mjs", "cjs", "ts", "tsx", "rb", "php", "jar", "swift", "go"].contains(URL(fileURLWithPath: value).pathExtension)
        }
        var seen = Set<String>()
        return candidates.compactMap { value in
            let file = URL(fileURLWithPath: value, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL.resolvingSymlinksInPath()
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  seen.insert(file.path).inserted else { return nil }
            return file.path
        }
    }

    static func ownsScript(_ command: String, root: String, cwd: String) -> Bool {
        let extensions = [".py", ".js", ".mjs", ".cjs", ".ts", ".tsx", ".rb", ".php", ".jar", ".swift"]
        let pattern = NSRegularExpression.escapedPattern(for: root + "/") + #"[^\n]*?\.(?:py|js|mjs|cjs|ts|tsx|rb|php|jar|swift)(?=[\s"']|$)"#
        if let range = command.range(of: pattern, options: .regularExpression) {
            let candidate = URL(fileURLWithPath: String(command[range])).resolvingSymlinksInPath()
            if candidate.path.hasPrefix(root + "/"), FileManager.default.fileExists(atPath: candidate.path) { return true }
        }
        for token in command.split(whereSeparator: { $0.isWhitespace }) {
            let value = String(token).trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            guard extensions.contains(where: value.hasSuffix) else { continue }
            let file = URL(fileURLWithPath: value, relativeTo: URL(fileURLWithPath: cwd, isDirectory: true)).standardizedFileURL.resolvingSymlinksInPath()
            if file.path.hasPrefix(root + "/"), FileManager.default.fileExists(atPath: file.path) { return true }
        }
        return false
    }

    // Command lines are inspected in memory; only a short label and category leave the scanner.
    static func classify(_ command: String, executable: String) -> (ProcessCategory, String) {
        let text = launchText(command).lowercased()
        let name = URL(fileURLWithPath: executable).lastPathComponent
        let runtime = name.lowercased()
        let languageServers: Set<String> = ["rust-analyzer", "typescript-language-server", "pyright", "pyright-langserver",
                                            "basedpyright-langserver", "pylance", "jdtls", "sourcekit-lsp", "gopls", "clangd", "vscode-json-languageserver"]
        if languageServers.contains(runtime) { return (.tool, "语言服务") }
        if runtime.contains("crashpad_handler") || runtime.hasPrefix("electron helper")
            || executable.contains("/Electron Framework.framework/Helpers/") {
            return (.helper, "应用辅助进程")
        }
        if runtime == "electron", matches(electronHelperRegex, in: text) {
            return (.helper, "应用辅助进程")
        }
        if ["codex", "kilo"].contains(runtime) { return (.tool, runtime == "codex" ? "Codex" : "Kilo") }
        let agents = [("/cli/bin/codebuddy", "WorkBuddy"), ("/bin/codebuddy", "WorkBuddy"),
                      ("@oh-my-pi/pi-coding-agent/", "OMP"), ("/.bun/bin/omp", "OMP"),
                      ("@anthropic-ai/claude-code/", "Claude"), ("@deepseek-ai/dsh/", "DSH")]
        if ["codebuddy", "claude", "omp", "dsh"].contains(runtime) { return (.tool, runtime == "dsh" ? "DSH" : runtime == "omp" ? "OMP" : runtime == "claude" ? "Claude" : "WorkBuddy") }
        for (marker, label) in agents where text.contains(marker) { return (.tool, label) }
        let tools = [("agentation-mcp", "Agentation"), ("blender-mcp", "Blender MCP"),
                     ("chrome-devtools-mcp", "DevTools MCP"), ("playwright-mcp", "Playwright MCP"),
                     ("@playwright/mcp", "Playwright MCP"), ("cua-repl", "浏览器自动化"),
                     ("/cua_node/", "浏览器自动化"), ("@modelcontextprotocol/", "MCP 工具"),
                     ("/mcp-server", "MCP 工具"), ("typescript-language-server", "语言服务"),
                     ("/tsserver.js", "语言服务"), ("/pyright", "语言服务"), ("/pylance", "语言服务"),
                     ("/jdtls", "语言服务"), ("/rust-analyzer", "语言服务")]
        let canBeTool = ["node", "bun", "bun.exe", "deno", "python", "python3", "uv", "uvx", "npx", "npm", "pnpm", "yarn", "electron"].contains(runtime)
            || runtime.hasPrefix("python3.") || runtime.contains("mcp") || executable.contains("/cua_node/")
        if canBeTool {
            for (marker, label) in tools where text.contains(marker) { return (.tool, label) }
            // Repository-local MCP entry points are tools too. Their working
            // directory and source path must not make a closed app look alive
            // or make its AI integrations eligible for the Stop action.
            if matches(mcpScriptRegex, in: text) {
                return (.tool, "MCP 工具")
            }
        }
        if runtime.contains("esbuild") { return (.helper, "构建工具") }
        for (regex, label) in serviceRegexes where matches(regex, in: text) {
            return (.project, label)
        }
        return (.project, name)
    }

    static func run(_ executable: String, _ arguments: [String]) throws -> String {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: executable)
        task.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        task.environment = environment
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        try task.run()
        let timeout = DispatchWorkItem { if task.isRunning { task.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 8, execute: timeout)
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        timeout.cancel()
        guard task.terminationStatus == 0 || task.terminationStatus == 1 else {
            throw NSError(domain: "DevBar", code: Int(task.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "进程扫描失败"])
        }
        return String(decoding: data, as: UTF8.self)
    }

    static func parseListeners(_ text: String) -> [Listener] {
        var pid = 0
        var name = ""
        var result = Set<Listener>()
        for line in text.split(separator: "\n") {
            let value = String(line.dropFirst())
            switch line.first {
            case "p": pid = Int(value) ?? 0
            case "c": name = value
            case "n":
                if let tail = value.split(separator: ":").last, let port = Int(tail), pid > 0 {
                    result.insert(Listener(pid: pid, port: port, process: name))
                }
            default: break
            }
        }
        return result.sorted { ($0.pid, $0.port) < ($1.pid, $1.port) }
    }

    static func parseDirectories(_ text: String) -> [Int: String] {
        var pid = 0
        var result: [Int: String] = [:]
        for line in text.split(separator: "\n") {
            if line.first == "p" { pid = Int(line.dropFirst()) ?? 0 }
            if line.first == "n", pid > 0 { result[pid] = String(line.dropFirst()) }
        }
        return result
    }

    static func projectRoot(_ path: String) -> String? {
        guard path.hasPrefix("/") else { return nil }
        guard !ProjectProfiles.requiresExplicitDirectorySelection(path) else { return nil }
        if let range = path.range(of: "/DerivedData/") {
            let prefix = String(path[..<range.upperBound])
            let tail = path[range.upperBound...].split(separator: "/").first.map(String.init) ?? ""
            let info = URL(fileURLWithPath: prefix + tail).appendingPathComponent("info.plist")
            if let data = ProjectProfiles.data(info),
               let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let workspace = plist["WorkspacePath"] as? String {
                return URL(fileURLWithPath: workspace).deletingLastPathComponent().path
            }
        }
        var path = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        for component in ["/.build/", "/node_modules/", "/.venv/", "/target/", "/build/"] {
            if let range = path.range(of: component) { path = String(path[..<range.lowerBound]) }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let systemLocations = ["/opt/", "/usr/", "/var/", "/private/var/", "/tmp/", "/private/tmp/"]
        guard !systemLocations.contains(where: { path.hasPrefix($0) }) else { return nil }
        guard !path.contains("/Library/"),
              !path.hasPrefix("/Applications/"), !path.hasPrefix("/System/"),
              !path.contains("/."), path != "/" else { return nil }
        let markers = ["package.json", "Package.swift", "Cargo.toml", "pyproject.toml", "go.mod", "Gemfile", ".git", "requirements.txt", "manage.py", "wrangler.toml", "wrangler.jsonc", "manifest.json", "project.yml", "pubspec.yaml", "Info.plist", "index.html"]
        var directory = URL(fileURLWithPath: path).standardizedFileURL
        for _ in 0..<16 {
            if directory.path == home || directory.path == "/" { break }
            // Dependencies can carry their own manifests; retain the owning project.
            if !ProjectProfiles.isApplicationBundlePath(directory.path),
               !directory.path.contains("/node_modules"), !directory.path.contains("/.venv"),
               markers.contains(where: { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }) {
                if directory.lastPathComponent == "src-tauri" {
                    let parent = directory.deletingLastPathComponent()
                    if FileManager.default.fileExists(atPath: parent.appendingPathComponent("package.json").path) { return parent.path }
                }
                return directory.path
            }
            directory.deleteLastPathComponent()
        }
        return nil
    }

    static func scan(knownPaths: [String] = [], light: Bool = false, onlyPaths: [String]? = nil) throws -> [Project] {
        try scanWithTable(knownPaths: knownPaths, light: light, onlyPaths: onlyPaths).projects
    }

    private struct ManagedEndpoint {
        let projectPath: String
        let runToken: String
        let previewPath: String?
    }

    /// A bundled driver or workspace launcher may live outside the site it serves.
    /// Bind the socket to the same verified command identity used for Stop.
    private static func managedEndpoints(_ listeners: [Listener], saved: [SavedProject],
                                         store: ProjectStore, table: [Int: LiveProcess]) -> [Int: ManagedEndpoint] {
        let records = store.runsByProjectID(for: Set(saved.map(\.id)))
        var roots: [Int: ManagedEndpoint] = [:]
        for config in saved {
            for run in records[config.id] ?? [] {
                guard let child = ProjectRunner.retainedChild(path: config.path, run: run, table: table) else { continue }
                let target = ProjectProfiles.profile(config.path).targets.first { $0.id == run.targetID }
                roots[child.pid] = ManagedEndpoint(projectPath: config.path, runToken: run.token, previewPath: target?.previewPath)
            }
        }
        guard !roots.isEmpty else { return [:] }
        var owners: [Int: ManagedEndpoint] = [:]
        for listener in listeners {
            var pid = listener.pid
            for _ in 0..<64 {
                guard pid > 1, let process = table[pid], process.uid == Int(getuid()) else { break }
                if let root = roots[pid] {
                    owners[listener.pid] = root
                    break
                }
                guard process.parent != pid else { break }
                pid = process.parent
            }
        }
        return owners
    }

    /// `light` skips HTTP probing and entry-point classification. Callers that
    /// only need process identity, `canStop`, desktop and session targets (e.g.
    /// stopping a project) use this to avoid the ~2s port-probe cost of a full
    /// scan, so the stop button responds quickly.
    static func scanWithTable(knownPaths: [String] = [], light: Bool = false, onlyPaths: [String]? = nil) throws -> (projects: [Project], table: [Int: LiveProcess]) {
        let scope = onlyPaths.map { Set($0.map { ProjectSync.canonical($0) }) }
        let knownPaths = (scope.map { $0.sorted() } ?? knownPaths).filter { !ProjectProfiles.isApplicationBundlePath($0) }
        let sortedKnownPaths = knownPaths.sorted { $0.count > $1.count }
        let raw = try run("/usr/sbin/lsof", ["-nP", "-a", "-u", NSUserName(), "-iTCP", "-sTCP:LISTEN", "-Fpcn"])
        let listeners = parseListeners(raw)
        let liveTable = try ProcessTable.read()
        let store = ProjectStore()
        let saved = ((try? store.load()) ?? []).filter { scope?.contains($0.path) ?? true }
        let savedSelections = Dictionary(uniqueKeysWithValues: saved.map { ($0.path, $0) })
        let owners = managedEndpoints(listeners, saved: saved, store: store, table: liveTable)
        let rawCommands = try run("/bin/ps", ["-ww", "-U", NSUserName(), "-o", "pid=,args="])
        var commands: [Int: String] = [:]
        for line in rawCommands.split(separator: "\n") {
            let fields = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            if fields.count == 2, let pid = Int(fields[0]) { commands[pid] = launchText(String(fields[1])) }
        }
        var parents: [Int: Int] = [:]
        var executables: [Int: String] = [:]
        var categories: [Int: ProcessCategory] = [:]
        var labels: [Int: String] = [:]
        parents.reserveCapacity(liveTable.count)
        executables.reserveCapacity(liveTable.count)
        for (pid, live) in liveTable {
            parents[pid] = live.parent
            executables[pid] = live.executable
            let command = commands[pid] ?? live.executable
            var (category, label) = classify(command, executable: live.executable)
            if orphanedEmbeddedRuntime(executable: live.executable, command: command, parent: live.parent) {
                category = .helper; label = "孤立的内部运行时"
            }
            categories[pid] = category
            labels[pid] = label
        }
        // Tool subprocesses inherit their owner's role; runtime launchers with only tools
        // underneath must not keep an otherwise stopped project in the running list.
        let children = Dictionary(grouping: parents.keys, by: { parents[$0] ?? 0 })
        for _ in 0..<32 {
            var changed = false
            for pid in parents.keys where categories[pid] != .tool {
                if let parent = parents[pid], categories[parent] == .tool,
                   !["Codex", "Kilo", "WorkBuddy", "OMP", "Claude", "DSH"].contains(labels[parent] ?? ""),
                   !runtimeServices.contains(labels[pid] ?? "") {
                    categories[pid] = .tool; labels[pid] = labels[parent]; changed = true
                }
            }
            for (pid, childIDs) in children where categories[pid] == .project {
                let name = URL(fileURLWithPath: executables[pid] ?? "").lastPathComponent.lowercased()
                if ["node", "bun", "bun.exe", "npm", "npx", "uv", "uvx"].contains(name),
                   !childIDs.isEmpty, childIDs.allSatisfy({ categories[$0] == .tool }) {
                    categories[pid] = .tool; labels[pid] = "工具启动器"; changed = true
                }
            }
            if !changed { break }
        }
        var processes: [ProjectProcess] = []
        let runtimeNames: Set<String> = ["node", "bun", "bun.exe", "deno", "python", "python3", "ruby", "php", "java", "dotnet", "go", "swift"]
        let listeningPids = Set(listeners.map(\.pid))
        let ownPID = Int(ProcessInfo.processInfo.processIdentifier)
        let ownExecutable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        var rootCache: [String: String] = [:]
        var noRoot = Set<String>()
        func resolve(_ path: String) -> String? {
            if let root = rootCache[path] { return root }
            if noRoot.contains(path) { return nil }
            if let root = sortedKnownPaths.first(where: { path == $0 || path.hasPrefix($0 + "/") }) ?? (scope == nil ? projectRoot(path) : nil) {
                rootCache[path] = root; return root
            }
            noRoot.insert(path)
            return nil
        }
        for (pid, live) in liveTable where pid != ownPID {
            let executable = live.executable
            if URL(fileURLWithPath: executable).standardizedFileURL == ownExecutable { continue }
            let name = URL(fileURLWithPath: executable).lastPathComponent.lowercased()
            if name == "devbar" { continue }
            let sourceBinary = resolve(executable) != nil
            if listeningPids.contains(pid) || runtimeNames.contains(name) || name.hasPrefix("python3.") || sourceBinary {
                processes.append(ProjectProcess(pid: pid, executable: executable,
                    category: categories[pid] ?? .project, label: labels[pid] ?? name))
            }
        }
        let pids = processes.map { String($0.pid) }.joined(separator: ",")
        let directories = processes.isEmpty ? [:] : parseDirectories(try run("/usr/sbin/lsof", ["-a", "-p", pids, "-d", "cwd", "-Fn"]))
        var grouped: [String: [ProjectProcess]] = [:]
        var strongProcesses = Set<Int>()
        for var process in processes {
            let cwd = directories[process.pid] ?? "/"
            let scripts = scriptPaths(commands[process.pid] ?? "", cwd: cwd)
            let sourceRoot = scripts.compactMap { source -> String? in
                sortedKnownPaths.first(where: { source.hasPrefix($0 + "/") })
                    ?? projectRoot(URL(fileURLWithPath: source).deletingLastPathComponent().path)
            }.first
            let usesWorkingDirectory = runtimeServices.subtracting(["Go"]).contains(process.label)
            let root: String
            if let owner = owners[process.pid] {
                root = owner.projectPath
            } else if let sourceRoot, !usesWorkingDirectory {
                guard scope?.contains(sourceRoot) ?? true else { continue }
                root = sourceRoot
            } else {
                guard let value = resolve(process.executable) ?? directories[process.pid].flatMap(resolve)
                    ?? sourceRoot.flatMap({ scope?.contains($0) ?? true ? $0 : nil }) else { continue }
                root = value
            }
            let sourceExecutable = URL(fileURLWithPath: process.executable).resolvingSymlinksInPath().path.hasPrefix(root + "/")
                && (!process.executable.contains("/node_modules/") || process.executable.contains(".app/Contents/MacOS/"))
            let scriptCommand = scripts.contains(where: { $0.hasPrefix(root + "/") }) || ownsScript(commands[process.pid] ?? "", root: root, cwd: directories[process.pid] ?? root)
            let knownService = runtimeServices.contains(process.label)
            let strong = owners[process.pid] != nil || sourceExecutable || scriptCommand || knownService && process.label != "HTTP 服务"
            process.canStop = process.category == .project && (knownService || strong)
            if process.canStop && strong { strongProcesses.insert(process.pid) }
            grouped[root, default: []].append(process)
        }
        var sessions: [String: TargetSession] = [:]
        for (pid, command) in commands {
            let executable = executables[pid] ?? ""
            let name = URL(fileURLWithPath: executable).lastPathComponent
            guard ["Chromium", "Google Chrome for Testing"].contains(name), let live = liveTable[pid] else { continue }
            for directory in TargetRuntime.loadedExtensions(command, withinPaths: knownPaths) {
                if let scope, !scope.contains(where: { directory == $0 || directory.hasPrefix($0 + "/") }) { continue }
                let root = sortedKnownPaths.first { directory == $0 || directory.hasPrefix($0 + "/") } ?? projectRoot(directory) ?? directory
                guard knownPaths.contains(root) || projectRoot(directory) == root else { continue }
                sessions[root] = TargetSession(path: root, targetID: "extension", kind: .browserExtension, pid: pid, signature: live.signature, executable: executable, canStop: false)
            }
        }
        for path in Set(TargetRuntime.paths()).union(knownPaths) {
            if let scope, !scope.contains(path) { continue }
            if let session = TargetRuntime.session(path, table: liveTable) {
                sessions[path] = session
            }
        }
        for session in SimulatorDiscovery.sessions(known: knownPaths, table: liveTable, excluding: Set(sessions.values.map(\.pid))) where sessions[session.path] == nil && (scope?.contains(session.path) ?? true) {
            sessions[session.path] = session
        }
        for (path, session) in sessions {
            for key in Array(grouped.keys) { grouped[key] = grouped[key]?.filter { $0.pid != session.pid } }
            grouped[path, default: []].append(ProjectProcess(pid: session.pid, executable: session.executable, category: .project,
                label: session.kind == .browserExtension ? "插件会话" : "目标应用", canStop: session.canStop == true))
        }
        let applications = DesktopApplications.candidates()
        let selections = savedSelections.filter { $0.value.targetID != nil }
        var desktopTargets: [String: DesktopTarget] = [:]
        for path in Set(grouped.keys).union(knownPaths) {
            if sessions[path] != nil { continue }
            if !knownPaths.contains(path) {
                let ids = Set((grouped[path] ?? []).map(\.pid))
                if let app = applications.first(where: { ids.contains($0.pid) }) {
                    desktopTargets[path] = DesktopTarget(runtime: "应用", pid: app.pid, executable: app.executable,
                        launchedAt: app.launchedAt, bundlePath: app.bundlePath, identifier: app.identifier)
                }
                continue
            }
            if let config = selections[path], let target = ProjectProfiles.selected(config), target.kind != .desktop { continue }
            let desktop = DesktopApplications.resolve(path: path, processes: grouped[path] ?? [], commands: commands,
                directories: directories, candidates: applications)
            desktopTargets[path] = desktop
            if let desktop, let pid = desktop.pid, let executable = desktop.executable,
               !(grouped[path] ?? []).contains(where: { $0.pid == pid }) {
                grouped[path, default: []].append(ProjectProcess(pid: pid, executable: executable,
                    category: .project, label: "桌面应用", canStop: true))
            }
        }
        let sockets = Dictionary(grouping: listeners, by: \.pid)
        var endpointsByPath: [String: [Listener]] = [:]
        var candidates: [Listener] = []
        for (path, entries) in grouped {
            guard entries.contains(where: \.canStop) || sessions[path] != nil else { continue }
            let observedPreview = savedSelections[path].flatMap { config in
                ProjectProfiles.selected(config).flatMap { $0.command == config.command ? $0.previewPath : nil }
            }
            let endpoints = entries.flatMap { sockets[$0.pid] ?? [] }.map { socket in
                var endpoint = socket
                if let owner = owners[socket.pid] {
                    endpoint.path = owner.previewPath
                    endpoint.runToken = owner.runToken
                } else {
                    endpoint.path = observedPreview
                }
                return endpoint
            }.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
            endpointsByPath[path] = endpoints
            if !light {
                _ = EntryPointSelector.assess(listeners: endpoints, processes: entries,
                    commands: commands, parents: parents, probe: { listener in
                        candidates.append(listener)
                        return HTTPObservation(kind: .unknown)
                    })
            }
        }
        LocalWebProbe.prefetch(candidates)
        let projects = grouped.compactMap { path, entries -> Project? in
            guard !ProjectProfiles.isApplicationBundlePath(path), let projectListeners = endpointsByPath[path] else { return nil }
            let details: [PortAssessment]
            if light {
                // Stop only needs process identity/canStop/desktop/session; skip
                // HTTP probing and webpage classification entirely.
                details = []
            } else {
                details = EntryPointSelector.assess(listeners: projectListeners, processes: entries, commands: commands, parents: parents)
            }
            let entryPoints = details.filter { $0.role == .webpage }.map(\.listener)
            let entrySet = Set(entryPoints.map(\.port))
            var desktop = desktopTargets[path]
            if desktop?.pid == nil, !entryPoints.isEmpty,
               let config = savedSelections[path],
               let target = ProjectProfiles.selected(config), target.command == config.command,
               [.web, .staticWeb].contains(target.kind) { desktop = nil }
            let eligible = entries.filter { $0.canStop && $0.category == .project }
            let strong = eligible.filter { strongProcesses.contains($0.pid) || $0.pid == desktop?.pid || $0.pid == sessions[path]?.pid }
            var controlled = Set((strong.isEmpty ? eligible : strong).map(\.pid))
            // Include runtime launchers, never a terminal, IDE or AI parent.
            for seed in Array(controlled) {
                var pid = liveTable[seed]?.parent ?? 0
                for _ in 0..<16 {
                    guard let parent = liveTable[pid], categories[pid] == .project else { break }
                    let name = URL(fileURLWithPath: parent.executable).lastPathComponent.lowercased()
                    guard ["node", "bun", "npm", "npx", "pnpm", "yarn", "uv", "uvicorn", "nodemon", "cargo", "go", "swift"].contains(name)
                        || ["npm ", "pnpm ", "yarn "].contains(where: { name.hasPrefix($0) }) else { break }
                    let command = commands[pid] ?? ""
                    let ownsEntry = ownsScript(command, root: path, cwd: directories[pid] ?? path)
                    let knownLauncher = runtimeServices.subtracting(["HTTP 服务"]).contains(labels[pid] ?? "")
                    let packageLauncher = matches(packageLauncherRegex, in: command)
                    guard ownsEntry || knownLauncher || packageLauncher else { break }
                    controlled.insert(pid)
                    pid = parent.parent
                }
            }
            for _ in 0..<32 {
                let children = liveTable.values.filter { controlled.contains($0.parent) && categories[$0.pid] != .tool }
                let count = controlled.count
                controlled.formUnion(children.map(\.pid))
                if count == controlled.count { break }
            }
            let identities = controlled.compactMap { liveTable[$0] }.filter {
                $0.uid == Int(getuid()) && $0.pid > 1 && $0.pid != ownPID
                    && URL(fileURLWithPath: $0.executable).lastPathComponent.lowercased() != "devbar"
            }
            return Project(path: path, name: URL(fileURLWithPath: path).lastPathComponent,
                    listeners: projectListeners, processes: entries.map { process in var value = process; value.identity = liveTable[process.pid]; return value }.sorted { $0.pid < $1.pid },
                    entryPoints: entryPoints, auxiliaryServices: projectListeners.filter { !entrySet.contains($0.port) }, portDetails: details, desktop: desktop, controlProcesses: identities, session: sessions[path])
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let identities = scope == nil ? ProjectIdentity.owners(saved: saved) : [:]
        return (ProjectIdentity.projects(projects, owners: identities), liveTable)
    }
}
