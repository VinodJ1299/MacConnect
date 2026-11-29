import SwiftUI

/// Native macOS `NavigationSplitView` shell hosting all 8 sections.
public struct RootSplitView: View {
    @Bindable public var coordinator: AppCoordinator

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        NavigationSplitView {
            List(NavigationSection.allCases, selection: $coordinator.selectedSection) { section in
                Label(section.title, systemImage: section.symbolName)
                    .tag(section)
                    .accessibilityLabel(section.title)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 260)
            .safeAreaInset(edge: .bottom) {
                sidebarStatusFooter
            }
        } detail: {
            detailContent(for: coordinator.selectedSection)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
                .toolbar {
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button {
                            if coordinator.isDiscovering {
                                coordinator.stopDiscovery()
                            } else {
                                coordinator.startDiscovery()
                            }
                        } label: {
                            Label(
                                coordinator.isDiscovering ? "Stop Scan" : "Scan Wi-Fi",
                                systemImage: coordinator.isDiscovering ? "stop.circle" : "dot.radiowaves.left.and.right"
                            )
                        }
                        .help("Browse local Wi-Fi via Bonjour (_macconnect._tcp)")
                    }
                }
        }
        .navigationTitle(coordinator.selectedSection.title)
        .onAppear {
            coordinator.startServerIfNeeded()
        }
    }

    @ViewBuilder
    private func detailContent(for section: NavigationSection) -> some View {
        switch section {
        case .dashboard:
            DashboardView(coordinator: coordinator)
        case .notifications:
            NotificationsShellView(coordinator: coordinator)
        case .files:
            FilesShellView(coordinator: coordinator)
        case .screenMirroring:
            ScreenMirroringShellView(coordinator: coordinator)
        case .calls:
            CallsShellView(coordinator: coordinator)
        case .clipboard:
            ClipboardShellView(coordinator: coordinator)
        case .device:
            DeviceShellView(coordinator: coordinator)
        case .settings:
            SettingsView(coordinator: coordinator)
        }
    }

    private var sidebarStatusFooter: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(coordinator.connectionState.label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Text(coordinator.pairedDevice?.model ?? "Unpaired")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var statusColor: Color {
        switch coordinator.connectionState {
        case .connected: return .green
        case .discovering, .connectingTLS, .authenticating, .reconnecting: return .orange
        case .error: return .red
        case .unpaired, .disconnected, .revoked: return .secondary
        }
    }
}
