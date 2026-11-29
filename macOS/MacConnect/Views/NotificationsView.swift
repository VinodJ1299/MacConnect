import SwiftUI

/// Live Android Notification Synchronization view with search, per-app filter policies, masking, dismiss, and conditional reply.
public struct NotificationsView: View {
    @Bindable public var coordinator: AppCoordinator
    @State private var replyDrafts: [String: String] = [:]
    @State private var showAppFilterPanel: Bool = false

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            headerCard
            filterToolbar

            if showAppFilterPanel {
                appFilterPanel
            }

            if coordinator.connectionState.isConnected && !coordinator.remoteNotificationSyncEnabled {
                androidPermissionWarningBanner
            }

            notificationListContent
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task {
            await coordinator.refreshSystemNotificationPermission()
        }
    }

    private var headerCard: some View {
        HStack(alignment: .center, spacing: 16) {
            Image(systemName: "bell.badge.fill")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(.tint)
                .frame(width: 48, height: 48)
                .background(.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("Notifications")
                        .font(.title2.bold())
                    Text("\(coordinator.notificationStore.notifications.count) active")
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(.quaternary.opacity(0.6), in: Capsule())
                }
                Text(syncSubtitleText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 6) {
                HStack(spacing: 8) {
                    if coordinator.systemNotificationAuthStatus == .notDetermined || coordinator.systemNotificationAuthStatus == .denied {
                        Button("Enable Mac Alerts") {
                            Task {
                                await coordinator.requestSystemNotificationPermission()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Text(coordinator.systemNotificationAuthStatus.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if !coordinator.notificationStore.notifications.isEmpty {
                        Button("Mark All Read") {
                            coordinator.notificationStore.markAllRead()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                if let lastSync = coordinator.lastSyncDate {
                    Text("Last sync \(lastSync.formatted(date: .omitted, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(16)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var filterToolbar: some View {
        @Bindable var store = coordinator.notificationStore
        return HStack(spacing: 12) {
            TextField("Search app, title, or message…", text: $store.searchQuery)
                .textFieldStyle(.roundedBorder)

            Picker("App", selection: $store.selectedPackageFilter) {
                Text("All Apps").tag(String?.none)
                ForEach(coordinator.notificationStore.knownApps.filter { $0.activeCount > 0 }) { app in
                    Text("\(app.appName) (\(app.activeCount))").tag(Optional(app.packageName))
                }
            }
            .frame(maxWidth: 210)

            Toggle("Mask Sensitive Content", isOn: Binding(
                get: { coordinator.notificationStore.filterPolicy.maskSensitiveContent },
                set: { coordinator.setMaskSensitiveNotifications($0) }
            ))
            .toggleStyle(.switch)

            Button {
                showAppFilterPanel.toggle()
            } label: {
                Label(
                    "App Rules (\(coordinator.notificationStore.filterPolicy.packages.count))",
                    systemImage: "line.3.horizontal.decrease.circle"
                )
            }
            .buttonStyle(.bordered)
        }
    }

    private var appFilterPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Per-App Notification Filter Policy")
                    .font(.headline)
                Spacer()
                Picker("Mode", selection: Binding(
                    get: { coordinator.notificationStore.filterPolicy.mode },
                    set: { coordinator.setNotificationFilterMode($0) }
                )) {
                    ForEach(NotificationFilterMode.allCases, id: \.self) { mode in
                        Text(mode.displayTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 360)
            }

            if coordinator.notificationStore.knownApps.isEmpty {
                Text("Apps appear here as notifications arrive from your Android device.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                FlowLayoutChips(apps: coordinator.notificationStore.knownApps) { pkg in
                    coordinator.toggleMutedPackage(pkg)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var androidPermissionWarningBanner: some View {
        HStack(spacing: 12) {
            Image(systemName: "exclamationmark.shield")
                .foregroundStyle(.orange)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("Android Notification Access Disabled")
                    .font(.subheadline.weight(.semibold))
                Text("Open MacConnect Companion on \(coordinator.pairedDevice?.displayName ?? "your phone") and grant Notification Access under Status / Permissions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(Color.orange.opacity(0.30), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var notificationListContent: some View {
        let items = coordinator.notificationStore.filteredNotifications
        if items.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: coordinator.connectionState.isConnected ? "bell.slash" : "iphone.slash")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text(emptyStateTitle)
                    .font(.headline)
                Text(emptyStateSubtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else {
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(items) { item in
                        notificationCard(item)
                    }
                }
            }
        }
    }

    private func notificationCard(_ item: SyncedNotificationItem) -> some View {
        let note = item.payload
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(note.appName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)

                Text(note.packageName)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)

                if note.isOngoing {
                    Text("Ongoing")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.15), in: Capsule())
                }

                if note.isSensitiveRedacted {
                    Label("Protected", systemImage: "lock.fill")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.16), in: Capsule())
                }

                Spacer()

                Text(Date(timeIntervalSince1970: TimeInterval(note.postTimeMs) / 1000.0).formatted(date: .omitted, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Button {
                    coordinator.toggleMutedPackage(note.packageName)
                } label: {
                    Image(systemName: "bell.slash")
                }
                .buttonStyle(.borderless)
                .help("Mute notifications from \(note.appName)")

                if note.isClearable {
                    Button {
                        coordinator.dismissRemoteNotification(item)
                    } label: {
                        Image(systemName: "xmark.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(!coordinator.connectionState.isConnected || item.isDismissing)
                    .help("Dismiss notification on Android device")
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(note.title)
                    .font(.headline)
                    .lineLimit(2)
                if !note.body.isEmpty {
                    Text(note.body)
                        .font(.body)
                        .foregroundStyle(note.isSensitiveRedacted ? .secondary : .primary)
                        .textSelection(.enabled)
                }
            }

            if coordinator.connectionState.isConnected && !item.replyActions.isEmpty {
                ForEach(item.replyActions) { action in
                    replyRow(item: item, action: action)
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(item.isRead ? Color.clear : Color.accentColor.opacity(0.25), lineWidth: 1)
        )
        .onAppear {
            coordinator.notificationStore.markRead(notificationKey: item.id)
        }
    }

    private func replyRow(item: SyncedNotificationItem, action: NotificationActionPayload) -> some View {
        let key = "\(item.id)|\(action.actionId)"
        let draftBinding = Binding<String>(
            get: { replyDrafts[key] ?? "" },
            set: { replyDrafts[key] = $0 }
        )

        return HStack(spacing: 8) {
            TextField(action.remoteInputLabel ?? action.title, text: draftBinding)
                .textFieldStyle(.roundedBorder)
            Button("Send") {
                let text = (replyDrafts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                coordinator.sendNotificationReply(item, action: action, replyText: text)
                replyDrafts[key] = ""
            }
            .buttonStyle(.borderedProminent)
            .disabled((replyDrafts[key] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private var syncSubtitleText: String {
        if let paired = coordinator.pairedDevice {
            return coordinator.connectionState.isConnected
                ? "Live TLS 1.3 WebSocket sync with \(paired.displayName)"
                : "Paired with \(paired.displayName) • \(coordinator.connectionState.label)"
        }
        return "Pair an Android phone on the Dashboard to receive live notifications"
    }

    private var emptyStateTitle: String {
        if coordinator.pairedDevice == nil {
            return "No Paired Device"
        }
        if !coordinator.notificationStore.searchQuery.isEmpty || coordinator.notificationStore.selectedPackageFilter != nil {
            return "No Matching Notifications"
        }
        return coordinator.connectionState.isConnected ? "All Caught Up" : "Waiting for Phone Connection"
    }

    private var emptyStateSubtitle: String {
        if coordinator.pairedDevice == nil {
            return "Generate a QR code on the Dashboard and scan it from MacConnect Companion to authorize notification sync."
        }
        if !coordinator.notificationStore.searchQuery.isEmpty || coordinator.notificationStore.selectedPackageFilter != nil {
            return "Try clearing your search query or switching the app filter back to All Apps."
        }
        return coordinator.connectionState.isConnected
            ? "New notifications posted on your Android phone will appear here in real time. Android 15+ OTP notifications stay redacted."
            : "Notifications will synchronize automatically once the authenticated Wi-Fi session reconnects."
    }
}

private struct FlowLayoutChips: View {
    let apps: [NotificationAppSummary]
    let onToggle: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(apps) { app in
                    Button {
                        onToggle(app.packageName)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: app.isMuted ? "speaker.slash.fill" : "checkmark.circle.fill")
                                .foregroundStyle(app.isMuted ? .orange : .green)
                            Text(app.appName)
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.quaternary.opacity(0.5), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
