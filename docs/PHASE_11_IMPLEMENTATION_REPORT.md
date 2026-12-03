# MacConnect Phase 11 — Call Notifications & Integration: Implementation Report

**Branch:** `main`  
**Phase 11 Status:** Implementation complete — not yet committed  
**Report Date:** 2026-11-29

---

## 1. Architecture & Platform Limitations

Phase 11 implements **Level 1 Call Notifications** (and role-gated Level 2 hooks) over the existing authenticated **TLS 1.3 WebSocket (`/v1/ws`)** using `call.event` and `call.action_request` (`shared/schemas/call-event.schema.json`), preserving all 19 `MessageType` cases.

### Honest Platform Restrictions
- **Cellular Call Audio Forwarding:** **Unsupported.** Android does not allow third-party apps to route cellular voice audio over Wi-Fi/TCP to a desktop companion (`audioForwardingSupported` is always `false`).
- **Remote Answer / Decline / End:** Android restricts `TelecomManager` call control to the default Dialer (`RoleManager.ROLE_DIALER`) or privileged system apps. Because MacConnect is a companion app (`detectCallControlRole()` returns `"none"` unless `ROLE_DIALER` is genuinely held), `capabilityLevel` is reported honestly as `"level1_notifications"` with `supportedActions = []`. macOS hides remote Answer/Decline/End buttons unless `level2_role_granted` is legitimately reported, and Android refuses `call.action_request` when `ROLE_DIALER` is not held.
- **Caller Identity Privacy:** `READ_PHONE_STATE` detects call state (`RINGING`, `OFFHOOK`, `IDLE`) without reading `READ_CALL_LOG`. User-controlled `CallFilterPolicy` defaults `showCallerName = false` and masks numbers (`***-***-1234`), hiding private/restricted caller labels.

---

## 2. Files Added & Modified

### Android
- **Added:** `Android/app/src/main/java/com/macconnect/companion/calls/CallModelsAndManager.kt` (`CallState`, `CallCapabilityLevel`, `CallActionType`, `CallFilterPolicy`, `CallEventPayload`, `CallPrivacyAndStateMapper`, `CallEventDeduplicator`, `CallSyncController`, `CallSyncBridge`)
- **Added:** `Android/app/src/test/java/com/macconnect/companion/Phase11CallSyncTest.kt`
- **Modified:** `Android/app/src/main/AndroidManifest.xml` (added `READ_PHONE_STATE`)
- **Modified:** `Android/app/src/main/java/com/macconnect/companion/pairing/PermissionOnboardingState.kt` & `ui/OnboardingScreen.kt` (added `CALL_NOTIFICATIONS` rationale and runtime permission button)
- **Modified:** `Android/app/src/main/java/com/macconnect/companion/networking/MacConnectWebSocketClient.kt` (implements `CallTransportDelegate`, registers/unregisters `CallSyncBridge`, routes `call.action_request`, reports `callNotifications` and `callControlRole` dynamically in `device.info`)
- **Modified:** `Android/app/src/main/java/com/macconnect/companion/ui/MacConnectAppState.kt`, `MainNavigationShell.kt`, `MainActivity.kt` (runtime `READ_PHONE_STATE` launcher and Call Alerts policy switches)

### macOS
- **Added:** `macOS/MacConnect/Calls/CallPayloads.swift` (`CallState`, `CallCapabilityLevel`, `CallActionType`, `CallEventPayload`, `CallActionRequestPayload` with validation)
- **Added:** `macOS/MacConnect/Calls/CallStore.swift` (`@MainActor @Observable` store with duplicate `(callId, state)` suppression, alert dismissal, role-gated action checks, disconnect cleanup, capped 100-item history)
- **Added:** `macOS/MacConnect/Views/CallsView.swift` (dedicated Calls interface with active alert banner, Dismiss Alert, role-gated actions, history list, and honest Level 1 capability notice)
- **Added:** `macOS/MacConnectTests/CallSyncTests.swift`
- **Modified:** `macOS/MacConnect/Networking/MacServer.swift` (decodes, validates, and routes `call.event` without logging private caller info)
- **Modified:** `macOS/MacConnect/ViewModels/AppCoordinator.swift` (owns `callStore`, `remoteCallNotificationsEnabled`, `sendCallAction(callId:action:)`, disconnect/revocation cleanup)
- **Modified:** `macOS/MacConnect/Views/RootSplitView.swift` (wires `CallsView(coordinator:)` for `.calls`)
- **Modified:** `macOS/MacConnect.xcodeproj/project.pbxproj` (added Phase 11 files)

---

## 3. Build & Test Results

### Android (`./gradlew assembleDebug testDebugUnitTest lint --console=plain`)
- **Result:** `BUILD SUCCESSFUL` (exit code `0`)
- **Unit Tests:** **35 passed, 0 failed, 0 skipped, 0 errors**
  - `Phase11CallSyncTest`: 4 passed (`telephonyStateTransitionsMapRingingActiveEndedAndMissedAccurately`, `privacyFilterMasksPhoneNumbersAndHidesPrivateOrDisallowedCallerNames`, `deduplicatorSuppressesRepeatedSameStateAndAllowsNextState`, `onboardingIncludesCallPermissionRationaleAndPayloadEnforcesAudioFalse`)
- **Lint:** Passed (`lint` exit `0`)

### macOS (`xcodebuild test`)
- **Result:** `** TEST SUCCEEDED **` — **56 passed, 0 failed, 0 skipped**
  - `CallSyncTests`: 2 passed (`testCallEventValidationRejectsEmptyIdNegativeDurationAndAudioForwardingTrue`, `testCallStoreSuppressesDuplicatesGatesActionsAndHandlesDisconnect`)
  - All prior suites (`ClipboardSyncTests`: 5, `DeviceStatusTests`: 5, `FileTransferTests`: 3, `NotificationSyncTests`: 4, `PairingAndServerTests`: 4, `ProtocolEnvelopeTests`: 3, `ScreenMirroringTests`: 24, `SessionAndCoordinatorTests`: 6): 54 passed

---

## 4. Pending Physical Device Validation (Not Yet Run)

- [ ] Grant `Read Phone State` on Redmi 12 5G and enable **Call Alerts** in MacConnect Companion.
- [ ] Place an incoming call to Redmi 12 5G and verify **Calls** view on macOS displays the ringing alert, state transitions (`ringing` → `active` → `ended` or `ringing` → `missed`), and **Dismiss Alert** works cleanly.
- [ ] Verify private caller info remains hidden when `Include Caller Label` is disabled.
- [ ] Verify WebSocket disconnect during an active call marks the macOS call record `Ended` cleanly.

---

*Phase 11 not committed. Phase 12 not started.*
