import Foundation
import Observation

/// `@MainActor @Observable` state machine for the Screen Mirroring feature (Phase 9).
///
/// Responsibilities:
/// - Enumerate ADB devices via `AdbController`.
/// - Manage `ScrcpyProcessManager` lifecycle (start / stop / reconnect).
/// - Persist user-chosen session configuration.
/// - Surface session log lines for the UI.
/// - Coordinate screenshot capture and recording.
@MainActor
@Observable
public final class ScreenMirrorStore {

    // MARK: - Session State

    public enum SessionState: Equatable {
        case idle
        case starting
        case running
        case stopping
        case failed(reason: String)
        case stopped
    }

    // MARK: - Properties

    /// Current mirroring session state.
    public private(set) var sessionState: SessionState = .idle

    /// All ADB devices visible at last refresh.
    public private(set) var devices: [AdbController.AdbDevice] = []

    /// Whether an ADB device list refresh is in progress.
    public private(set) var isRefreshingDevices: Bool = false

    /// Error message surfaced to the UI (non-fatal).
    public private(set) var lastError: String?

    /// Session log lines (most recent appended).
    public private(set) var sessionLog: [LogLine] = []

    /// The serial selected by the user. Defaults to the first available USB device.
    public var selectedSerial: String = ""

    /// User-editable session configuration.
    public var config: ScrcpySessionConfig = ScrcpySessionConfig()

    /// True while a screenshot capture is in progress.
    public private(set) var isCapturingScreenshot: Bool = false

    /// URL of the last captured screenshot (non-nil after first success).
    public private(set) var lastScreenshotURL: URL?

    /// True while screen recording is active.
    public private(set) var isRecording: Bool = false

    /// URL of the current or last recording file.
    public private(set) var currentRecordingURL: URL?

    // MARK: - Log Line

    public struct LogLine: Identifiable {
        public let id = UUID()
        public let text: String
        public let timestamp: Date
        public var source: Source

        public enum Source: Sendable { case scrcpy, system, error }
    }

    // MARK: - Convenience Alias

    public typealias ScrcpySessionConfig = ScrcpyProcessManager.ScrcpySessionConfig

    // MARK: - Private

    private let adb: AdbController
    private let processManager: ScrcpyProcessManager
    private let screenshotsDirectory: URL
    private let recordingsDirectory: URL
    private let logger: AppLogger

    // MARK: - Init

    public init(
        adbPath: String = "/opt/homebrew/bin/adb",
        scrcpyPath: String = "/opt/homebrew/bin/scrcpy",
        logger: AppLogger = AppLogger()
    ) {
        self.adb = AdbController(adbPath: adbPath)
        self.processManager = ScrcpyProcessManager(scrcpyPath: scrcpyPath, adbPath: adbPath)
        self.logger = logger

        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.screenshotsDirectory = documents.appendingPathComponent("MacConnect/Screenshots", isDirectory: true)
        self.recordingsDirectory = documents.appendingPathComponent("MacConnect/Recordings", isDirectory: true)

        // Wire process manager callbacks.
        processManager.onStateChange = { [weak self] newState in
            Task { @MainActor [weak self] in
                self?.handleProcessStateChange(newState)
            }
        }
        processManager.onLogLine = { [weak self] line in
            Task { @MainActor [weak self] in
                self?.appendLog(line, source: .scrcpy)
            }
        }

        // Ensure output directories exist.
        try? FileManager.default.createDirectory(at: screenshotsDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: recordingsDirectory, withIntermediateDirectories: true)
    }

    // MARK: - Device Enumeration

    /// Resolves the best exact ADB serial from `devices` given the previous `current` selection.
    /// - Preserves `current` if still present.
    /// - Automatically transitions between USB (`<id>`) and ADB-over-TLS (`adb-<id>-...._adb-tls-connect._tcp`).
    /// - Clears stale selections when no devices are present.
    public static func resolveSelectedSerial(
        current: String,
        in devices: [AdbController.AdbDevice]
    ) -> String {
        guard !devices.isEmpty else { return "" }
        if !current.isEmpty {
            if devices.contains(where: { $0.serial == current }) {
                return current
            }
            // Handle USB <-> _adb-tls-connect._tcp transition for the same hardware serial.
            if let tlsMatch = devices.first(where: {
                $0.serial.hasPrefix("adb-\(current)-") || current.hasPrefix("adb-\($0.serial)-")
            }) {
                return tlsMatch.serial
            }
        }
        return devices.first(where: { $0.transport == .usb })?.serial ?? devices[0].serial
    }

    /// Applies a refreshed ADB device list, updating `selectedSerial` if stale.
    public func applyDeviceList(_ found: [AdbController.AdbDevice]) {
        devices = found
        selectedSerial = Self.resolveSelectedSerial(current: selectedSerial, in: found)
        config.deviceSerial = selectedSerial
    }

    /// Refreshes the ADB device list and auto-selects a ready device if none or stale.
    public func refreshDevices() {
        guard !isRefreshingDevices else { return }
        isRefreshingDevices = true
        Task {
            defer { isRefreshingDevices = false }
            do {
                let found = try await adb.listDevices()
                applyDeviceList(found)
                appendLog("Device list refreshed: \(found.count) device(s) found.", source: .system)
            } catch {
                lastError = error.localizedDescription
                appendLog("Device refresh failed: \(error.localizedDescription)", source: .error)
            }
        }
    }

    // MARK: - Wireless ADB

    /// Switches the selected USB device to TCP/IP mode and immediately connects to it wirelessly.
    /// Requires the device to be reachable at `host`.
    public func connectWireless(host: String, port: Int = 5555) {
        guard !selectedSerial.isEmpty else {
            lastError = "No USB device selected for wireless ADB setup."
            return
        }
        Task {
            do {
                appendLog("Switching \(selectedSerial) to tcpip:\(port)…", source: .system)
                try await adb.enableTcpip(serial: selectedSerial, port: port)
                // Brief delay for the device to restart its ADB daemon in TCP mode.
                try await Task.sleep(for: .seconds(2))
                appendLog("Connecting to \(host):\(port)…", source: .system)
                let result = try await adb.connect(host: host, port: port)
                appendLog(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), source: .system)
                await refreshDevices()
            } catch {
                lastError = error.localizedDescription
                appendLog("Wireless ADB connect failed: \(error.localizedDescription)", source: .error)
            }
        }
    }

    /// Disconnects a TCP/IP ADB serial.
    public func disconnectWireless(serial: String) {
        Task {
            _ = try? await adb.disconnect(serial: serial)
            appendLog("Disconnected \(serial).", source: .system)
            await refreshDevices()
        }
    }

    // MARK: - Mirroring Session

    /// Starts a mirroring session using the current `config` and `selectedSerial`.
    public func startMirroring() {
        guard sessionState == .idle || sessionState == .stopped || isFailed else { return }

        guard !selectedSerial.isEmpty else {
            lastError = "No device selected. Refresh the device list and select a device."
            appendLog("Start failed: no device selected.", source: .error)
            return
        }

        guard FileManager.default.isExecutableFile(atPath: processManager.scrcpyPath) else {
            lastError = "scrcpy not found at \(processManager.scrcpyPath). Install it with: brew install scrcpy"
            appendLog("Start failed: scrcpy executable not found.", source: .error)
            return
        }
        guard FileManager.default.isExecutableFile(atPath: adb.adbPath) else {
            lastError = "adb not found at \(adb.adbPath). Install Android platform-tools or set ADB path in Settings."
            appendLog("Start failed: adb executable not found at \(adb.adbPath).", source: .error)
            return
        }

        sessionState = .starting
        lastError = nil
        processManager.reset()

        let requestedSerial = selectedSerial
        let baseConfig = config
        let useRecording = isRecording
        let recordingsDir = recordingsDirectory

        Task {
            // Re-verify live ADB devices so stale USB serials transition seamlessly to wireless/TLS serials.
            do {
                let liveDevices = try await adb.listDevices()
                applyDeviceList(liveDevices)
                if selectedSerial.isEmpty {
                    sessionState = .idle
                    lastError = "No ready ADB devices found. Connect your device via USB or wireless ADB."
                    appendLog("Start failed: no ready ADB devices found.", source: .error)
                    return
                }
                if selectedSerial != requestedSerial {
                    appendLog("Updated stale serial \(requestedSerial) → \(selectedSerial)", source: .system)
                }
            } catch {
                sessionState = .idle
                lastError = "ADB device check failed: \(error.localizedDescription)"
                appendLog("Start failed: \(error.localizedDescription)", source: .error)
                return
            }

            var sessionConfig = baseConfig
            sessionConfig.deviceSerial = selectedSerial
            if useRecording {
                let filename = "MacConnect_\(Int(Date().timeIntervalSince1970)).mp4"
                let url = recordingsDir.appendingPathComponent(filename)
                sessionConfig.recordPath = url.path
                currentRecordingURL = url
            } else {
                sessionConfig.recordPath = nil
            }

            appendLog("Starting scrcpy (serial: \(selectedSerial), bitrate: \(sessionConfig.videoBitRate / 1_000_000)M, maxFps: \(sessionConfig.maxFps))…", source: .system)
            logger.log(.info, category: "ScreenMirroring", "Session start requested for device id=\(selectedSerial.prefix(8))")

            processManager.start(config: sessionConfig)
        }
    }

    /// Stops the active mirroring session.
    public func stopMirroring() {
        guard sessionState == .running || sessionState == .starting else { return }
        sessionState = .stopping
        appendLog("Stopping mirroring session…", source: .system)
        processManager.stop()
    }

    /// Reconnects after a `.failed` or `.stopped` state without changing configuration.
    public func reconnect() {
        guard sessionState == .failed(reason: "") || sessionState == .stopped else {
            reconnectIfFailed()
            return
        }
        startMirroring()
    }

    // MARK: - Screenshot

    /// Captures a screenshot from the selected device via `adb exec-out screencap -p`.
    public func captureScreenshot() {
        guard !selectedSerial.isEmpty else {
            lastError = "No device selected for screenshot."
            return
        }
        isCapturingScreenshot = true
        Task {
            defer { isCapturingScreenshot = false }
            let filename = "Screenshot_\(Int(Date().timeIntervalSince1970)).png"
            let url = screenshotsDirectory.appendingPathComponent(filename)
            do {
                try await adb.screenshot(serial: selectedSerial, to: url)
                lastScreenshotURL = url
                appendLog("Screenshot saved: \(filename)", source: .system)
                logger.log(.info, category: "ScreenMirroring", "Screenshot captured, saved to Documents/MacConnect/Screenshots/")
            } catch {
                lastError = "Screenshot failed: \(error.localizedDescription)"
                appendLog("Screenshot failed: \(error.localizedDescription)", source: .error)
            }
        }
    }

    // MARK: - Recording Toggle

    /// Toggles screen recording on/off.
    /// Recording is embedded in the scrcpy session via `--record=<path>`.
    /// Starting/stopping requires restarting the scrcpy process.
    public func toggleRecording() {
        isRecording.toggle()
        if isRecording {
            appendLog("Recording will be enabled on next session start.", source: .system)
        } else {
            appendLog("Recording disabled.", source: .system)
            currentRecordingURL = nil
        }
    }

    // MARK: - Session Log

    public func clearLog() {
        sessionLog.removeAll()
    }

    // MARK: - Private Helpers

    private var isFailed: Bool {
        if case .failed = sessionState { return true }
        return false
    }

    private func reconnectIfFailed() {
        if isFailed || sessionState == .stopped {
            startMirroring()
        }
    }

    private func appendLog(_ text: String, source: LogLine.Source) {
        let entry = LogLine(text: text, timestamp: Date(), source: source)
        sessionLog.append(entry)
        // Keep the last 500 lines to avoid unbounded growth.
        if sessionLog.count > 500 {
            sessionLog.removeFirst(sessionLog.count - 500)
        }
    }

    private func handleProcessStateChange(_ newState: ScrcpyProcessManager.ProcessState) {
        switch newState {
        case .idle:
            sessionState = .idle
        case .starting:
            sessionState = .starting
        case .running:
            sessionState = .running
            appendLog("scrcpy window is active.", source: .system)
        case .stopping:
            sessionState = .stopping
        case .stopped(let code):
            sessionState = .stopped
            isRecording = false
            if code != 0 {
                appendLog("Session ended (exit \(code)).", source: .system)
            } else {
                appendLog("Session stopped cleanly.", source: .system)
            }
            logger.log(.info, category: "ScreenMirroring", "Session ended exit=\(code)")
        case .failed(let reason):
            sessionState = .failed(reason: reason)
            isRecording = false
            lastError = reason
            appendLog("Session failed: \(reason)", source: .error)
            logger.log(.error, category: "ScreenMirroring", "Session failed")
        }
    }
}
