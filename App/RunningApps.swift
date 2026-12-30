import AppKit
import ProcessKit

enum RunningApps {
  @MainActor static func roots() -> [ApplicationRoot] {
    NSWorkspace.shared.runningApplications.compactMap { app in
      guard !app.isTerminated, app.processIdentifier > 1, let name = app.localizedName,
        let bundle = app.bundleIdentifier, app.processIdentifier != getpid(),
        let url = app.bundleURL, url.pathExtension == "app",
        app.activationPolicy == .regular
          || (app.activationPolicy == .accessory && !bundle.hasPrefix("com.apple.")
            && !url.path.contains(".app/Contents/"))
      else { return nil }
      return ApplicationRoot(
        pid: app.processIdentifier, identifier: bundle, name: name, launchDate: app.launchDate)
    }
  }
}

extension ApplicationUsage {
  static func sampleData(projects: [Root]) -> ApplicationUsage {
    let session = UUID()
    var pid: Int32 = 1000
    func sample(
      _ name: String, _ agent: String?, _ tty: UInt32?, _ project: Int?, _ mb: Int64, _ cpu: Double,
      _ host: String
    ) -> AppMember {
      pid += 1
      return AppMember(
        id: ProcessInstanceID(sessionID: session, pid: pid, startSeconds: 1, startMicroseconds: 0),
        name: name, agent: agent, terminal: tty,
        project: project.flatMap { projects.indices.contains($0) ? projects[$0].id : nil },
        bytes: mb * 1_000_000, cpu: cpu, host: host, viaTerminal: tty != nil,
        agentRoot: agent == nil ? nil : ProcessInstanceID(
          sessionID: session, pid: name == "node" ? pid - 1 : pid, startSeconds: 1, startMicroseconds: 0))
    }
    return ApplicationUsage(apps: [
      AppUsage(
        id: "sample-orca", name: "Orca", pid: nil,
        members: [
          sample("Orca", nil, nil, nil, 630, 2, "Orca"),
          sample("Orca Helper", nil, nil, nil, 670, 1, "Orca"),
          sample("claude", "Claude Code", 1, 0, 816, 8, "Orca"),
          sample("codex", "Codex", 2, 1, 624, 16, "Orca"),
          sample("node", "Codex", 2, 1, 560, 1, "Orca"), sample("zsh", nil, 3, 2, 10, 0, "Orca"),
        ]),
      AppUsage(
        id: "sample-t3", name: "T3 Code", pid: nil,
        members: [
          sample("T3 Code", nil, nil, nil, 950, 3, "T3 Code"),
          sample("codex", "Codex", nil, 1, 840, 12, "T3 Code"),
        ]),
      AppUsage(
        id: "sample-gpt", name: "ChatGPT", pid: nil,
        members: [sample("ChatGPT", nil, nil, nil, 580, 2, "ChatGPT")]),
    ])
  }
}
