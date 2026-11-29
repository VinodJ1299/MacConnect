import Foundation
import Security
import XCTest
@testable import MacConnect

private final class InMemoryKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]

    func saveData(_ data: Data, account: String) throws {
        lock.lock()
        storage[account] = data
        lock.unlock()
    }

    func loadData(account: String) throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return storage[account]
    }

    func deleteItem(account: String) throws {
        lock.lock()
        storage.removeValue(forKey: account)
        lock.unlock()
    }
}

private final class MockDiscoveryService: DiscoveryServiceProtocol, @unchecked Sendable {
    var startCount = 0
    var stopCount = 0

    func startBrowsing(
        onResults: @escaping @Sendable ([DiscoveredEndpoint]) -> Void,
        onStateChange: @escaping @Sendable (DiscoveryState) -> Void
    ) {
        startCount += 1
        onStateChange(.browsing)
        onResults([])
    }

    func stopBrowsing() {
        stopCount += 1
    }
}

private final class MockWebSocketClient: WebSocketClientProtocol, @unchecked Sendable {
    var disconnectCount = 0

    func connect(
        host: String,
        port: UInt16,
        expectedPinSHA256Hex: String,
        onStateChange: @escaping @Sendable (ConnectionState) -> Void
    ) {
        onStateChange(.connectingTLS)
    }

    func disconnect() {
        disconnectCount += 1
    }
}

final class SessionAndCoordinatorTests: XCTestCase {
    private let deviceId = String(repeating: "f", count: 64)
    private let certPin = String(repeating: "c", count: 64)

    @MainActor
    func testCoordinatorStartsUnpairedAndNeverFabricatesConnection() {
        let suiteName = "com.macconnect.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let session = DeviceSessionManager(keychain: InMemoryKeychainStore())
        let discovery = MockDiscoveryService()
        let coordinator = AppCoordinator(
            settings: SettingsStore(defaults: defaults),
            discoveryService: discovery,
            sessionManager: session,
            webSocketClient: MockWebSocketClient()
        )

        XCTAssertNil(coordinator.pairedDevice)
        XCTAssertEqual(coordinator.connectionState, .unpaired)
        XCTAssertFalse(coordinator.connectionState.isConnected)
        XCTAssertEqual(coordinator.selectedSection, .dashboard)
        XCTAssertEqual(NavigationSection.allCases.count, 8)
    }

    @MainActor
    func testNavigationSectionsCoverAllRequiredSections() {
        let expectedTitles = [
            "Dashboard",
            "Notifications",
            "Files",
            "Screen Mirroring",
            "Calls",
            "Clipboard",
            "Device",
            "Settings",
        ]
        XCTAssertEqual(NavigationSection.allCases.map(\.title), expectedTitles)
    }

    @MainActor
    func testCoordinatorDiscoveryAndRevocationLifecycle() throws {
        let suiteName = "com.macconnect.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let keychain = InMemoryKeychainStore()
        let session = DeviceSessionManager(keychain: keychain)
        try session.savePairedDevice(
            PairedDeviceRecord(
                deviceId: deviceId,
                displayName: "OnePlus Nord CE 4",
                model: "CPH2613",
                manufacturer: "OnePlus",
                osVersion: "15",
                certFingerprint: certPin
            )
        )

        let discovery = MockDiscoveryService()
        let ws = MockWebSocketClient()
        let coordinator = AppCoordinator(
            settings: SettingsStore(defaults: defaults),
            discoveryService: discovery,
            sessionManager: session,
            webSocketClient: ws
        )

        XCTAssertNotNil(coordinator.pairedDevice)
        XCTAssertEqual(coordinator.connectionState, .disconnected)

        coordinator.startDiscovery()
        XCTAssertEqual(discovery.startCount, 1)
        XCTAssertEqual(coordinator.connectionState, .discovering)

        coordinator.stopDiscovery()
        XCTAssertEqual(discovery.stopCount, 1)
        XCTAssertEqual(coordinator.connectionState, .disconnected)

        coordinator.revokePairedDevice()
        XCTAssertEqual(ws.disconnectCount, 1)
        XCTAssertNil(coordinator.pairedDevice)
        XCTAssertEqual(coordinator.connectionState, .revoked)
        XCTAssertNil(try session.loadPairedDevice())
    }

    func testReplayProtectionDeduplicatesWithinWindow() {
        let session = DeviceSessionManager(keychain: InMemoryKeychainStore(), replayWindowSeconds: 300)
        let id = UUID()
        let t0 = Date(timeIntervalSince1970: 1_795_938_221)

        XCTAssertTrue(session.recordSeenEnvelopeID(id, now: t0))
        XCTAssertFalse(session.recordSeenEnvelopeID(id, now: t0.addingTimeInterval(60)))
        XCTAssertTrue(session.recordSeenEnvelopeID(id, now: t0.addingTimeInterval(301)))
    }

    func testLoggerRedactsSecretsAndTokens() {
        let raw = "Authorization: Bearer superSecretToken123 accessToken=abc999 challenge: mySecretChallenge"
        let redacted = AppLogger.redactSensitive(raw)

        XCTAssertFalse(redacted.contains("superSecretToken123"))
        XCTAssertFalse(redacted.contains("abc999"))
        XCTAssertFalse(redacted.contains("mySecretChallenge"))
        XCTAssertTrue(redacted.contains("[REDACTED]"))
    }

    func testTLSPinningFailsClosedWithoutExpectedPin() {
        var trust: SecTrust?
        let status = SecTrustCreateWithCertificates([] as CFArray, SecPolicyCreateBasicX509(), &trust)
        XCTAssertEqual(status, errSecParam) // Empty cert array cannot form valid trust
        if let trust {
            XCTAssertFalse(TLSConfigurationProvider.verifyLeafPublicKeyPin(trust: trust, expectedSHA256Hex: nil))
            XCTAssertFalse(TLSConfigurationProvider.verifyLeafPublicKeyPin(trust: trust, expectedSHA256Hex: "invalid"))
        }
    }
}
