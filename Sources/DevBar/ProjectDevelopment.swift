import Foundation
import Darwin

extension ProjectProfile {
    /// Saved component selections from older versions follow the project entry.
    /// An independently supplied command continues to belong to the user.
    func developmentConfiguration(_ saved: SavedProject) -> SavedProject {
        if saved.customDevelopmentCommand == true { return saved }
        let recognized = targets.contains { $0.command == saved.command || $0.id == saved.targetID }
        guard saved.command.isEmpty || recognized || saved.targetID == Self.workspaceID else { return saved }
        var config = saved
        let entry = automaticTargets.first
        config.targetID = entry?.id
        config.command = entry?.command ?? ""
        return config
    }

    static let workspaceID = "devbar:development"

    mutating func resolveDevelopment(scripts: [String: String]) {
        let declared = targets.first { $0.directory == path && ["dev:all", "project:dev-all"].contains($0.id) }
        if let declared {
            if declared.usesSimulator == true {
                notes.insert("项目开发命令指定了模拟器，请改为连接真机的命令。", at: 0)
                return
            }
            developmentTargetID = declared.id
            return
        }
        if scripts["dev:all"] != nil {
            notes.insert("项目的 dev:all 命令无法用于本地开发，请检查项目设置。", at: 0)
            return
        }
        if scripts["dev"] != nil,
           !targets.contains(where: { $0.directory == path && ["dev", "start", "serve", "watch", "extension", "dev:desktop", "desktop:dev", "tauri:dev", "electron:dev"].contains($0.id) }),
           targets.contains(where: { $0.directory == path && $0.id.hasPrefix("file:") }) {
            notes.insert("项目的 dev 命令无法用于本地开发，请检查项目设置。", at: 0)
            return
        }
        let deviceTargets = targets.filter { $0.physicalDevice == true }
        for kind in [LaunchTarget.Kind.ios, .android] where targets.contains(where: { $0.kind == kind }) {
            guard deviceTargets.contains(where: { $0.kind == kind }) else {
                notes.insert("请在项目设置中指定连接真机的开发命令。", at: 0)
                return
            }
        }
        if let body = scripts["dev"], let rootEntry = targets.first(where: { $0.directory == path && $0.id == "dev" }),
           ["turbo run dev", "turbo dev", "pnpm -r ", "pnpm --recursive ", "npm run dev --workspaces"].contains(where: body.contains),
           deviceTargets.isEmpty, rootEntry.usesSimulator != true {
            developmentTargetID = rootEntry.id
            return
        }
        var members: [LaunchTarget] = []
        let directories = [path] + Set(targets.map(\.directory)).subtracting([path]).sorted()
        for directory in directories {
            let local = targets.filter { $0.directory == directory }
            guard !local.isEmpty else { continue }
            let relative = directory == path ? "" : String(directory.dropFirst(path.count + 1)) + ":"
            func key(_ target: LaunchTarget) -> String { String(target.id.dropFirst(relative.count)) }
            for kind in [LaunchTarget.Kind.ios, .android] {
                let devices = local.filter { $0.kind == kind && $0.physicalDevice == true }
                if let combined = devices.first(where: { key($0).hasSuffix(":devices") }) {
                    members.append(combined)
                } else {
                    members += devices
                }
            }
            if let declared = local.first(where: { ["dev:all", "project:dev-all"].contains(key($0)) }) {
                members.removeAll { $0.directory == directory }
                members.append(declared)
                continue
            }
            let candidates = local.filter { target in
                ![.ios, .android, .tool].contains(target.kind) && target.manualOnly != true &&
                    (directory == path || ![.staticWeb, .script].contains(target.kind)) &&
                    !(target.kind == .staticWeb && local.first(where: { $0.kind == .staticWeb })?.id != target.id)
            }
            if let composed = candidates.first(where: { $0.members?.isEmpty == false && key($0) == "dev" }) {
                members.append(composed)
                continue
            }
            if let main = candidates.first {
                members.append(main)
                // These are separately declared product surfaces in the same package.
                let raw = scripts[key(main)] ?? ""
                if !["concurrently ", "turbo ", "run-p ", " -r "].contains(where: raw.contains) {
                    members += candidates.dropFirst().filter { ["dev:backend", "dev:worker", "dev:admin", "dev:frontend"].contains(key($0)) }
                }
            }
        }
        let covered = Set(members.flatMap { $0.members ?? [] })
        members.removeAll { covered.contains($0.id) }
        var seen = Set<String>()
        members = members.filter { target in
            let raw = target.directory == path ? scripts[target.id] : nil
            return seen.insert(target.directory + "\n" + (raw ?? target.command)).inserted
        }
        guard !members.isEmpty else { return }
        if members.contains(where: { $0.usesSimulator == true }) {
            notes.insert("项目开发命令指定了模拟器，请改为连接真机的命令。", at: 0)
            return
        }
        if let primaryKinds, !members.contains(where: { primaryKinds.contains($0.kind) }) { return }
        if members.count == 1 { developmentTargetID = members[0].id; return }
        let primary = members.first(where: { $0.kind == .desktop }) ?? members.first(where: { $0.kind == .web }) ?? members[0]
        let binary = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
        let command = "exec " + ProjectProfiles.quote(binary) + " --run-workspace " + ProjectProfiles.quote(path)
        let entry = LaunchTarget(id: Self.workspaceID, title: "项目开发", kind: primary.kind, directory: path, command: command,
                                 environmentIssue: members.compactMap(\.environmentIssue).first, members: members.map(\.id))
        targets.append(entry)
        developmentTargetID = entry.id
    }

    func runWorkspace() throws {
        guard developmentTargetID == Self.workspaceID,
              let ids = targets.first(where: { $0.id == Self.workspaceID })?.members else { throw failure("项目开发入口已改变，请刷新") }
        let driver = try AutomaticSync.resource("development-workspace.py")
        var arguments = ["/usr/bin/python3", "-B", driver, CommandExecution.bootstrap]
        for id in ids {
            guard let target = targets.first(where: { $0.id == id }) else { throw failure("项目开发入口已改变，请刷新") }
            if let issue = target.environmentIssue { throw failure(issue) }
            let command = ProjectProfiles.localCommand(target, owner: path)
            try DevelopmentRuntime.validate(command, root: URL(fileURLWithPath: target.directory))
            arguments += [target.directory, command, target.title]
        }
        var argv = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        execv("/usr/bin/python3", &argv)
        throw failure("无法启动项目开发流程")
    }
}
