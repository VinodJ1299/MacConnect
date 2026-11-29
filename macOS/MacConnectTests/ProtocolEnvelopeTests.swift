import Foundation
import XCTest
@testable import MacConnect

final class ProtocolEnvelopeTests: XCTestCase {
    private let validDeviceId = String(repeating: "a", count: 64)

    func testEnvelopeRoundTripAndValidation() throws {
        let info = DeviceInfoPayload(
            deviceId: validDeviceId,
            platform: .android,
            deviceName: "OnePlus Nord CE 4",
            manufacturer: "OnePlus",
            model: "CPH2613",
            osVersion: "15",
            apiLevel: 35,
            appVersion: "1.0.0",
            capabilities: DeviceCapabilities(
                wirelessAdb: true,
                notificationSync: true,
                safFiles: true,
                mediaStorePhotos: true,
                callNotifications: true,
                callControlRole: .none,
                clipboardPush: true
            )
        )

        let envelope = ProtocolEnvelope(
            type: .deviceInfo,
            timestamp: 1_795_938_221_000,
            deviceId: validDeviceId,
            payload: info
        )
        try envelope.validateBasics()

        let encoded = try JSONEncoder().encode(envelope)
        let decoded = try JSONDecoder().decode(ProtocolEnvelope<DeviceInfoPayload>.self, from: encoded)
        XCTAssertEqual(decoded.version, "1.0")
        XCTAssertEqual(decoded.type, .deviceInfo)
        XCTAssertEqual(decoded.payload, info)
    }

    func testRejectsUnsupportedProtocolVersion() {
        let envelope = ProtocolEnvelope(
            type: .systemPing,
            timestamp: 1_795_938_221_000,
            deviceId: validDeviceId,
            version: "2.0",
            payload: ["seq": 1]
        )

        XCTAssertThrowsError(try envelope.validateBasics()) { error in
            XCTAssertEqual(error as? MacConnectError, .unsupportedProtocolVersion("2.0"))
        }
    }

    func testAll19MessageTypesAnd12ErrorCodesMatchSpec() {
        XCTAssertEqual(MessageType.allCases.count, 19)
        XCTAssertEqual(MacConnectErrorCode.allCases.count, 12)
    }
}
