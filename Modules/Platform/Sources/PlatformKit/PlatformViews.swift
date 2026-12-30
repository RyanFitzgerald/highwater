import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

public struct PlatformSettingsView: View {
    @ObservedObject private var monitor: PlatformMonitor

    public init(monitor: PlatformMonitor) {
        self.monitor = monitor
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Launch at login").fontWeight(.medium)
                Spacer()
                Button("Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    .buttonStyle(.link).disabled(monitor.demo).padding(.trailing, 6)
                Toggle("Launch at login", isOn: Binding(
                    get: { monitor.loginStatus.registered },
                    set: { enabled in Task { await monitor.setLaunchAtLogin(enabled) } }
                )).labelsHidden()
                .disabled(monitor.changingLogin || [.checking, .unavailable].contains(monitor.loginStatus))
            }
            if monitor.demo {
                Text("System settings are unavailable in the demo.")
            } else {
                switch monitor.loginStatus {
                case .checking: Text("Checking login status…").font(.callout).foregroundStyle(.secondary)
                case .requiresApproval:
                    Label("Approve Highwater in System Settings to enable launch at login.",
                          systemImage: "exclamationmark.triangle")
                case .unavailable: Text("Login status is unavailable. Check the installed app and its signature.")
                case .disabled, .enabled: EmptyView()
                }
                if let error = monitor.loginError { Label(error, systemImage: "exclamationmark.triangle") }
            }
            Divider()
            HStack {
                Text("Show Highwater in the Dock").fontWeight(.medium)
                Spacer()
                Toggle("Show Highwater in the Dock", isOn: Binding(
                    get: { monitor.dockVisible }, set: { monitor.setDockVisible($0) }
                )).labelsHidden().disabled(monitor.demo)
            }
            if let error = monitor.dockError { Label(error, systemImage: "exclamationmark.triangle") }
        }
        .toggleStyle(.switch).controlSize(.small)
        .onAppear { monitor.refreshLoginStatus() }
    }
}

public struct PlatformDiagnosticsView: View {
    @ObservedObject private var monitor: PlatformMonitor

    public init(monitor: PlatformMonitor) {
        self.monitor = monitor
    }

    public var body: some View {
        let data = monitor.snapshot
        Section("Highwater") {
            if let date = data.sampledAt {
                LabeledContent("Sample time", value: date.formatted(date: .omitted, time: .standard))
                LabeledContent("Physical footprint", value: data.footprintBytes.map {
                    (Double($0) / 1_048_576).formatted(.number.precision(.fractionLength(1))) + " MiB"
                } ?? "Unavailable")
                LabeledContent("CPU", value: data.cpuPercent.map {
                    $0.formatted(.number.precision(.fractionLength(2))) + "%"
                } ?? "No interval")
                Text("These values exclude helpers. One full CPU core is 100%.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Power source", value: data.power.rawValue)
                LabeledContent("Low Power Mode", value: data.lowPowerMode ? "On" : "Off")
                LabeledContent("Thermal state", value: thermalLabel(data.thermalState))
                LabeledContent("Background work", value: data.reduceBackgroundWork ? "Reduced" : "Normal")
            } else {
                Text(monitor.demo ? "Live diagnostics are unavailable in the demo." : "No current sample.")
            }
        }.monospacedDigit()
        if !monitor.demo { ServiceInventoryView() }
    }

    private func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "Normal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unavailable"
        }
    }
}

private struct ServiceInventoryView: View {
    @State private var picking = false
    @State private var selection: URL?
    @State private var inventory: ServiceInventory?
    @State private var error: String?

    var body: some View {
        Section("Background services") {
            Text("Choose a local LaunchAgents, LaunchDaemons or LoginItems folder. Only file names are shown. They do not indicate which services are active.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Choose service folder…") { picking = true }
                .disabled(selection != nil && inventory == nil && error == nil)
                .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                    clear()
                    switch result {
                    case let .success(url): selection = url
                    case .failure: error = "Could not select the folder."
                    }
                }
            if let error { Label(error, systemImage: "exclamationmark.triangle") }
            if let inventory {
                DisclosureGroup("Matching entries (\(inventory.names.count))") {
                    ForEach(inventory.names.indices, id: \.self) { index in
                        Text(verbatim: inventory.names[index]).lineLimit(1)
                            .truncationMode(.middle).help(inventory.names[index])
                    }
                }
                if inventory.partial {
                    Text("Partial list. Some entries were inaccessible or the folder exceeded 512 entries.")
                }
                Button("Clear list") { clear() }
            }
        }
        .task(id: selection) {
            guard let selection else { return }
            let scoped = selection.startAccessingSecurityScopedResource()
            defer { if scoped { selection.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await ServiceInventory.load(from: selection)
                if !Task.isCancelled { inventory = result }
            } catch {
                if !Task.isCancelled { self.error = "Select a readable local service folder." }
            }
        }
        .onDisappear { clear() }
    }

    private func clear() {
        selection = nil
        inventory = nil
        error = nil
    }
}
