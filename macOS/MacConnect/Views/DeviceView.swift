import SwiftUI

/// Native macOS Device Status, Battery & System Information view (Phase 10).
public struct DeviceView: View {
    @Bindable public var coordinator: AppCoordinator

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    private var store: DeviceStatusStore { coordinator.deviceStatusStore }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerSection
                batterySection
                connectionSection
                specificationsSection
            }
            .padding(20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 14) {
            Image(systemName: "iphone")
                .font(.system(size: 32))
                .foregroundStyle(coordinator.connectionState.isConnected ? Color.accentColor : Color.secondary)
                .frame(width: 48, height: 48)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))

            VStack(alignment: .leading, spacing: 3) {
                Text(displayDeviceTitle)
                    .font(.title2.weight(.semibold))
                Text(displaySubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            statusPill
        }
    }

    private var displayDeviceTitle: String {
        if let info = store.deviceInfo { return info.deviceName }
        if let paired = coordinator.pairedDevice { return paired.displayName }
        return "No Device Paired"
    }

    private var displaySubtitle: String {
        if let info = store.deviceInfo {
            return "\(info.manufacturer) \(info.model) • Android \(info.osVersion)"
        }
        if let paired = coordinator.pairedDevice {
            return "\(paired.manufacturer) \(paired.model) • Android \(paired.osVersion)"
        }
        return "Pair an Android device from the Dashboard to view live telemetry."
    }

    private var statusPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(coordinator.connectionState.label)
                .font(.caption.weight(.medium))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: Capsule())
    }

    private var statusColor: Color {
        switch coordinator.connectionState {
        case .connected: return .green
        case .discovering, .connectingTLS, .authenticating, .reconnecting: return .orange
        case .error: return .red
        case .unpaired, .disconnected, .revoked: return .secondary
        }
    }

    // MARK: - Battery & Power

    private var batterySection: some View {
        GroupBox("Battery & Power") {
            if let battery = store.battery {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 16) {
                        Image(systemName: batterySymbol(for: battery))
                            .font(.system(size: 30))
                            .foregroundStyle(batteryTint(for: battery))

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("\(battery.levelPercent)%")
                                    .font(.system(size: 28, weight: .bold, design: .rounded))
                                Text(battery.isCharging ? "Charging" : "Discharging")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(battery.isCharging ? .green : .secondary)
                            }
                            if battery.powerSaveMode {
                                Label("Battery Saver Active", systemImage: "leaf.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                        }

                        Spacer()

                        if store.isTelemetryStale() {
                            Label("Telemetry Stale", systemImage: "clock.badge.exclamationmark")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }

                    Divider()

                    Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                        GridRow {
                            metricRow(label: "Charge Source", value: battery.chargeSource.displayName)
                            metricRow(label: "Battery Health", value: battery.batteryHealth.displayName)
                        }
                        GridRow {
                            metricRow(
                                label: "Temperature",
                                value: battery.temperatureCelsius.map { String(format: "%.1f °C", $0) } ?? "Unavailable"
                            )
                            metricRow(
                                label: "Voltage",
                                value: battery.voltageMv.map { "\($0) mV" } ?? "Unavailable"
                            )
                        }
                        GridRow {
                            metricRow(label: "Wi-Fi", value: battery.wifiConnected ? "Connected" : "Disconnected")
                            metricRow(
                                label: "Signal",
                                value: battery.wifiRssiDbm.map { "\($0) dBm" } ?? "Unavailable"
                            )
                        }
                    }
                }
                .padding(8)
            } else {
                ContentUnavailableView {
                    Label("Battery Telemetry Unavailable", systemImage: "battery.0")
                } description: {
                    Text(coordinator.connectionState.isConnected
                         ? "Waiting for the first battery telemetry sample from Android…"
                         : "Connect your paired Android device to stream live battery telemetry.")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: - Connection Status

    private var connectionSection: some View {
        GroupBox("Connection & Synchronization") {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                    GridRow {
                        metricRow(label: "Session State", value: coordinator.connectionState.label)
                        metricRow(label: "ADB Transport", value: adbTransportDescription)
                    }
                    GridRow {
                        metricRow(
                            label: "Connection Duration",
                            value: store.formattedConnectionDuration(now: context.date)
                        )
                        metricRow(
                            label: "Last Sync",
                            value: (store.lastSyncDate ?? coordinator.lastSyncDate).map {
                                $0.formatted(date: .omitted, time: .standard)
                            } ?? "Never"
                        )
                    }
                    GridRow {
                        metricRow(
                            label: "Heartbeat RTT",
                            value: coordinator.lastHeartbeatRTTMs.map { "\($0) ms" } ?? "—"
                        )
                        metricRow(
                            label: "Reconnection",
                            value: reconnectionLabel
                        )
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var adbTransportDescription: String {
        let devices = coordinator.screenMirrorStore.devices
        if devices.isEmpty { return "Not Attached" }
        if devices.contains(where: { $0.transport == .usb }) {
            return "USB ADB"
        }
        return "Wireless TLS ADB"
    }

    private var reconnectionLabel: String {
        switch coordinator.connectionState {
        case .reconnecting(let attempt):
            return "Attempt #\(attempt)"
        case .connected:
            return "Healthy"
        case .disconnected:
            return "Standby"
        default:
            return coordinator.connectionState.label
        }
    }

    // MARK: - Device Specifications

    private var specificationsSection: some View {
        GroupBox("Device Specifications") {
            let manufacturer = store.deviceInfo?.manufacturer ?? coordinator.pairedDevice?.manufacturer ?? "Unavailable"
            let model = store.deviceInfo?.model ?? coordinator.pairedDevice?.model ?? "Unavailable"
            let osVersion = store.deviceInfo?.osVersion ?? coordinator.pairedDevice?.osVersion ?? "Unavailable"
            let apiLevelText = store.deviceInfo?.apiLevel.map { "API \($0)" } ?? "Unavailable"
            let deviceName = store.deviceInfo?.deviceName ?? coordinator.pairedDevice?.displayName ?? "Unavailable"
            let buildNumber = store.systemProfile?.buildNumber ?? "Unavailable"
            let securityPatch = store.systemProfile?.securityPatchLevel ?? "Unavailable"
            let resolution = store.systemProfile.map {
                "\($0.screenWidthPx) × \($0.screenHeightPx) px (\($0.screenDensityDpi) dpi)"
            } ?? "Unavailable"

            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                GridRow {
                    metricRow(label: "Device Name", value: deviceName)
                    metricRow(label: "Manufacturer", value: manufacturer)
                }
                GridRow {
                    metricRow(label: "Model", value: model)
                    metricRow(label: "Android Version", value: "\(osVersion) (\(apiLevelText))")
                }
                GridRow {
                    metricRow(label: "Build Number", value: buildNumber)
                    metricRow(label: "Security Patch", value: securityPatch)
                }
                GridRow {
                    metricRow(label: "Screen & Density", value: resolution)
                    metricRow(label: "Companion Version", value: store.deviceInfo?.appVersion ?? "Unavailable")
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Helpers

    private func metricRow(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.body.weight(.medium))
                .textSelection(.enabled)
        }
        .frame(minWidth: 180, alignment: .leading)
    }

    private func batterySymbol(for battery: BatteryTelemetryPayload) -> String {
        if battery.isCharging { return "battery.100.bolt" }
        switch battery.levelPercent {
        case 80...100: return "battery.100"
        case 55..<80: return "battery.75"
        case 30..<55: return "battery.50"
        case 15..<30: return "battery.25"
        default: return "battery.0"
        }
    }

    private func batteryTint(for battery: BatteryTelemetryPayload) -> Color {
        if battery.isCharging { return .green }
        if battery.levelPercent <= 15 { return .red }
        if battery.levelPercent <= 30 { return .orange }
        return .primary
    }
}
