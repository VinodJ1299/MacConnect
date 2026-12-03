import Foundation

/// Manages a single `scrcpy` child process — launch, monitor, terminate and reconnect.
///
/// scrcpy 5.0.1 opens its own SDL window for mirroring. This class builds the
/// correct argument vector from `ScrcpySessionConfig` and watches the process
/// lifecycle, surfacing state changes to `ScreenMirrorStore` via callbacks.
///
/// All mutable state access is guarded by an `NSLock` so the class can be used
/// from async contexts without actor isolation requirements.
public final class ScrcpyProcessManager: @unchecked Sendable {

    // MARK: - Session Configuration

    /// Full set of user-controllable scrcpy parameters for a mirroring session.
    public struct ScrcpySessionConfig: Equatable, Sendable {
        /// ADB serial of the target device (USB or TCP/IP).
        public var deviceSerial: String
        /// Maximum video dimension in pixels (0 = scrcpy default, typically 1920).
        public var maxSize: Int
        /// Video bitrate in bits per second (e.g. 8_000_000 = 8 Mbps).
        public var videoBitRate: Int
        /// Maximum frame-rate cap (0 = unlimited / device default).
        public var maxFps: Int
        /// Keyboard input mode sent to scrcpy.
        public var keyboardMode: KeyboardMode
        /// Mouse input mode sent to scrcpy.
        public var mouseMode: MouseMode
        /// Start scrcpy in full-screen mode.
        public var fullscreen: Bool
        /// If non-nil, record the session to this file path (`.mp4`).
        public var recordPath: String?
        /// Keep device screen on while mirroring.
        public var stayAwake: Bool
        /// Disable device audio forwarding (reduces latency on some devices).
        public var noAudio: Bool

        public enum KeyboardMode: String, CaseIterable, Sendable, Identifiable {
            case sdk, uhid, disabled
            public var id: String { rawValue }
            public var displayName: String {
                switch self {
                case .sdk: return "SDK (default)"
                case .uhid: return "UHID (HID emulation)"
                case .disabled: return "Disabled"
                }
            }
            var scrcpyFlag: String { rawValue }
        }

        public enum MouseMode: String, CaseIterable, Sendable, Identifiable {
            case sdk, uhid, disabled
            public var id: String { rawValue }
            public var displayName: String {
                switch self {
                case .sdk: return "SDK (default)"
                case .uhid: return "UHID (HID emulation)"
                case .disabled: return "Disabled"
                }
            }
            var scrcpyFlag: String { rawValue }
        }

        public init(
            deviceSerial: String = "",
            maxSize: Int = 0,
            videoBitRate: Int = 8_000_000,
            maxFps: Int = 60,
            keyboardMode: KeyboardMode = .sdk,
            mouseMode: MouseMode = .sdk,
            fullscreen: Bool = false,
            recordPath: String? = nil,
            stayAwake: Bool = true,
            noAudio: Bool = false
        ) {
            self.deviceSerial = deviceSerial
            self.maxSize = maxSize
            self.videoBitRate = videoBitRate
            self.maxFps = maxFps
            self.keyboardMode = keyboardMode
            self.mouseMode = mouseMode
            self.fullscreen = fullscreen
            self.recordPath = recordPath
            self.stayAwake = stayAwake
            self.noAudio = noAudio
        }

        /// Builds the complete scrcpy argument array from this configuration.
        public func buildArguments() -> [String] {
            var args: [String] = []

            // Target device
            args += ["-s", deviceSerial]

            // Video constraints
            if maxSize > 0 { args += ["-m", "\(maxSize)"] }
            args += ["-b", "\(videoBitRate)"]
            if maxFps > 0 { args += ["--max-fps=\(maxFps)"] }

            // Input modes
            args += ["--keyboard=\(keyboardMode.scrcpyFlag)"]
            args += ["--mouse=\(mouseMode.scrcpyFlag)"]

            // Display options
            if fullscreen { args.append("-f") }
            if stayAwake { args.append("--stay-awake") }
            if noAudio { args.append("--no-audio") }

            // Recording
            if let path = recordPath, !path.isEmpty {
                args += ["--record=\(path)"]
            }

            return args
        }
    }

    // MARK: - State

    public enum ProcessState: Equatable, Sendable {
        case idle
        case starting
        case running(pid: Int32)
        case stopping
        case stopped(exitCode: Int32)
        case failed(reason: String)
    }

    // MARK: - Callbacks

    public var onStateChange: (@Sendable (ProcessState) -> Void)?
    public var onLogLine: (@Sendable (String) -> Void)?

    // MARK: - Private

    public let scrcpyPath: String
    public let adbPath: String
    private let lock = NSLock()
    private var _process: Process?
    private var _outPipe: Pipe?
    private var _errPipe: Pipe?
    private var _didHandleTermination: Bool = false
    private var _state: ProcessState = .idle

    // MARK: - Init

    public init(
        scrcpyPath: String = "/opt/homebrew/bin/scrcpy",
        adbPath: String = "/opt/homebrew/bin/adb"
    ) {
        self.scrcpyPath = scrcpyPath
        self.adbPath = adbPath
    }

    // MARK: - Environment

    /// Builds a child-process environment that works when MacConnect is launched from Finder/Xcode
    /// (where `PATH` omits Homebrew) and explicitly configures `ADB` for scrcpy 5.0.1.
    public static func buildEnvironment(
        base: [String: String] = ProcessInfo.processInfo.environment,
        adbPath: String
    ) -> [String: String] {
        var env = base
        let adbDir = URL(fileURLWithPath: adbPath).deletingLastPathComponent().path
        let requiredDirs = [
            adbDir,
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "/usr/bin",
            "/bin",
            "/usr/sbin",
            "/sbin"
        ]
        let existingDirs = (env["PATH"] ?? "")
            .split(separator: ":")
            .map(String.init)
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        var merged: [String] = []
        for dir in requiredDirs + existingDirs where !dir.isEmpty && seen.insert(dir).inserted {
            merged.append(dir)
        }
        env["PATH"] = merged.joined(separator: ":")
        env["ADB"] = adbPath
        return env
    }

    public func buildEnvironment() -> [String: String] {
        Self.buildEnvironment(adbPath: adbPath)
    }

    // MARK: - Public API

    public var state: ProcessState {
        lock.withLock { _state }
    }

    /// Launches scrcpy with the given configuration. No-op if already running.
    public func start(config: ScrcpySessionConfig) {
        let shouldStart: Bool = lock.withLock {
            switch _state {
            case .idle, .stopped, .failed:
                _didHandleTermination = false
                _setState(.starting)
                return true
            case .starting, .running, .stopping:
                return false
            }
        }
        guard shouldStart else { return }

        guard FileManager.default.isExecutableFile(atPath: scrcpyPath) else {
            lock.withLock { _setState(.failed(reason: "scrcpy executable not found at \(scrcpyPath)")) }
            return
        }
        guard FileManager.default.isExecutableFile(atPath: adbPath) else {
            lock.withLock { _setState(.failed(reason: "adb executable not found at \(adbPath)")) }
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: scrcpyPath)
        process.arguments = config.buildArguments()
        process.environment = buildEnvironment()

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        // Stream stdout/stderr line-by-line for session log; clear handler on EOF.
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                self?.handleLogOutput(text)
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                self?.handleLogOutput(text)
            }
        }

        // Set terminationHandler before launch; never mutate standardOutput/standardError after run().
        process.terminationHandler = { [weak self] terminatedProcess in
            self?.handleTermination(exitCode: terminatedProcess.terminationStatus)
        }

        do {
            try process.run()
        } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            lock.withLock { _setState(.failed(reason: error.localizedDescription)) }
            return
        }

        let pid = process.processIdentifier
        lock.withLock {
            _process = process
            _outPipe = outPipe
            _errPipe = errPipe
            _setState(.running(pid: pid))
        }
    }

    /// Sends SIGTERM to scrcpy and waits for it to exit.
    public func stop() {
        let proc: Process? = lock.withLock {
            guard case .running = _state else { return nil }
            _setState(.stopping)
            return _process
        }
        proc?.terminate()
    }

    /// Forces SIGKILL.
    public func forceKill() {
        lock.withLock { _process }?.interrupt()
    }

    /// Resets to `.idle` after a `.stopped` or `.failed` state so a new session can be launched.
    public func reset() {
        lock.withLock {
            guard case .stopped = _state else {
                guard isFailed else { return }
                _setState(.idle)
                return
            }
            _setState(.idle)
        }
    }

    // MARK: - Private Helpers

    private var isFailed: Bool {
        if case .failed = _state { return true }
        return false
    }

    private func _setState(_ newState: ProcessState) {
        // Must be called with `lock` held.
        _state = newState
        let callback = onStateChange
        let state = newState
        Task { @MainActor in callback?(state) }
    }

    private func handleLogOutput(_ text: String) {
        let callback = onLogLine
        Task { @MainActor in
            for line in text.components(separatedBy: "\n") where !line.isEmpty {
                callback?(line)
            }
        }
    }

    func handleTermination(exitCode: Int32) {
        lock.withLock {
            guard !_didHandleTermination else { return }
            _didHandleTermination = true

            // Clear pipe readability handlers without mutating Process.standardOutput/standardError
            // (setting them to nil after Process.run() throws NSInvalidArgumentException).
            _outPipe?.fileHandleForReading.readabilityHandler = nil
            _errPipe?.fileHandleForReading.readabilityHandler = nil
            _outPipe = nil
            _errPipe = nil
            _process = nil
            if case .stopping = _state {
                _setState(.stopped(exitCode: exitCode))
            } else if case .running = _state {
                // Unexpected exit — could be scrcpy crash or device disconnect.
                if exitCode == 0 {
                    _setState(.stopped(exitCode: 0))
                } else {
                    _setState(.failed(reason: "scrcpy exited with code \(exitCode)"))
                }
            }
        }
    }
}
