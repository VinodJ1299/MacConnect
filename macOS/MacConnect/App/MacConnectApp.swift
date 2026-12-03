import SwiftUI

@main
public struct MacConnectApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var coordinator = AppCoordinator()
    @Environment(\.openWindow) private var openWindow

    public init() {}

    public var body: some Scene {
        WindowGroup("MacConnect", id: "main") {
            RootSplitView(coordinator: coordinator)
                .frame(minWidth: 860, minHeight: 560)
                .onAppear {
                    appDelegate.coordinator = coordinator
                }
        }
        .defaultSize(width: 1080, height: 720)
        .commands {
            CommandMenu("Navigate") {
                ForEach(NavigationSection.allCases) { section in
                    Button(section.title) {
                        coordinator.selectedSection = section
                    }
                    .keyboardShortcut(section.shortcutKey, modifiers: [.command])
                }
                Divider()
                Button(coordinator.isDiscovering ? "Stop Wi-Fi Discovery" : "Start Wi-Fi Discovery") {
                    if coordinator.isDiscovering {
                        coordinator.stopDiscovery()
                    } else {
                        coordinator.startDiscovery()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])
            }
        }

        MenuBarExtra("MacConnect", systemImage: coordinator.menuBarSymbolName) {
            VStack(alignment: .leading, spacing: 8) {
                Label(coordinator.connectionState.label, systemImage: coordinator.menuBarSymbolName)
                    .font(.headline)

                if let device = coordinator.pairedDevice {
                    Text("\(device.displayName) (\(device.model))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if let batt = coordinator.deviceStatusStore.battery {
                        Label(
                            "\(batt.levelPercent)% • \(batt.isCharging ? "Charging" : "On Battery")",
                            systemImage: batt.isCharging ? "battery.100.bolt" : "battery.100"
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    if !coordinator.callStore.activeAlerts.isEmpty {
                        Label(
                            "\(coordinator.callStore.activeAlerts.count) active call alert(s)",
                            systemImage: "phone.arrow.down.left.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(.green)
                    }
                } else {
                    Text("No paired Android device")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                Divider()

                Button("Open MacConnect") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }

                Button("Notifications (\(coordinator.notificationStore.notifications.count))") {
                    coordinator.selectedSection = .notifications
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }

                Button("Screen Mirroring") {
                    coordinator.selectedSection = .screenMirroring
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }

                Button("Device Status") {
                    coordinator.selectedSection = .device
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }

                Button(coordinator.isDiscovering ? "Stop Discovery" : "Scan Local Wi-Fi") {
                    if coordinator.isDiscovering {
                        coordinator.stopDiscovery()
                    } else {
                        coordinator.startDiscovery()
                    }
                }

                Button("Settings…") {
                    coordinator.selectedSection = .settings
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }

                Divider()

                Button("Quit MacConnect") {
                    NSApplication.shared.terminate(nil)
                }
            }
            .padding(10)
            .frame(width: 240)
        }
    }
}
