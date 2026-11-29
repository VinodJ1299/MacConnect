import SwiftUI

/// Reusable foundation shell for sections implemented in later phases.
private struct PhaseShellPlaceholder: View {
    let title: String
    let symbolName: String
    let phaseNote: String
    let summary: String
    let pairedDevice: PairedDeviceRecord?

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbolName)
        } description: {
            VStack(spacing: 8) {
                Text(summary)
                Text(pairedDevice == nil ? "Status: No phone paired • \(phaseNote)" : "Status: Ready for \(phaseNote)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: 460)
        }
    }
}

public struct NotificationsShellView: View {
    @Bindable public var coordinator: AppCoordinator

    public var body: some View {
        PhaseShellPlaceholder(
            title: "Notifications",
            symbolName: "bell.badge",
            phaseNote: NavigationSection.notifications.featurePhaseNote,
            summary: "Real-time Android NotificationListenerService forwarding, per-app filters, and native macOS notifications will connect here once paired.",
            pairedDevice: coordinator.pairedDevice
        )
    }
}

public struct FilesShellView: View {
    @Bindable public var coordinator: AppCoordinator

    public var body: some View {
        PhaseShellPlaceholder(
            title: "Files & Photos",
            symbolName: "folder",
            phaseNote: NavigationSection.files.featurePhaseNote,
            summary: "Two-way Storage Access Framework (SAF) folder browsing and MediaStore photo browsing over TLS 1.3 HTTPS will appear here.",
            pairedDevice: coordinator.pairedDevice
        )
    }
}

public struct ScreenMirroringShellView: View {
    @Bindable public var coordinator: AppCoordinator

    public var body: some View {
        PhaseShellPlaceholder(
            title: "Screen Mirroring",
            symbolName: "iphone.and.arrow.forward",
            phaseNote: NavigationSection.screenMirroring.featurePhaseNote,
            summary: "Wireless ADB pairing and managed scrcpy mirroring controls will launch from this section after pairing.",
            pairedDevice: coordinator.pairedDevice
        )
    }
}

public struct CallsShellView: View {
    @Bindable public var coordinator: AppCoordinator

    public var body: some View {
        PhaseShellPlaceholder(
            title: "Calls",
            symbolName: "phone",
            phaseNote: NavigationSection.calls.featurePhaseNote,
            summary: "Level 1 incoming/missed call alerts and Level 2 role-gated call actions will appear here. Cellular call audio routing over Wi-Fi is unsupported by Android.",
            pairedDevice: coordinator.pairedDevice
        )
    }
}

public struct ClipboardShellView: View {
    @Bindable public var coordinator: AppCoordinator

    public var body: some View {
        PhaseShellPlaceholder(
            title: "Clipboard",
            symbolName: "doc.on.clipboard",
            phaseNote: NavigationSection.clipboard.featurePhaseNote,
            summary: "Opt-in Mac-to-Android clipboard push and explicit Android-to-Mac clipboard transfer controls will live here.",
            pairedDevice: coordinator.pairedDevice
        )
    }
}

public struct DeviceShellView: View {
    @Bindable public var coordinator: AppCoordinator

    public var body: some View {
        PhaseShellPlaceholder(
            title: "Device",
            symbolName: "iphone",
            phaseNote: NavigationSection.device.featurePhaseNote,
            summary: "Detailed hardware telemetry, battery health, OnePlus OxygenOS diagnostics, and pairing trust management will appear here.",
            pairedDevice: coordinator.pairedDevice
        )
    }
}

public struct SettingsView: View {
    @Bindable public var coordinator: AppCoordinator

    public var body: some View {
        @Bindable var settings = coordinator.settings

        Form {
            Section("Discovery & Connection") {
                Toggle("Automatically scan local Wi-Fi via Bonjour on launch", isOn: $settings.autoDiscoveryEnabled)
                LabeledContent("Bonjour Service Type", value: BonjourDiscoveryService.companionServiceType)
                LabeledContent("Protocol Version", value: "1.0 (TLS 1.3)")
            }

            Section("External Mirroring Tooling (ADR-001)") {
                TextField("ADB Executable Path", text: $settings.adbExecutablePath)
                LabeledContent("ADB Executable Status", value: settings.adbExists ? "Found" : "Not Found")

                TextField("scrcpy Executable Path", text: $settings.scrcpyExecutablePath)
                LabeledContent("scrcpy Executable Status", value: settings.scrcpyExists ? "Found" : "Not Found")
            }

            Section("Security & Diagnostics") {
                LabeledContent("Sandbox Mode", value: "Non-Sandboxed (Local Dev / Ad-Hoc Signed)")
                LabeledContent("Credential Store", value: "macOS Keychain (ThisDeviceOnly)")

                HStack {
                    Text("Recent Redacted Log Entries (\(coordinator.recentLogs.count))")
                    Spacer()
                    Button("Refresh Logs") {
                        coordinator.refreshLogs()
                    }
                }

                if coordinator.recentLogs.isEmpty {
                    Text("No log entries recorded yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.recentLogs.prefix(8)) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.level.rawValue)
                                .font(.caption2.monospaced().weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text("[\(entry.category)] \(entry.message)")
                                .font(.caption.monospaced())
                                .lineLimit(2)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .padding(12)
    }
}
