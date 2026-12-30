import SwiftUI

public struct DeveloperStorageView: View {
    let roots: [StorageRoot]
    @State private var includeDocker = false
    @State private var request: UUID?
    @State private var inventory: StorageInventory?

    public init(roots: [StorageRoot]) { self.roots = roots }

    // A live byte update does not restart a check. Removing a root cancels it and
    // discards the result, even if a new watch later uses the same display name.
    private var scope: [StorageRoot] {
        roots.map { StorageRoot(id: $0.id, path: $0.path, shared: $0.shared, exclusions: $0.exclusions) }
    }

    private func clear() {
        request = nil
        inventory = nil
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Panel {
                HStack {
                    Label("Developer storage", systemImage: "externaldrive").font(.headline)
                    Spacer()
                    if request != nil {
                        ProgressView().controlSize(.small)
                        Button("Cancel") { clear() }
                    } else {
                        Button(inventory == nil ? "Check storage" : "Check again") {
                            inventory = nil
                            request = UUID()
                        }.disabled(roots.isEmpty)
                    }
                }
                if roots.isEmpty {
                    Text("Select a project or cache to check its storage.").foregroundStyle(.secondary)
                } else {
                    Text("Check selected folders for Git worktrees, repeated dependencies and local AI models.")
                    Toggle("Include local Docker disk images", isOn: $includeDocker)
                        .toggleStyle(.checkbox)
                    Text("Select the Docker data folder to include its images. Highwater does not contact a Docker daemon.")
                        .font(.callout).foregroundStyle(.secondary)
                    DisclosureGroup("Selected folders (\(roots.count))") {
                        ForEach(roots) { root in
                            HStack {
                                Text(verbatim: root.path).lineLimit(1).truncationMode(.middle).help(root.path)
                                if root.shared { Text("Shared").foregroundStyle(.secondary) }
                                Spacer()
                                Text(quantity(root.bytes)).monospacedDigit()
                            }.padding(.top, 4)
                        }
                    }
                }
            }
            if let inventory {
                HStack {
                    if inventory.partial {
                        Label("Partial check. Some entries were unavailable or a limit was reached.",
                              systemImage: "exclamationmark.triangle")
                    }
                    Spacer()
                    Text("\(inventory.entriesChecked) entries checked").monospacedDigit()
                }.font(.callout).foregroundStyle(.secondary)
                ForEach(StorageFinding.Kind.allCases, id: \.self) { kind in
                    if includeDocker || kind != .docker {
                        FindingsPanel(kind: kind, roots: roots, items: inventory.findings.filter { $0.kind == kind })
                    }
                }
                Text("Values are estimates of allocated space. Groups can overlap. Shared blocks may appear more than once.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .onChange(of: scope) { clear() }
        .onChange(of: includeDocker) { clear() }
        .onDisappear { clear() }
        .task(id: request) {
            guard let token = request else { return }
            let result = try? await StorageInventory.inspect(roots: roots, includeDocker: includeDocker)
            guard !Task.isCancelled && token == request else { return }
            inventory = result
            request = nil
        }
    }
}

private struct FindingsPanel: View {
    let kind: StorageFinding.Kind
    let roots: [StorageRoot]
    let items: [StorageFinding]
    @State private var visibleCount = 6

    private var symbol: String {
        switch kind {
        case .worktree: "arrow.triangle.branch"
        case .dependency: "shippingbox"
        case .model: "cpu"
        case .docker: "externaldrive.connected.to.line.below"
        }
    }

    var body: some View {
        Panel {
            HStack {
                Label(kind.rawValue, systemImage: symbol).font(.headline)
                Spacer()
                Text("\(items.count)").foregroundStyle(.secondary)
            }
            if items.isEmpty {
                Text("No matches in the entries checked.").foregroundStyle(.secondary)
            }
            ForEach(items.prefix(visibleCount)) { item in
                Divider()
                let root = roots.first { $0.id == item.rootID }
                let path = (root?.path ?? "") + (item.relativePath.isEmpty ? "" : "/" + item.relativePath)
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path)
                        Text(item.detail).font(.callout).foregroundStyle(.secondary)
                        if item.staleCandidate {
                            Label("Possibly stale. Verify in Git.", systemImage: "clock.badge.questionmark")
                                .font(.callout.weight(.medium))
                        }
                    }
                    Spacer()
                    Text(quantity(item.bytes)).monospacedDigit()
                }
            }
            if items.count > visibleCount {
                Button("Show more") { visibleCount += 20 }.buttonStyle(.link)
            }
            if kind == .dependency && !items.isEmpty {
                Text("Folder names match across projects. Contents can differ.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
