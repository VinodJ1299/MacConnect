import SwiftUI

/// Dashboard displaying real connection status, empty/unpaired state, device info, and feature availability.
public struct DashboardView: View {
    @Bindable public var coordinator: AppCoordinator

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                headerBanner

                if let error = coordinator.lastError {
                    errorBanner(error)
                }

                if let paired = coordinator.pairedDevice {
                    pairedDeviceCard(paired)
                } else {
                    unpairedEmptyStateCard
                }

                discoverySection
                featureAvailabilityGrid
            }
            .padding(24)
        }
    }

    private var headerBanner: some View {
        HStack(spacing: 14) {
            Image(systemName: "macbook.and.iphone")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 52, height: 52)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                Text("MacConnect")
                    .font(.title2.bold())
                Text("Native macOS–Android Wi-Fi Companion (Foundation v1.0)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            statusPill
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var statusPill: some View {
        Label(coordinator.connectionState.label, systemImage: coordinator.menuBarSymbolName)
            .font(.callout.weight(.medium))
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: Capsule())
    }

    private func errorBanner(_ error: MacConnectError) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .font(.title3)

            VStack(alignment: .leading, spacing: 4) {
                Text("Connection / Discovery Notice")
                    .font(.headline)
                Text(error.localizedDescription)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Dismiss") {
                coordinator.clearError()
            }
            .buttonStyle(.bordered)
        }
        .padding(16)
        .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.red.opacity(0.25), lineWidth: 1)
        )
    }

    private var unpairedEmptyStateCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("No Phone Paired", systemImage: "iphone.slash")
                .font(.headline)

            Text("MacConnect has no paired Android device stored in macOS Keychain. QR pairing and TLS handshake flows will be enabled in Phase 5 alongside the Android companion.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button {
                    if coordinator.isDiscovering {
                        coordinator.stopDiscovery()
                    } else {
                        coordinator.startDiscovery()
                    }
                } label: {
                    Label(
                        coordinator.isDiscovering ? "Stop Wi-Fi Scan" : "Test Bonjour Wi-Fi Scan",
                        systemImage: coordinator.isDiscovering ? "stop.fill" : "wifi"
                    )
                }
                .buttonStyle(.borderedProminent)

                Button("Open Settings") {
                    coordinator.selectedSection = .settings
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func pairedDeviceCard(_ device: PairedDeviceRecord) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Paired Device Information", systemImage: "iphone")
                    .font(.headline)
                Spacer()
                Button("Revoke Device", role: .destructive) {
                    coordinator.revokePairedDevice()
                }
                .buttonStyle(.bordered)
            }

            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow {
                    Text("Device Name").foregroundStyle(.secondary)
                    Text(device.displayName)
                }
                GridRow {
                    Text("Model").foregroundStyle(.secondary)
                    Text("\(device.manufacturer) \(device.model)")
                }
                GridRow {
                    Text("Android OS").foregroundStyle(.secondary)
                    Text(device.osVersion)
                }
                GridRow {
                    Text("Device ID").foregroundStyle(.secondary)
                    Text(String(device.deviceId.prefix(16)) + "…")
                        .font(.system(.body, design: .monospaced))
                }
            }
        }
        .padding(20)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var discoverySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Local Wi-Fi Discovery (_macconnect._tcp)", systemImage: "bonjour")
                    .font(.headline)
                Spacer()
                Text(discoveryStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if coordinator.discoveredEndpoints.isEmpty {
                Text("No Android companion services advertising on the local subnet right now.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 6)
            } else {
                ForEach(coordinator.discoveredEndpoints) { endpoint in
                    HStack {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                        VStack(alignment: .leading) {
                            Text(endpoint.serviceName).font(.body.weight(.medium))
                            Text("\(endpoint.serviceType) (\(endpoint.domain))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(endpoint.interfaceName ?? "Wi-Fi")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(10)
                    .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var featureAvailabilityGrid: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Feature Availability")
                .font(.headline)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                ForEach(coordinator.featureIndicators) { feature in
                    HStack(spacing: 12) {
                        Image(systemName: feature.symbolName)
                            .font(.title3)
                            .foregroundStyle(feature.isAvailableNow ? Color.accentColor : Color.secondary)
                            .frame(width: 28)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(feature.title)
                                .font(.subheadline.weight(.semibold))
                            Text(feature.statusText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .padding(12)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    private var discoveryStatusText: String {
        switch coordinator.discoveryState {
        case .idle: return "Idle"
        case .browsing: return "Browsing…"
        case .localNetworkPermissionPending: return "Local Network Permission Needed"
        case .unavailable(let reason): return "Unavailable: \(reason)"
        case .failed(let reason): return "Failed: \(reason)"
        }
    }
}
