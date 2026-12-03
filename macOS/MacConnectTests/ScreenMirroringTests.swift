import XCTest
@testable import MacConnect

final class ScreenMirroringTests: XCTestCase {

    // MARK: - ScrcpySessionConfig argument building

    func testDefaultConfigBuildsMinimalArguments() {
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "1e56379abb09"
        config.maxSize = 0            // should be omitted
        config.videoBitRate = 8_000_000
        config.maxFps = 60
        config.keyboardMode = .sdk
        config.mouseMode = .sdk
        config.fullscreen = false
        config.stayAwake = true
        config.noAudio = false
        config.recordPath = nil

        let args = config.buildArguments()

        XCTAssertEqual(args[0], "-s")
        XCTAssertEqual(args[1], "1e56379abb09")
        XCTAssertFalse(args.contains("-m"), "maxSize=0 should not produce -m flag")
        XCTAssertTrue(args.contains("-b"))
        XCTAssertTrue(args.contains("8000000"))
        XCTAssertTrue(args.contains("--max-fps=60"))
        XCTAssertTrue(args.contains("--keyboard=sdk"))
        XCTAssertTrue(args.contains("--mouse=sdk"))
        XCTAssertFalse(args.contains("-f"), "fullscreen=false should not produce -f")
        XCTAssertTrue(args.contains("--stay-awake"))
        XCTAssertFalse(args.contains("--no-audio"))
        XCTAssertFalse(args.contains(where: { $0.hasPrefix("--record") }))
    }

    func testFullscreenNoAudioRecordingArguments() {
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "192.168.1.5:5555"
        config.maxSize = 1080
        config.videoBitRate = 4_000_000
        config.maxFps = 30
        config.keyboardMode = .uhid
        config.mouseMode = .disabled
        config.fullscreen = true
        config.stayAwake = false
        config.noAudio = true
        config.recordPath = "/tmp/session.mp4"

        let args = config.buildArguments()

        XCTAssertEqual(args[1], "192.168.1.5:5555")
        XCTAssertTrue(args.contains("-m"))
        XCTAssertTrue(args.contains("1080"))
        XCTAssertTrue(args.contains("4000000"))
        XCTAssertTrue(args.contains("--max-fps=30"))
        XCTAssertTrue(args.contains("--keyboard=uhid"))
        XCTAssertTrue(args.contains("--mouse=disabled"))
        XCTAssertTrue(args.contains("-f"))
        XCTAssertFalse(args.contains("--stay-awake"))
        XCTAssertTrue(args.contains("--no-audio"))
        XCTAssertTrue(args.contains("--record=/tmp/session.mp4"))
    }

    func testMaxFpsZeroOmitsFpsFlag() {
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "serial"
        config.maxFps = 0
        let args = config.buildArguments()
        XCTAssertFalse(args.contains(where: { $0.hasPrefix("--max-fps") }), "maxFps=0 should omit --max-fps flag")
    }

    func testEmptyRecordPathOmitsRecordFlag() {
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "serial"
        config.recordPath = ""
        let args = config.buildArguments()
        XCTAssertFalse(args.contains(where: { $0.hasPrefix("--record") }))
    }

    // MARK: - AdbController device list parsing

    func testAdbDeviceListParsesUsbAndTcpipDevices() {
        // Simulate `adb devices -l` output with one USB and one TCP/IP device.
        let raw = """
List of devices attached
1e56379abb09           device usb:17825792X product:sky_in model:23076RN4BI device:sky transport_id:22
192.168.1.5:5555       device product:walleye model:Pixel_2 device:walleye transport_id:23
unauthorized123        unauthorized

"""
        // Access the parsing helper by subclassing with a testable accessor.
        let adb = AdbController(adbPath: "/usr/bin/false")
        let devices = adb.parseDeviceListForTest(raw)

        XCTAssertEqual(devices.count, 2, "Should parse exactly 2 ready devices (unauthorized excluded)")

        let usb = devices.first(where: { $0.serial == "1e56379abb09" })
        XCTAssertNotNil(usb)
        XCTAssertEqual(usb?.model, "23076RN4BI")
        XCTAssertEqual(usb?.transport, .usb)
        XCTAssertTrue(usb?.isReady ?? false)

        let tcp = devices.first(where: { $0.serial == "192.168.1.5:5555" })
        XCTAssertNotNil(tcp)
        XCTAssertEqual(tcp?.transport, .tcpip)
        XCTAssertEqual(tcp?.model, "Pixel_2")
    }

    func testEmptyDeviceListReturnsEmpty() {
        let raw = "List of devices attached\n"
        let adb = AdbController(adbPath: "/usr/bin/false")
        let devices = adb.parseDeviceListForTest(raw)
        XCTAssertTrue(devices.isEmpty)
    }

    // MARK: - ScreenMirrorStore state machine

    @MainActor
    func testStoreInitialisesIdle() {
        let store = ScreenMirrorStore(adbPath: "/usr/bin/false", scrcpyPath: "/usr/bin/false")
        XCTAssertEqual(store.sessionState, .idle)
        XCTAssertTrue(store.devices.isEmpty)
        XCTAssertNil(store.lastError)
        XCTAssertFalse(store.isRecording)
        XCTAssertFalse(store.isCapturingScreenshot)
    }

    @MainActor
    func testStartMirroringFailsWhenNoSerialSelected() {
        let store = ScreenMirrorStore(adbPath: "/usr/bin/false", scrcpyPath: "/usr/bin/false")
        store.selectedSerial = ""
        store.startMirroring()
        // Store should NOT transition to .starting because no serial is set.
        XCTAssertEqual(store.sessionState, .idle)
        XCTAssertNotNil(store.lastError)
    }

    @MainActor
    func testStartMirroringFailsWhenScrcpyMissing() {
        let store = ScreenMirrorStore(
            adbPath: "/usr/bin/false",
            scrcpyPath: "/nonexistent/scrcpy"
        )
        store.selectedSerial = "dummy_serial"
        store.startMirroring()
        // scrcpy executable does not exist at that path AND the Homebrew default.
        // State should reflect failure (may stay idle or move to failed).
        // Acceptable states: .idle (pre-launch guard) or .failed
        let isAcceptable = store.sessionState == .idle || {
            if case .failed = store.sessionState { return true }
            return false
        }()
        XCTAssertTrue(isAcceptable, "Expected .idle or .failed but got \(store.sessionState)")
        XCTAssertNotNil(store.lastError)
    }

    @MainActor
    func testToggleRecordingSetsFlag() {
        let store = ScreenMirrorStore(adbPath: "/usr/bin/false", scrcpyPath: "/usr/bin/false")
        XCTAssertFalse(store.isRecording)
        store.toggleRecording()
        XCTAssertTrue(store.isRecording)
        store.toggleRecording()
        XCTAssertFalse(store.isRecording)
    }

    @MainActor
    func testClearLogEmptiesSessionLog() {
        let store = ScreenMirrorStore(adbPath: "/usr/bin/false", scrcpyPath: "/usr/bin/false")
        store.selectedSerial = ""
        store.startMirroring() // generates one error log line
        XCTAssertFalse(store.sessionLog.isEmpty)
        store.clearLog()
        XCTAssertTrue(store.sessionLog.isEmpty)
    }

    // MARK: - ScrcpyProcessManager state

    func testProcessManagerInitialisedIdle() {
        let manager = ScrcpyProcessManager(scrcpyPath: "/usr/bin/false")
        XCTAssertEqual(manager.state, .idle)
    }

    func testProcessManagerFailsOnInvalidExecutable() {
        let manager = ScrcpyProcessManager(scrcpyPath: "/nonexistent/scrcpy_binary_xyz")
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "dummy"
        manager.start(config: config)
        // The process launch should fail because the executable doesn't exist.
        // Allow a brief spin for the state to propagate.
        let deadline = Date().addingTimeInterval(1.0)
        while manager.state == .starting && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        // State should be .failed (launch error) or still .starting if timing tight.
        switch manager.state {
        case .failed:
            break // expected
        case .starting:
            break // acceptable if system hasn't propagated yet
        default:
            XCTFail("Unexpected state \(manager.state) for missing executable")
        }
    }

    func testProcessManagerHandlesCleanTerminationWithoutCrashing() {
        let manager = ScrcpyProcessManager(scrcpyPath: "/usr/bin/true")
        let terminated = expectation(description: "Process terminates cleanly with exit 0")
        manager.onStateChange = { state in
            if state == .stopped(exitCode: 0) {
                terminated.fulfill()
            }
        }
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "dummy"
        manager.start(config: config)
        wait(for: [terminated], timeout: 3.0)
        XCTAssertEqual(manager.state, .stopped(exitCode: 0))
    }

    func testProcessManagerHandlesNonZeroTerminationWithoutCrashing() {
        let manager = ScrcpyProcessManager(scrcpyPath: "/usr/bin/false")
        let failed = expectation(description: "Process terminates with non-zero exit")
        manager.onStateChange = { state in
            if case .failed = state {
                failed.fulfill()
            }
        }
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "dummy"
        manager.start(config: config)
        wait(for: [failed], timeout: 3.0)
        if case .failed = manager.state {
            // expected
        } else {
            XCTFail("Expected .failed state, got \(manager.state)")
        }
    }

    func testProcessManagerStopTerminatesRunningProcessAndAllowsRestart() {
        // `/bin/sleep` ignores extra scrcpy flags? No, `/bin/sleep` rejects `-s` etc.,
        // so use `/bin/cat` with no arguments? Wait: cat with scrcpy flags exits 1.
        // `/usr/bin/env` with `sleep`? `ScrcpySessionConfig` passes `-s dummy ...`.
        // `/bin/sh` exits on `-s`? Actually `/bin/sh -s ...` reads from stdin and blocks until SIGTERM!
        let manager = ScrcpyProcessManager(scrcpyPath: "/bin/sh")
        let running = expectation(description: "Process is running")
        let stopped = expectation(description: "Process stopped after stop()")
        manager.onStateChange = { state in
            switch state {
            case .running:
                running.fulfill()
            case .stopped:
                stopped.fulfill()
            default:
                break
            }
        }
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "dummy"
        manager.start(config: config)
        wait(for: [running], timeout: 3.0)

        manager.stop()
        wait(for: [stopped], timeout: 3.0)
        if case .stopped = manager.state {
            // expected; also verify start() is allowed again after stopped
            manager.reset()
            XCTAssertEqual(manager.state, .idle)
        } else {
            XCTFail("Expected .stopped state, got \(manager.state)")
        }
    }

    func testProcessManagerFailsWhenAdbMissing() {
        let manager = ScrcpyProcessManager(
            scrcpyPath: "/usr/bin/true",
            adbPath: "/nonexistent/adb_binary_xyz"
        )
        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "dummy"
        manager.start(config: config)
        if case .failed(let reason) = manager.state {
            XCTAssertTrue(reason.contains("adb executable not found"), "Unexpected reason: \(reason)")
        } else {
            XCTFail("Expected .failed state when ADB is missing, got \(manager.state)")
        }
    }

    @MainActor
    func testStoreStartMirroringFailsWhenAdbMissing() {
        let store = ScreenMirrorStore(
            adbPath: "/nonexistent/adb_binary_xyz",
            scrcpyPath: "/usr/bin/true"
        )
        store.selectedSerial = "dummy_serial"
        store.startMirroring()
        XCTAssertEqual(store.sessionState, .idle)
        XCTAssertNotNil(store.lastError)
        XCTAssertTrue(store.lastError?.contains("adb not found") ?? false)
    }

    func testEnvironmentIncludesHomebrewAndSystemPathAndExplicitAdb() {
        // Simulate GUI app launch where Terminal's PATH is absent.
        let env = ScrcpyProcessManager.buildEnvironment(
            base: ["PATH": "/usr/bin:/bin"],
            adbPath: "/opt/homebrew/bin/adb"
        )
        XCTAssertEqual(env["ADB"], "/opt/homebrew/bin/adb")
        let pathComponents = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        XCTAssertTrue(pathComponents.contains("/opt/homebrew/bin"))
        XCTAssertTrue(pathComponents.contains("/usr/bin"))
        XCTAssertTrue(pathComponents.contains("/bin"))
        XCTAssertTrue(pathComponents.contains("/usr/sbin"))
        XCTAssertTrue(pathComponents.contains("/sbin"))
    }

    func testScrcpyProcessReceivesAdbAndPathEnvironment() throws {
        // Create a temporary executable script that ignores scrcpy flags and prints ADB & PATH.
        final class LinesBox: @unchecked Sendable {
            private let lock = NSLock()
            var lines: [String] = []
            func append(_ line: String) { lock.withLock { lines.append(line) } }
            func snapshot() -> [String] { lock.withLock { lines } }
        }

        let scriptURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macconnect_env_test_\(UUID().uuidString).sh")
        let script = "#!/bin/sh\necho \"ADB=$ADB\"\necho \"PATH=$PATH\"\n"
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let manager = ScrcpyProcessManager(
            scrcpyPath: scriptURL.path,
            adbPath: "/usr/bin/true"
        )
        let terminated = expectation(description: "env script completes")
        let box = LinesBox()

        manager.onLogLine = { line in
            box.append(line)
        }
        manager.onStateChange = { state in
            if state == .stopped(exitCode: 0) {
                terminated.fulfill()
            }
        }

        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "dummy"
        manager.start(config: config)
        wait(for: [terminated], timeout: 3.0)

        // Allow MainActor log delivery to flush.
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        let lines = box.snapshot()
        XCTAssertTrue(lines.contains("ADB=/usr/bin/true"), "Expected ADB env in child process: \(lines)")
        let pathLine = lines.first(where: { $0.hasPrefix("PATH=") }) ?? ""
        XCTAssertTrue(pathLine.contains("/opt/homebrew/bin"), "Expected Homebrew in child PATH: \(pathLine)")
    }

    func testRepeatedTerminationCallbacksAreIdempotentAndDoNotCrash() {
        final class CounterBox: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func increment() { lock.withLock { count += 1 } }
            func value() -> Int { lock.withLock { count } }
        }

        let manager = ScrcpyProcessManager(
            scrcpyPath: "/usr/bin/true",
            adbPath: "/usr/bin/true"
        )
        let terminated = expectation(description: "Initial termination arrives")
        let counter = CounterBox()

        manager.onStateChange = { state in
            if case .stopped = state {
                counter.increment()
                terminated.fulfill()
            } else if case .failed = state {
                counter.increment()
            }
        }

        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = "dummy"
        manager.start(config: config)
        wait(for: [terminated], timeout: 3.0)

        // Repeated/concurrent termination callbacks must be safe no-ops.
        DispatchQueue.concurrentPerform(iterations: 10) { i in
            manager.handleTermination(exitCode: Int32(i))
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))

        XCTAssertEqual(manager.state, .stopped(exitCode: 0))
        XCTAssertEqual(counter.value(), 1)
    }

    // MARK: - Long wireless/TLS serials & stale selection

    func testAdbDeviceListPreservesLongTlsSerialAndTransportId() {
        let raw = """
List of devices attached
adb-1e56379abb09-bjOejA._adb-tls-connect._tcp device product:sky_in model:23076RN4BI device:sky transport_id:31
"""
        let adb = AdbController(adbPath: "/usr/bin/false")
        let devices = adb.parseDeviceListForTest(raw)

        XCTAssertEqual(devices.count, 1)
        let device = devices[0]
        XCTAssertEqual(device.serial, "adb-1e56379abb09-bjOejA._adb-tls-connect._tcp")
        XCTAssertEqual(device.model, "23076RN4BI")
        XCTAssertEqual(device.transport, .tcpip)
        XCTAssertEqual(device.transportId, "31")
        XCTAssertTrue(device.isReady)

        var config = ScrcpyProcessManager.ScrcpySessionConfig()
        config.deviceSerial = device.serial
        let args = config.buildArguments()
        XCTAssertEqual(args[0], "-s")
        XCTAssertEqual(args[1], "adb-1e56379abb09-bjOejA._adb-tls-connect._tcp")
    }

    func testAdbDeviceListParsesMultipleDevicesAcrossUsbTcpAndTls() {
        let raw = """
List of devices attached
1e56379abb09           device usb:17825792X product:sky_in model:23076RN4BI device:sky transport_id:22
192.168.1.5:5555       device product:walleye model:Pixel_2 device:walleye transport_id:23
adb-1e56379abb09-bjOejA._adb-tls-connect._tcp device product:sky_in model:23076RN4BI device:sky transport_id:31
"""
        let adb = AdbController(adbPath: "/usr/bin/false")
        let devices = adb.parseDeviceListForTest(raw)

        XCTAssertEqual(devices.count, 3)
        XCTAssertEqual(devices[0].serial, "1e56379abb09")
        XCTAssertEqual(devices[0].transport, .usb)
        XCTAssertEqual(devices[1].serial, "192.168.1.5:5555")
        XCTAssertEqual(devices[1].transport, .tcpip)
        XCTAssertEqual(devices[2].serial, "adb-1e56379abb09-bjOejA._adb-tls-connect._tcp")
        XCTAssertEqual(devices[2].transport, .tcpip)
    }

    @MainActor
    func testStoreTransitionsStaleUsbSerialToWirelessTlsAndClearsWhenDisconnected() {
        let store = ScreenMirrorStore(adbPath: "/usr/bin/false", scrcpyPath: "/usr/bin/false")
        let usbDevice = AdbController.AdbDevice(
            serial: "1e56379abb09",
            isReady: true,
            model: "23076RN4BI",
            transport: .usb,
            transportId: "22"
        )
        let tlsDevice = AdbController.AdbDevice(
            serial: "adb-1e56379abb09-bjOejA._adb-tls-connect._tcp",
            isReady: true,
            model: "23076RN4BI",
            transport: .tcpip,
            transportId: "31"
        )

        // Initially USB selected.
        store.applyDeviceList([usbDevice])
        XCTAssertEqual(store.selectedSerial, "1e56379abb09")
        XCTAssertEqual(store.config.deviceSerial, "1e56379abb09")

        // USB unplugged, wireless TLS active: stale USB serial transitions to exact TLS serial.
        store.applyDeviceList([tlsDevice])
        XCTAssertEqual(store.selectedSerial, "adb-1e56379abb09-bjOejA._adb-tls-connect._tcp")
        XCTAssertEqual(store.config.deviceSerial, "adb-1e56379abb09-bjOejA._adb-tls-connect._tcp")

        // Wireless dropped, USB reconnected: transitions back to exact USB serial.
        store.applyDeviceList([usbDevice])
        XCTAssertEqual(store.selectedSerial, "1e56379abb09")

        // All devices disconnected: stale selection cleared.
        store.applyDeviceList([])
        XCTAssertEqual(store.selectedSerial, "")
        XCTAssertEqual(store.config.deviceSerial, "")
    }

    // MARK: - Phase 12: Binary PNG screenshot preservation

    func testAdbPngSignatureValidation() {
        let valid = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0xFF])
        XCTAssertTrue(AdbController.isValidPNGData(valid))
        XCTAssertFalse(AdbController.isValidPNGData(Data([0x89, 0x50, 0x4E, 0x47])))
        XCTAssertFalse(AdbController.isValidPNGData(Data("error: device not found".utf8)))
    }

    func testAdbScreenshotPreservesRawBinaryBytesWithoutUtf8Corruption() async throws {
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0xFF, 0x00, 0xFE, 0x80, 0x9F])
        let tmp = FileManager.default.temporaryDirectory
        let payloadURL = tmp.appendingPathComponent("mock_png_\(UUID().uuidString).bin")
        let scriptURL = tmp.appendingPathComponent("mock_adb_\(UUID().uuidString).sh")
        let destURL = tmp.appendingPathComponent("out_\(UUID().uuidString).png")

        try pngBytes.write(to: payloadURL)
        let script = "#!/bin/sh\ncat \"\(payloadURL.path)\"\n"
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        defer {
            try? FileManager.default.removeItem(at: payloadURL)
            try? FileManager.default.removeItem(at: scriptURL)
            try? FileManager.default.removeItem(at: destURL)
        }

        let adb = AdbController(adbPath: scriptURL.path)
        try await adb.screenshot(serial: "dummy", to: destURL)
        let written = try Data(contentsOf: destURL)
        XCTAssertEqual(written, pngBytes, "Binary PNG bytes (including non-UTF8 0xFF/0xFE/0x80) must be preserved verbatim")
    }
}

// MARK: - Test-only AdbController extension

extension AdbController {
    /// Exposes the private `parseDeviceList` method for unit testing.
    func parseDeviceListForTest(_ raw: String) -> [AdbDevice] {
        parseDeviceList(raw)
    }
}
