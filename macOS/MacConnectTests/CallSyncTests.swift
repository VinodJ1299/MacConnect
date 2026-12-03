import XCTest
@testable import MacConnect

final class CallSyncTests: XCTestCase {

    // MARK: - Payload validation

    func testCallEventValidationRejectsEmptyIdNegativeDurationAndAudioForwardingTrue() {
        let valid = CallEventPayload(
            callId: "call-101",
            state: .ringing,
            callerDisplayName: "Alice",
            callerNumberMasked: "***-***-1234",
            capabilityLevel: .level1Notifications,
            supportedActions: [.answer, .decline], // stripped for level1!
            audioForwardingSupported: false
        ).validated()
        XCTAssertNotNil(valid)
        XCTAssertTrue(valid?.supportedActions.isEmpty ?? false, "Level 1 must not expose remote call actions")

        let emptyId = CallEventPayload(callId: "  ", state: .ringing).validated()
        XCTAssertNil(emptyId)

        let audioTrue = CallEventPayload(
            callId: "call-102",
            state: .ringing,
            audioForwardingSupported: true
        ).validated()
        XCTAssertNil(audioTrue)

        let negDuration = CallEventPayload(
            callId: "call-103",
            state: .ended,
            durationSeconds: -5
        ).validated()
        XCTAssertNil(negDuration)
    }

    // MARK: - CallStore duplicate suppression, alert dismissal, role gating & disconnect

    @MainActor
    func testCallStoreSuppressesDuplicatesGatesActionsAndHandlesDisconnect() {
        let store = CallStore()
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)

        let ringing = CallEventPayload(
            callId: "c-1",
            state: .ringing,
            callerDisplayName: nil,
            callerNumberMasked: "***-***-3210",
            capabilityLevel: .level1Notifications,
            supportedActions: [],
            audioForwardingSupported: false
        )
        XCTAssertTrue(store.handleCallEvent(ringing, receivedAt: t0))
        XCTAssertFalse(store.handleCallEvent(ringing, receivedAt: t0.addingTimeInterval(1)), "Duplicate state must be suppressed")
        XCTAssertEqual(store.calls.count, 1)
        XCTAssertEqual(store.activeAlerts.count, 1)
        XCTAssertEqual(store.calls[0].displayCallerTitle, "***-***-3210")

        // Level 1 cannot perform remote answer/decline/end.
        XCTAssertFalse(store.canPerformAction(.answer, for: "c-1"))
        XCTAssertFalse(store.canPerformAction(.decline, for: "c-1"))

        // Dismiss alert hides banner without deleting call record.
        store.dismissAlert(callId: "c-1")
        XCTAssertTrue(store.activeAlerts.isEmpty)
        XCTAssertEqual(store.calls.count, 1)

        // Transition to active, then transport disconnect ends in-flight call safely.
        let active = CallEventPayload(callId: "c-1", state: .active)
        XCTAssertTrue(store.handleCallEvent(active, receivedAt: t0.addingTimeInterval(5)))
        store.handleTransportDisconnected(at: t0.addingTimeInterval(10))
        XCTAssertEqual(store.calls[0].state, .ended)
        XCTAssertTrue(store.activeAlerts.isEmpty)

        // Level 2 role granted permits declared actions only.
        let level2Call = CallEventPayload(
            callId: "c-2",
            state: .ringing,
            callerDisplayName: "Bob",
            capabilityLevel: .level2RoleGranted,
            supportedActions: [.answer, .decline],
            audioForwardingSupported: false
        )
        XCTAssertTrue(store.handleCallEvent(level2Call, receivedAt: t0.addingTimeInterval(20)))
        XCTAssertTrue(store.canPerformAction(.answer, for: "c-2"))
        XCTAssertTrue(store.canPerformAction(.decline, for: "c-2"))
        XCTAssertFalse(store.canPerformAction(.end, for: "c-2"))

        // Privacy fallback title when caller info is hidden.
        let hiddenCall = CallEventPayload(callId: "c-3", state: .missed)
        XCTAssertTrue(store.handleCallEvent(hiddenCall, receivedAt: t0.addingTimeInterval(30)))
        XCTAssertEqual(store.calls.first(where: { $0.callId == "c-3" })?.displayCallerTitle, "Private / Hidden Caller")

        store.clearAll()
        XCTAssertTrue(store.calls.isEmpty)
    }
}
