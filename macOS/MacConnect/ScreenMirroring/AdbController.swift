import Foundation

/// Lightweight ADB wrapper that runs short-lived `adb` subcommands and returns their output.
/// All process creation is performed off the MainActor; callers marshal results back themselves.
public final class AdbController: Sendable {

    // MARK: - Types

    /// A connected ADB device as reported by `adb devices -l`.
    public struct AdbDevice: Identifiable, Equatable, Sendable {
        /// Exact ADB serial (`1e56379abb09`, `host:port`, or `adb-..._adb-tls-connect._tcp`).
        public let serial: String
        /// Whether the device is fully authorised (`device`) vs. `offline`/`unauthorized`.
        public let isReady: Bool
        /// Human-readable product model, e.g. `23076RN4BI`.
        public let model: String
        /// Transport type (`usb` or `tcpip` including `_adb-tls-connect._tcp`).
        public let transport: Transport
        /// Optional ADB transport ID (e.g. `"31"`).
        public let transportId: String?

        public var id: String { serial }

        public enum Transport: String, Sendable { case usb, tcpip }

        public init(
            serial: String,
            isReady: Bool,
            model: String,
            transport: Transport? = nil,
            transportId: String? = nil
        ) {
            self.serial = serial
            self.isReady = isReady
            self.model = model
            self.transport = transport ?? ((serial.contains(":") || serial.contains("._adb")) ? .tcpip : .usb)
            self.transportId = transportId
        }
    }

    /// Result of a short-lived ADB command.
    public struct CommandResult: Sendable {
        public let exitCode: Int32
        public let stdout: String
        public let stderr: String
        public let stdoutData: Data
        public var succeeded: Bool { exitCode == 0 }

        public init(exitCode: Int32, stdout: String, stderr: String, stdoutData: Data = Data()) {
            self.exitCode = exitCode
            self.stdout = stdout
            self.stderr = stderr
            self.stdoutData = stdoutData
        }
    }

    // MARK: - Init

    public let adbPath: String

    public init(adbPath: String = "/opt/homebrew/bin/adb") {
        self.adbPath = adbPath
    }

    // MARK: - Device Listing

    /// Returns all currently visible ADB devices by running `adb devices -l`.
    public func listDevices() async throws -> [AdbDevice] {
        let result = try await run(args: ["devices", "-l"])
        return parseDeviceList(result.stdout)
    }

    func parseDeviceList(_ raw: String) -> [AdbDevice] {
        var devices: [AdbDevice] = []
        for line in raw.components(separatedBy: "\n").dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard parts.count >= 2 else { continue }
            let serial = parts[0]
            let state = parts[1]
            guard state == "device" else { continue }
            // Extract `model:<value>`, `transport_id:<value>`, and `usb:<value>` from metadata tokens.
            var model = serial
            var transportId: String?
            var hasUsbToken = false
            for token in parts.dropFirst(2) {
                if token.hasPrefix("model:") {
                    model = String(token.dropFirst("model:".count))
                } else if token.hasPrefix("transport_id:") {
                    transportId = String(token.dropFirst("transport_id:".count))
                } else if token.hasPrefix("usb:") {
                    hasUsbToken = true
                }
            }
            let isTcpip = serial.contains(":") || serial.contains("._adb") || !hasUsbToken
            devices.append(
                AdbDevice(
                    serial: serial,
                    isReady: true,
                    model: model,
                    transport: isTcpip ? .tcpip : .usb,
                    transportId: transportId
                )
            )
        }
        return devices
    }

    // MARK: - Wireless ADB

    /// Switches the device over to TCP/IP mode on the given port.
    @discardableResult
    public func enableTcpip(serial: String, port: Int = 5555) async throws -> CommandResult {
        try await run(args: ["-s", serial, "tcpip", "\(port)"])
    }

    /// Connects to a TCP/IP ADB target (`host:port`).
    @discardableResult
    public func connect(host: String, port: Int = 5555) async throws -> CommandResult {
        try await run(args: ["connect", "\(host):\(port)"])
    }

    /// Disconnects a TCP/IP ADB target.
    @discardableResult
    public func disconnect(serial: String) async throws -> CommandResult {
        try await run(args: ["disconnect", serial])
    }

    // MARK: - Screenshot

    /// Verifies that raw bytes begin with the standard 8-byte PNG signature.
    public static func isValidPNGData(_ data: Data) -> Bool {
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard data.count >= pngSignature.count else { return false }
        return data.prefix(pngSignature.count).elementsEqual(pngSignature)
    }

    /// Captures a screenshot from the device and saves it to `destinationURL` (PNG).
    /// Uses `adb exec-out screencap -p` which streams raw binary PNG bytes directly.
    public func screenshot(serial: String, to destinationURL: URL) async throws {
        let result = try await run(args: ["-s", serial, "exec-out", "screencap", "-p"])
        guard result.succeeded, Self.isValidPNGData(result.stdoutData) else {
            throw AdbError.commandFailed("screencap failed or returned invalid PNG: \(result.stderr)")
        }
        try result.stdoutData.write(to: destinationURL, options: .atomic)
    }

    // MARK: - Screen Record (via scrcpy --record flag)
    // Screen recording is initiated through ScrcpyProcessManager with --record=<path>.

    // MARK: - Generic Command Runner

    /// Runs an arbitrary `adb` subcommand and returns its output synchronously on a background thread.
    public func run(args: [String]) async throws -> CommandResult {
        try await Task.detached(priority: .userInitiated) {
            try self.runSync(args: args)
        }.value
    }

    private func runSync(args: [String]) throws -> CommandResult {
        guard FileManager.default.isExecutableFile(atPath: self.adbPath) else {
            throw AdbError.executableNotFound(self.adbPath)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: self.adbPath)
        process.arguments = args
        process.environment = ScrcpyProcessManager.buildEnvironment(adbPath: self.adbPath)

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""

        return CommandResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr, stdoutData: outData)
    }

    // MARK: - Errors

    public enum AdbError: Error, LocalizedError {
        case commandFailed(String)
        case executableNotFound(String)

        public var errorDescription: String? {
            switch self {
            case .commandFailed(let msg): return "ADB command failed: \(msg)"
            case .executableNotFound(let path): return "ADB executable not found at \(path)"
            }
        }
    }
}
