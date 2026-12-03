import SwiftUI

/// Dedicated native macOS Calls view (Phase 11).
/// Displays incoming/active call alerts, call history, privacy-respecting caller labels,
/// and honestly scopes call actions to Android capability level.
public struct CallsView: View {
    @Bindable public var coordinator: AppCoordinator

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    private var store: CallStore { coordinator.callStore }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerBar
            Divider()

            if !store.activeAlerts.isEmpty {
                activeAlertsSection
                Divider()
            }

            if store.calls.isEmpty {
                emptyState
            } else {
                callHistoryList
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var headerBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Calls")
                    .font(.title3.weight(.semibold))
                Text(capabilitySummaryText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if !store.calls.isEmpty {
                Button("Clear History") {
                    store.clearAll()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var capabilitySummaryText: String {
        if !coordinator.connectionState.isConnected {
            return "Disconnected • Connect your Android device to receive call alerts."
        }
        if coordinator.remoteCallNotificationsEnabled {
            return "Level 1 Call Alerts Active • Cellular audio forwarding is unsupported by Android."
        }
        return "Call Alerts Disabled on Android • Enable Call Alerts in the Android companion app."
    }

    private var activeAlertsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(store.activeAlerts) { call in
                HStack(spacing: 14) {
                    Image(systemName: call.state == .ringing ? "phone.arrow.down.left.fill" : "phone.fill")
                        .font(.title2)
                        .foregroundStyle(call.state == .ringing ? .green : .accentColor)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(call.displayCallerTitle)
                            .font(.headline)
                        HStack(spacing: 8) {
                            Text(call.state.displayName)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(call.state == .ringing ? .green : .secondary)
                            if let num = call.callerNumberMasked, call.callerDisplayName != nil {
                                Text(num)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text("• \(call.updatedAt.formatted(date: .omitted, time: .standard))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if call.capabilityLevel == .level1Notifications {
                            Text("Alert only — Answer/Decline controls require Android Dialer role.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    if call.capabilityLevel == .level2RoleGranted {
                        ForEach(call.supportedActions, id: \.self) { action in
                            Button(action.displayName) {
                                coordinator.sendCallAction(callId: call.callId, action: action)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(action == .decline || action == .end ? .red : .green)
                            .controlSize(.small)
                        }
                    }

                    Button("Dismiss Alert") {
                        store.dismissAlert(callId: call.callId)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(12)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var callHistoryList: some View {
        List(store.calls) { call in
            HStack(spacing: 12) {
                Image(systemName: iconForState(call.state))
                    .foregroundStyle(colorForState(call.state))
                    .frame(width: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(call.displayCallerTitle)
                        .font(.body.weight(.medium))
                    HStack(spacing: 8) {
                        Text(call.state.displayName)
                            .font(.caption)
                            .foregroundStyle(colorForState(call.state))
                        if let dur = call.durationSeconds, dur > 0 {
                            Text("• \(dur)s")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let num = call.callerNumberMasked, call.callerDisplayName != nil {
                            Text("• \(num)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Spacer()

                Text(call.updatedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
        }
        .listStyle(.inset)
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Call Events Yet", systemImage: "phone")
        } description: {
            Text("Incoming, active, ended, and missed call alerts from your paired Android device will appear here. Cellular call audio forwarding over Wi-Fi is unsupported by Android.")
                .frame(maxWidth: 420)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func iconForState(_ state: CallState) -> String {
        switch state {
        case .ringing: return "phone.arrow.down.left"
        case .active: return "phone.connection"
        case .ended: return "phone.down"
        case .missed: return "phone.arrow.down.left"
        }
    }

    private func colorForState(_ state: CallState) -> Color {
        switch state {
        case .ringing: return .green
        case .active: return .accentColor
        case .ended: return .secondary
        case .missed: return .red
        }
    }
}
