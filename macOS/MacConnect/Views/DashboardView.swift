import AppKit
import SwiftUI

/// Dashboard displaying real connection status, QR pairing, interactive approval, device info, and feature availability.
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

                if let pending = coordinator.pendingPairingApproval {
                    pendingApprovalCard(pending)
                }

                if let qrImage = coordinator.activeQRImage, let qrPayload = coordinator.activeQRPayload {
                    qrPairingCard(image: qrImage, payload: qrPayload)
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
                Text("Native macOS–Android Wi-Fi Companion (TLS 1.3 + Bonjour)")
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

    private func pendingApprovalCard(_ approval: PendingPairingApproval) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Confirm Pairing Request", systemImage: "checkmark.shield")
                .font(.headline)
            Text("Allow \(approval.deviceInfo.manufacturer) \(approval.deviceInfo.deviceName) (\(approval.deviceInfo.model), Android \(approval.deviceInfo.osVersion)) at \(approval.sourceIP) to pair? Device ID: \(approval.deviceIdPrefix)…")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button("Allow Device") {
                    coordinator.resolvePendingPairing(approved: true)
                }
                .buttonStyle(.borderedProminent)

                Button("Decline", role: .destructive) {
                    coordinator.resolvePendingPairing(approved: false)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(18)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.accentColor.opacity(0.35), lineWidth: 1)
        )
    }

    private func qrPairingCard(image: NSImage, payload: QRPayload) -> some View {
        HStack(alignment: .top, spacing: 20) {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 170, height: 170)
                .padding(8)
                .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 8) {
                Text("Scan with MacConnect Android Companion")
                    .font(.headline)
                Text("Endpoint: \(payload.ip):\(payload.port) • Expires in \(coordinator.qrSecondsRemaining)s")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("TLS Fingerprint: \(String(payload.certFingerprint.prefix(16)))…")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button("Refresh QR") {
                        coordinator.generatePairingQR()
                    }
                    .buttonStyle(.bordered)

                    if let json = coordinator.activeQRJSONString {
                        Button("Copy QR JSON (Manual Fallback)") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(json, forType: .string)
                        }
                        .buttonStyle(.bordered)
                    }

                    Button("Close") {
                        coordinator.clearQRDisplay()
                    }
                    .buttonStyle(.bordered)
                }
            }
            Spacer()
        }
        .padding(18)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var unpairedEmptyStateCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("No Phone Paired", systemImage: "iphone.slash")
                .font(.headline)

            Text("MacConnect has no paired Android device stored in macOS Keychain. Generate a short-lived TLS 1.3 QR challenge to pair your Android companion over Wi-Fi.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button {
                    coordinator.generatePairingQR()
                } label: {
                    Label("Pair Phone with QR Code", systemImage: "qrcode")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    if coordinator.isDiscovering {
                        coordinator.stopDiscovery()
                    } else {
                        coordinator.startDiscovery()
                    }
                } label: {
                    Label(
                        coordinator.isDiscovering ? "Stop Wi-Fi Scan" : "Scan Bonjour Wi-Fi",
                        systemImage: coordinator.isDiscovering ? "stop.fill" : "wifi"
                    )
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
                if coordinator.connectionState.isConnected {
                    Button("Disconnect") {
                        coordinator.disconnectSession()
                    }
                    .buttonStyle(.bordered)
                } else {
                    Button("Re-Pair QR") {
                        coordinator.generatePairingQR()
                    }
                    .buttonStyle(.bordered)
                }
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
                    Text("Latency (RTT)").foregroundStyle(.secondary)
                    Text(coordinator.lastHeartbeatRTTMs.map { "\($0) ms" } ?? "—")
                }
                GridRow {
                    Text("Last Sync").foregroundStyle(.secondary)
                    Text(coordinator.lastSyncDate?.formatted(date: .omitted, time: .standard) ?? "—")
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
                Label("Local Wi-Fi Discovery & TLS Listener (_macconnect._tcp)", systemImage: "bonjour")
                    .font(.headline)
                Spacer()
                Text(discoveryStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let port = coordinator.serverPort {
                Text("Mac TLS 1.3 endpoint active on port \(port) • Bonjour advertising enabled")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if coordinator.discoveredEndpoints.isEmpty {
                Text("No remote _macconnect._tcp services discovered on the subnet.")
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
