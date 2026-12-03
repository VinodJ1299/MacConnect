import SwiftUI

/// Full-featured Screen Mirroring view for MacConnect Phase 9.
///
/// Layout:
/// - Left column: Device picker, connection controls, session configuration.
/// - Right column: Session log, action buttons (Screenshot, Record, Fullscreen).
/// - Bottom status bar: Session state indicator and device info.
public struct ScreenMirroringView: View {

    @Bindable public var coordinator: AppCoordinator
    @State private var wirelessHost: String = ""
    @State private var wirelessPort: String = "5555"
    @State private var showWirelessSheet: Bool = false
    @State private var showScreenshotRevealAlert: Bool = false
    @State private var showBitrateSlider: Bool = false

    private var store: ScreenMirrorStore { coordinator.screenMirrorStore }

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        HSplitView {
            controlsPanel
                .frame(minWidth: 280, idealWidth: 300, maxWidth: 340)

            logPanel
                .frame(minWidth: 300, maxWidth: .infinity)
        }
        .onAppear {
            store.refreshDevices()
        }
        .onChange(of: store.lastScreenshotURL) { _, newURL in
            if newURL != nil {
                showScreenshotRevealAlert = true
            }
        }
        .sheet(isPresented: $showWirelessSheet) {
            wirelessConnectSheet
        }
        .alert("Screenshot Saved", isPresented: $showScreenshotRevealAlert, presenting: store.lastScreenshotURL) { url in
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Button("OK", role: .cancel) { }
        } message: { url in
            Text("Saved to: \(url.lastPathComponent)")
        }
    }

    // MARK: - Controls Panel

    private var controlsPanel: some View {
        @Bindable var store = coordinator.screenMirrorStore
        return ScrollView {
            VStack(alignment: .leading, spacing: 16) {

                // ── Device Picker ──────────────────────────────────────────
                GroupBox {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Label("Connected Devices", systemImage: "iphone.and.arrow.forward")
                                .font(.headline)
                            Spacer()
                            Button {
                                store.refreshDevices()
                            } label: {
                                Label("Refresh", systemImage: "arrow.clockwise")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .disabled(store.isRefreshingDevices)
                            .help("Refresh ADB device list")

                            if store.isRefreshingDevices {
                                ProgressView().scaleEffect(0.6)
                            }
                        }

                        if store.devices.isEmpty {
                            Text("No devices found. Connect via USB or pair wirelessly.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Device", selection: $store.selectedSerial) {
                                ForEach(store.devices) { device in
                                    HStack {
                                        Image(systemName: device.transport == .usb
                                            ? "cable.connector.horizontal"
                                            : "wifi")
                                            .foregroundStyle(device.isReady ? .green : .orange)
                                        Text("\(device.model) (\(device.serial.prefix(16)))")
                                    }
                                    .tag(device.serial)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.menu)
                        }

                        Button {
                            showWirelessSheet = true
                        } label: {
                            Label("Connect Wirelessly…", systemImage: "wifi")
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                }

                // ── Session Controls ───────────────────────────────────────
                GroupBox {
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Button {
                                if store.sessionState == .running || store.sessionState == .starting {
                                    store.stopMirroring()
                                } else {
                                    store.startMirroring()
                                }
                            } label: {
                                Label(
                                    store.sessionState == .running ? "Stop Mirroring"
                                    : store.sessionState == .starting ? "Starting…"
                                    : store.sessionState == .stopping ? "Stopping…"
                                    : "Start Mirroring",
                                    systemImage: store.sessionState == .running ? "stop.fill"
                                        : "play.fill"
                                )
                                .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(store.sessionState == .running ? .red : .accentColor)
                            .disabled(
                                store.selectedSerial.isEmpty ||
                                store.sessionState == .starting ||
                                store.sessionState == .stopping
                            )
                        }

                        if case .failed(let reason) = store.sessionState {
                            HStack {
                                Image(systemName: "exclamationmark.triangle")
                                    .foregroundStyle(.red)
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.red)
                                    .lineLimit(2)
                                Spacer()
                                Button("Retry") { store.reconnect() }
                                    .buttonStyle(.borderless)
                                    .font(.caption)
                            }
                        }
                    }
                }

                // ── Video Quality ──────────────────────────────────────────
                GroupBox("Video Quality") {
                    VStack(alignment: .leading, spacing: 12) {

                        // Resolution
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Max Resolution")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(store.config.maxSize == 0
                                    ? "Device default"
                                    : "\(store.config.maxSize) px")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(store.config.maxSize) },
                                    set: { store.config.maxSize = Int($0) }
                                ),
                                in: 0...2160, step: 240
                            )
                            Text("0 = device default  |  1080 recommended")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }

                        // Bitrate
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Video Bitrate")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text("\(store.config.videoBitRate / 1_000_000) Mbps")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(store.config.videoBitRate) },
                                    set: { store.config.videoBitRate = Int($0) }
                                ),
                                in: 1_000_000...20_000_000, step: 1_000_000
                            )
                        }

                        // Frame rate
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Max Frame Rate")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(store.config.maxFps == 0
                                    ? "Unlimited"
                                    : "\(store.config.maxFps) fps")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Slider(
                                value: Binding(
                                    get: { Double(store.config.maxFps) },
                                    set: { store.config.maxFps = Int($0) }
                                ),
                                in: 0...120, step: 15
                            )
                        }
                    }
                }

                // ── Input Modes ────────────────────────────────────────────
                GroupBox("Input") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Keyboard", selection: $store.config.keyboardMode) {
                            ForEach(ScrcpyProcessManager.ScrcpySessionConfig.KeyboardMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)

                        Picker("Mouse", selection: $store.config.mouseMode) {
                            ForEach(ScrcpyProcessManager.ScrcpySessionConfig.MouseMode.allCases) { mode in
                                Text(mode.displayName).tag(mode)
                            }
                        }
                        .pickerStyle(.menu)
                    }
                }

                // ── Options ────────────────────────────────────────────────
                GroupBox("Options") {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle("Full Screen on Launch", isOn: $store.config.fullscreen)
                        Toggle("Keep Device Awake", isOn: $store.config.stayAwake)
                        Toggle("Disable Audio Forwarding", isOn: $store.config.noAudio)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }

                // ── Actions ────────────────────────────────────────────────
                GroupBox("Capture") {
                    VStack(spacing: 8) {
                        Button {
                            store.captureScreenshot()
                        } label: {
                            Label(
                                store.isCapturingScreenshot ? "Capturing…" : "Take Screenshot",
                                systemImage: "camera"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.selectedSerial.isEmpty || store.isCapturingScreenshot)

                        Button {
                            store.toggleRecording()
                        } label: {
                            Label(
                                store.isRecording ? "Stop Recording (next session)" : "Record Next Session",
                                systemImage: store.isRecording ? "record.circle.fill" : "record.circle"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(store.isRecording ? .red : .accentColor)

                        if let url = store.currentRecordingURL {
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([url])
                            } label: {
                                Label("Show Recording in Finder", systemImage: "doc.badge.arrow.up")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                if let err = store.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 4)
                }

                Spacer(minLength: 16)
            }
            .padding(14)
        }
    }

    // MARK: - Log Panel

    private var logPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label("Session Log", systemImage: "terminal")
                    .font(.headline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                Spacer()
                Text(sessionStateLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(sessionStateColor)
                    .padding(.horizontal, 14)
                Button("Clear") { store.clearLog() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .padding(.trailing, 14)
            }
            .background(Color(nsColor: .separatorColor).opacity(0.15))

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(store.sessionLog) { line in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(logTimeFormatter.string(from: line.timestamp))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.tertiary)
                                    .frame(width: 60, alignment: .leading)
                                Text(line.text)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(logColor(for: line.source))
                                    .textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 1)
                            .id(line.id)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .onChange(of: store.sessionLog.count) { _, _ in
                    if let last = store.sessionLog.last {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }

    // MARK: - Wireless Sheet

    private var wirelessConnectSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Connect Wirelessly via ADB")
                .font(.title3.bold())

            Text("Select the device to switch, then enter its IP address. The device must already be connected via USB.")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox("Device IP Address") {
                HStack {
                    TextField("192.168.1.x", text: $wirelessHost)
                        .textFieldStyle(.roundedBorder)
                    Text(":")
                    TextField("5555", text: $wirelessPort)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 70)
                }
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { showWirelessSheet = false }
                Button("Connect") {
                    let port = Int(wirelessPort) ?? 5555
                    store.connectWireless(host: wirelessHost, port: port)
                    showWirelessSheet = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(wirelessHost.isEmpty)
            }
        }
        .padding(24)
        .frame(minWidth: 380, maxWidth: 480)
    }

    // MARK: - Helpers

    private var sessionStateLabel: String {
        switch store.sessionState {
        case .idle: return "Idle"
        case .starting: return "Starting…"
        case .running: return "● Mirroring"
        case .stopping: return "Stopping…"
        case .stopped: return "Stopped"
        case .failed: return "Failed"
        }
    }

    private var sessionStateColor: Color {
        switch store.sessionState {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .failed: return .red
        default: return .secondary
        }
    }

    private func logColor(for source: ScreenMirrorStore.LogLine.Source) -> Color {
        switch source {
        case .scrcpy: return .primary
        case .system: return .secondary
        case .error: return .red
        }
    }

    private let logTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}
