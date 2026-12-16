import Foundation

/// Prepared on the worker queue. Rendering and button feedback must never run
/// process discovery, inspect toolchains or walk project directories.
struct ProjectPresentation {
    private var unavailablePaths = Set<String>()
    var profiles: [String: ProjectProfile] = [:]
    var selectedTargets: [String: String] = [:]
    var activeTargets: [String: Set<String>] = [:]
    var targetPhases: [String: [String: DevelopmentRuntime.Phase]] = [:]
    var runs: [String: RunRecord] = [:]
    var activity: [String: Date] = [:]
    var projectOwners: [String: String] = [:]

    static func read(saved: [SavedProject], store: ProjectStore, table: [Int: LiveProcess]) -> Self {
        var state = Self()
        state.activity = (try? store.activity()) ?? [:]
        let allRuns = store.runsByProjectID(for: Set(saved.map(\.id)))
        for config in saved {
            let profile = ProjectProfiles.profile(config.path)
            state.profiles[config.path] = profile
            let config = profile.developmentConfiguration(config)
            var directory: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: config.path, isDirectory: &directory) && directory.boolValue
            let recognized = config.customDevelopmentCommand == true || profile.automaticTargets.contains { $0.command == config.command }
            if !exists || !recognized || config.command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                state.unavailablePaths.insert(config.path)
            }
            let selected = config.targetID ?? profile.targets.first(where: { $0.command == config.command })?.id
                ?? "custom:" + TargetRuntime.key(config.command)
            state.selectedTargets[config.path] = selected
            let records = allRuns[config.id] ?? []
            var recent = records.sorted { $0.startedAt > $1.startedAt }
            for index in recent.indices where !ProjectRunner.active(recent[index], path: config.path, table: table) {
                recent[index].exitCode = ProjectRunner.exitCode(recent[index])
            }
            let active = recent.filter { ProjectRunner.active($0, path: config.path, table: table) }
            state.runs[config.id] = active.first(where: { $0.targetID == selected }) ?? active.first
                ?? recent.first(where: { $0.targetID == selected }) ?? recent.first
            state.activeTargets[config.path] = Set(active.map { $0.targetID ?? selected })
            for run in active {
                if let value = DevelopmentRuntime.state(config.path, target: run.targetID, exact: true, table: table, saved: saved, runs: records) {
                    state.targetPhases[config.path, default: [:]][run.targetID ?? selected] = value.phase
                } else if let value = DevelopmentRuntime.recordedState(config.path, target: run.targetID),
                          value.runToken == run.token, table[value.supervisor.pid]?.signature != value.supervisor.signature {
                    state.targetPhases[config.path, default: [:]][run.targetID ?? selected] = .failed
                }
            }
        }
        state.projectOwners = ProjectIdentity.owners(saved: saved, profiles: state.profiles)
        state.activity = ProjectIdentity.activity(state.activity, owners: state.projectOwners)
        return state
    }

    func openingBehavior(_ config: SavedProject) -> (kind: LaunchTarget.Kind?, onRegularRefresh: Bool) {
        guard let target = selected(config) else { return (nil, false) }
        guard target.kind == .service else { return (target.kind, false) }
        if let members = target.members,
           profiles[config.path]?.targets.contains(where: { members.contains($0.id) && [.web, .staticWeb].contains($0.kind) }) == true {
            return (.web, false)
        }
        let local = ProjectProfiles.localCommand(target, owner: config.path)
        if let words = ProjectProfiles.shellWords(local), let script = words.last,
           ["dev", "start", "serve", "watch", "docs:dev"].contains(script),
           words.dropLast() == ["npm", "run"] || words.dropLast() == ["pnpm", "run"]
            || words.dropLast() == ["bun", "run"] || words.dropLast() == ["yarn"] {
            return (.web, true)
        }
        return (.service, false)
    }

    func projectTypeLabel(config: SavedProject?, project: Project?, isOwnApp: Bool) -> String {
        if isOwnApp { return LaunchTarget.Kind.desktop.projectTypeLabel }
        if let config, let profile = profiles[config.path] {
            if let kinds = profile.primaryKinds, !kinds.isEmpty {
                return kinds.map(\.projectTypeLabel).joined(separator: " / ")
            }
            if let target = selected(config) { return target.kind.projectTypeLabel }
            let rootTargets = profile.targets.filter { $0.directory == profile.path }
            var seen = Set<LaunchTarget.Kind>()
            let kinds = (rootTargets.isEmpty ? profile.targets : rootTargets)
                .map(\.kind).filter { seen.insert($0).inserted }
            if !kinds.isEmpty { return kinds.map(\.projectTypeLabel).joined(separator: " / ") }
        }
        if let kind = project?.session?.kind { return kind.projectTypeLabel }
        if project?.desktop != nil { return LaunchTarget.Kind.desktop.projectTypeLabel }
        if let project, !project.entryPoints.isEmpty { return LaunchTarget.Kind.web.projectTypeLabel }
        switch project?.primaryService?.role {
        case .api: return "API 服务"
        case .service: return LaunchTarget.Kind.service.projectTypeLabel
        default: return "类型待识别"
        }
    }

    func canLaunch(_ config: SavedProject) -> Bool {
        !unavailablePaths.contains(config.path) && (profiles[config.path] != nil || !config.command.isEmpty)
    }

    func selected(_ config: SavedProject) -> LaunchTarget? {
        guard let profile = profiles[config.path] else { return nil }
        let config = profile.developmentConfiguration(config)
        let targets = profile.targets
        if let id = config.targetID { return targets.first { $0.id == id } }
        return targets.first { $0.command == config.command } ?? (config.command.isEmpty && targets.count == 1 ? targets.first : nil)
    }
}
