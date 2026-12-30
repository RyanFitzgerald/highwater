import Foundation

struct DirectoryMatcher {
    let projects: [ProcessProject]
    private let conflicts: Set<String>

    init(_ projects: [ProcessProject]) {
        self.projects = projects.filter { !$0.path.isEmpty && !$0.id.isEmpty }
            .sorted { $0.path.utf8.count > $1.path.utf8.count }
        let groups = Dictionary(grouping: self.projects, by: \.path)
        conflicts = Set(groups.compactMap { path, roots in Set(roots.map(\.id)).count > 1 ? path : nil })
    }

    // Only canonicalize selected roots. Foundation can shorten /private/var to /var.
    func canonicalized() -> DirectoryMatcher {
        DirectoryMatcher(projects.map { project in
            guard let path = realpath(project.path, nil) else { return project }
            defer { free(path) }
            return ProcessProject(id: project.id, path: String(cString: path),
                                  memoryBudgetBytes: project.memoryBudgetBytes)
        })
    }

    func match(_ path: String) -> (project: String?, ambiguous: Bool) {
        for project in projects where project.path == "/" || path == project.path ||
            path.hasPrefix(project.path + "/") {
            return conflicts.contains(project.path) ? (nil, true) : (project.id, false)
        }
        return (nil, false)
    }
}

struct Owner: Equatable {
    let project: String?
    let evidence: OwnershipEvidence
    var registration: ProcessRegistration?
}

struct Ownership {
    private static let sharedNames: Set<String> = [
        "terminal", "iterm2", "iterm", "wezterm-gui", "ghostty", "alacritty", "kitty", "warp",
        "tmux", "screen", "sh", "bash", "zsh", "fish", "tcsh", "ksh", "dash", "nu", "pwsh",
        "launchd", "login", "sshd", "xpcproxy", "finder", "open", "xcode", "code", "electron",
        "cursor", "zed", "sublime text", "idea", "webstorm", "pycharm", "docker", "dockerd",
        "colima", "orbstack", "ollama", "vmware-vmx", "virtualboxvm", "containerd"
    ]

    static func shared(_ name: String) -> Bool {
        let value = name.lowercased()
        return sharedNames.contains(value) || [
            "code helper", "cursor helper", "electron helper", "com.docker.", "com.apple.virtual",
            "qemu-system-", "tmux:", "sshd:", "ollama serve", "warpterminal"
        ].contains { value.hasPrefix($0) }
    }

    private var observed: [ProcessInstanceID: ProcessRegistration] = [:]

    mutating func resolve(_ rows: [Reading], projects: Set<String>,
                          corrections: [ProcessInstanceID: String], registrations: [ProcessRegistration],
                          retained: Set<ProcessInstanceID>) -> [ProcessInstanceID: Owner] {
        let current = Dictionary(uniqueKeysWithValues: rows.map { ($0.id.pid, $0.identity) })
        let roots = Dictionary(grouping: registrations.filter { projects.contains($0.projectID) }, by: \.id)
        observed = observed.filter { retained.contains($0.key) && projects.contains($0.value.projectID) }
        let earlier = observed
        var owners: [ProcessInstanceID: Owner] = [:]
        var chains: [ProcessInstanceID: [ProcessInstanceID]] = [:]

        for row in rows {
            let item = row.identity
            var chain: [ProcessInstanceID] = []
            var visited: Set<ProcessInstanceID> = [item.id]
            var cursor = item
            while chain.count < 32, let parent = current[cursor.parentPID],
                  parent.id.canParent(cursor.id), visited.insert(parent.id).inserted {
                chain.append(parent.id)
                if parent.isSharedLauncher || roots[parent.id] != nil { break }
                cursor = parent
            }
            chains[item.id] = chain
            let direct = roots[item.id]
            let nearest = chain.first(where: { roots[$0] != nil }).flatMap { roots[$0] }
            let former = earlier[item.id]
            let inherited = chain.lazy.compactMap { earlier[$0] }.first
            let run = direct?.first ?? nearest?.first ?? former ?? inherited
            if (direct ?? nearest)?.count ?? 0 > 1 {
                owners[item.id] = Owner(project: nil, evidence: .ambiguous)
                continue
            }
            if let run, !item.isSharedLauncher || direct != nil {
                observed[item.id] = run
            }
            if let manual = corrections[item.id], projects.contains(manual) {
                owners[item.id] = Owner(project: manual, evidence: .manual, registration: run)
            } else if let root = direct?.first {
                owners[item.id] = Owner(project: root.projectID, evidence: .registered, registration: root)
            } else if item.isSharedLauncher {
                owners[item.id] = Owner(project: nil, evidence: .shared)
            } else if item.directoryAmbiguous {
                owners[item.id] = Owner(project: nil, evidence: .ambiguous, registration: run)
            } else if let run {
                let conflict = item.directoryProjectID.map { $0 != run.projectID } ?? false
                owners[item.id] = Owner(project: conflict ? nil : run.projectID,
                                        evidence: conflict ? .ambiguous : .descendant, registration: run)
            } else if let directory = item.directoryProjectID {
                owners[item.id] = Owner(project: directory, evidence: .directory)
            }
        }

        // Resolve weak evidence in a second pass so enumeration order cannot affect a decision.
        for row in rows where owners[row.id] == nil {
            var project: String?
            for id in chains[row.id] ?? [] {
                if current[id.pid]?.isSharedLauncher == true { break }
                if let owner = owners[id], owner.evidence != .likely && owner.evidence != .unassigned {
                    project = owner.project
                    break
                }
            }
            owners[row.id] = Owner(project: project, evidence: project == nil ? .unassigned : .likely)
        }
        return owners
    }
}
