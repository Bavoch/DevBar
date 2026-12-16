import Foundation

enum ProjectIdentity {
    static func owners(saved: [SavedProject], profiles: [String: ProjectProfile]? = nil) -> [String: String] {
        var cache = profiles ?? [:]
        func profile(_ path: String) -> ProjectProfile {
            if let value = cache[path] { return value }
            let value = ProjectProfiles.profile(path)
            cache[path] = value
            return value
        }
        func followsDeclaredEntry(_ config: SavedProject, in profile: ProjectProfile) -> Bool {
            config.customDevelopmentCommand != true && (config.command.isEmpty
                || config.targetID == ProjectProfile.workspaceID || profile.targets.contains { $0.command == config.command })
        }
        var result: [String: String] = [:]
        for child in saved {
            guard child.customDevelopmentCommand != true, child.targetID == nil,
                  child.name == URL(fileURLWithPath: child.path).lastPathComponent else { continue }
            let candidates = saved.filter { child.path.hasPrefix($0.path + "/") && $0.customDevelopmentCommand != true }
            guard !candidates.isEmpty, followsDeclaredEntry(child, in: profile(child.path)) else { continue }
            let parents = candidates.filter { parent in
                let profile = profile(parent.path)
                guard followsDeclaredEntry(parent, in: profile),
                      profile.targets.contains(where: { $0.directory == parent.path && $0.id != ProjectProfile.workspaceID && $0.kind != .tool }),
                      profile.targets.contains(where: { $0.directory == child.path && [.web, .staticWeb, .service].contains($0.kind) && $0.manualOnly != true }) else { return false }
                var directory = URL(fileURLWithPath: child.path)
                while directory.path != parent.path {
                    if FileManager.default.fileExists(atPath: directory.appendingPathComponent(".git").path) { return false }
                    directory.deleteLastPathComponent()
                }
                return true
            }
            if let parent = parents.min(by: { $0.path.count < $1.path.count }) { result[child.path] = parent.path }
        }
        for path in Array(result.keys) {
            var owner = result[path]!
            while let parent = result[owner] { owner = parent }
            result[path] = owner
        }
        return result
    }

    static func activity(_ values: [String: Date], owners: [String: String]) -> [String: Date] {
        var result = values
        for (path, date) in values {
            let owner = owners[path] ?? path
            result[owner] = max(result[owner] ?? .distantPast, date)
        }
        return result
    }

    static func projects(_ projects: [Project], owners: [String: String]) -> [Project] {
        func unique<T, K: Hashable>(_ values: [T], by key: (T) -> K) -> [T] {
            var seen = Set<K>()
            return values.filter { seen.insert(key($0)).inserted }
        }
        return Dictionary(grouping: projects, by: { owners[$0.path] ?? $0.path }).map { path, members in
            guard members.count > 1 || members[0].path != path else { return members[0] }
            let ordered = members.sorted { $0.path < $1.path }
            let base = ordered.first { $0.path == path && $0.isRunning } ?? ordered.first(where: \.isRunning) ?? ordered[0]
            return Project(path: path, name: members.first(where: { $0.path == path })?.name ?? URL(fileURLWithPath: path).lastPathComponent,
                listeners: unique(ordered.flatMap(\.listeners), by: { $0 }),
                processes: unique(ordered.flatMap(\.processes), by: \.pid),
                entryPoints: unique(ordered.flatMap(\.entryPoints), by: { $0 }),
                auxiliaryServices: unique(ordered.flatMap(\.auxiliaryServices), by: { $0 }),
                portDetails: unique(ordered.flatMap(\.portDetails), by: \.listener), desktop: base.desktop,
                freshness: base.freshness, controlProcesses: unique(ordered.flatMap(\.controlProcesses), by: \.pid), session: base.session)
        }.sorted { $0.path < $1.path }
    }
}
