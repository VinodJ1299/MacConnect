# MacConnect Phase 8 — Files & Photo Transfer: Implementation Report

**Branch:** `main`  
**Base Commit (Phase 7):** `0b0b8932b12da0abc527c27a86e4cbc6af732fa9`  
**Phase 8 Status:** Implementation complete — not yet committed  
**Report Date:** 2026-11-29

---

## 1. Architecture Decision: Option A — Authenticated Relay via MacServer

Phase 8 uses the existing **MacServer TLS 1.3 HTTPS + WSS `/v1/ws`** server as the authenticated relay for all file and photo transfers. No new Android HTTPS server is created.

```
Android ←→ MacServer (TLS 1.3, SPKI-pinned)
              ├── HTTPS  /v1/files/catalog/roots           (GET  — SAF root listing)
              ├── HTTPS  /v1/transfers/commands/next        (GET  — long-poll next command)
              ├── HTTPS  /v1/transfers/commands/{id}/response (POST — command result)
              ├── HTTPS  /v1/files/transfer/init            (POST — register new transfer)
              ├── HTTPS  /v1/files/transfer/{id}/chunk      (PUT/GET — stream 256 KB chunks)
              └── WSS    /v1/ws  MessageType.fileTransferProgress / .fileTransferControl
```

**Key design properties:**
- All endpoints require `Authorization: Bearer <token>` + `X-MacConnect-Device-Id`.
- MacServer rejects unauthenticated requests with `401`.
- Transfer ownership is enforced per request (`ownerDeviceId == deviceId`).
- Protocol envelope `MessageType` count preserved at **19** (no new wire types added for Phase 8 — `file.transfer_progress` and `file.transfer_control` were already in the Phase 2 spec).

---

## 2. Android Implementation

### New Files

| File | Description |
|------|-------------|
| `files/FileTransferModels.kt` | `FileTransferValidator`, direction/state enums, all Phase 2 schema models |
| `files/SafStorageManager.kt` | `AndroidSafStorageManager` — persisted `OpenDocumentTree` grants, `DocumentsContract` read/write |
| `files/MediaStorePhotoManager.kt` | `AndroidMediaStorePhotoManager` — `MediaStore.Files` paginated queries, `loadThumbnail`, `PickMultipleVisualMedia` inspection |
| `files/FileTransferCoordinator.kt` | Bounded `Semaphore(2)` queue, 256 KB streaming, 2 GB cap, SHA-256 verification, pause/resume/cancel/retry, `.part` / SAF cleanup |
| `files/FileTransferRelayClient.kt` | `FileTransferRelayClient` and `FileTransferBridge` — TLS-pinned `OkHttpClient` via `TlsPinningFactory`, Bearer auth, long-poll relay |

### Modified Files

| File | Change |
|------|--------|
| `AndroidManifest.xml` | Added `READ_MEDIA_IMAGES`, `READ_MEDIA_VIDEO`, `READ_MEDIA_VISUAL_USER_SELECTED`, `READ_EXTERNAL_STORAGE` (`maxSdkVersion="32"`). **No `MANAGE_EXTERNAL_STORAGE`.** |
| `pairing/PermissionOnboardingState.kt` | Replaced `MEDIA_AND_SAF_FUTURE` with `MEDIA_AND_SAF_ACCESS` |
| `ui/OnboardingScreen.kt` | Wired `onRequestMediaAndSafAccess` handler |
| `networking/MacConnectWebSocketClient.kt` | Started/stopped `FileTransferBridge` on `AUTH_ACK`/disconnect; routes `FILE_TRANSFER_CONTROL` when authenticated; dynamically reports `safFiles` and `mediaStorePhotos` capabilities |
| `ui/MacConnectAppState.kt` | SAF folder grant/revoke, media permission state |
| `ui/MainNavigationShell.kt` | Send Photos / Send Files buttons, transfer queue controls (Pause / Resume / Retry / Cancel) |
| `MainActivity.kt` | `OpenDocumentTree`, `RequestMultiplePermissions`, `PickMultipleVisualMedia(200)`, `OpenMultipleDocuments` launchers wired |

### Android Unit Tests (`Phase8FileTransferTest.kt`)

| Test Case | Result |
|-----------|--------|
| `schemaPayloadsValidateLimitsAndBatchPhotoCap` | ✅ PASSED |
| `macToAndroidUploadVerifiesSha256AndAbortsCorruptedTransferWithoutSecretLogs` | ✅ PASSED |
| `validatorRejectsTraversalOversizedAndResolvesConflictNames` | ✅ PASSED |
| `chunked256KBDownloadAndResumeOffsetStreamCleanlyAndRejectUnauthenticated` | ✅ PASSED |

**Android full suite (27/27 tests, 0 failures, 0 errors):**

| Suite | Tests | Failures |
|-------|-------|----------|
| `KeystoreAndLoggerTest` | 3 | 0 |
| `PermissionOnboardingTest` | 2 | 0 |
| `Phase5PairingAndPinningTest` | 4 | 0 |
| `Phase6NotificationSyncTest` | 7 | 0 |
| `Phase7ClipboardSyncTest` | 5 | 0 |
| `Phase8FileTransferTest` | 4 | 0 |
| `ProtocolModelsTest` | 2 | 0 |
| **Total** | **27** | **0** |

`assembleDebug` → ✅ BUILD SUCCESSFUL (APK: `app/build/outputs/apk/debug/app-debug.apk`, 35 MB, built 2026-11-29 16:41)  
`lint` → ✅ BUILD SUCCESSFUL (0 errors)

---

## 3. macOS Implementation

### New Files

| File | Description |
|------|-------------|
| `Files/FileTransferPayloads.swift` | `FileTransferValidator`, all 7 schema models matching `shared/schemas/file-transfer.schema.json` |
| `Files/MacFileConsentBridge.swift` | `MacFileConsentBridgeProtocol`, `SystemMacFileConsentBridge` (`NSOpenPanel` for folder consent and file picking), `InMemoryMacFileConsentBridge` |
| `Files/FileTransferEngine.swift` | `@unchecked Sendable` engine — `NSLock.withLock` async-safe relay command coordination (`executeRelayCommand`, `awaitNextCommands`, `completeCommandResponse`), strict `ownerDeviceId` ownership check, `.macconnect.part` staging, 256 KB chunk enforcement, 2 GB cap, SHA-256 verification (`422 ERR_TRANSFER_CHECKSUM`), conflict policies (`rename`/`skip`/`overwrite`/`fail`), `purgeAllOnRevocationOrDisconnect` |
| `Files/FileTransferStore.swift` | `@MainActor @Observable` UI state, `NSCache` (`countLimit = 400`), bounded `maxConcurrentThumbnails = 4`, persistent authorized download folder |
| `Views/FilesView.swift` | Native SwiftUI `FilesView` — SAF Folders + Photos & Videos tabs, photo preview sheet, collision conflict picker, Authorize Download Folder button, Transfer Queue |

### Modified Files

| File | Change |
|------|--------|
| `Networking/MacServer.swift` | `queryItems` on `HTTPRequest`; 524 288-byte HTTP frame ceiling for file transfer endpoints; authenticated `/v1/files/*` and `/v1/transfers/*` routes; `files` scope in `AuthAckPayload`; WSS routing for `.fileTransferProgress` / `.fileTransferControl`; revocation cleanup. All 19 `MessageType` cases preserved. |
| `ViewModels/AppCoordinator.swift` | Integrated `FileTransferEngine` and `FileTransferStore` lifecycle |
| `Views/RootSplitView.swift` | Added Files section to sidebar navigation |
| `MacConnect.xcodeproj/project.pbxproj` | Added Phase 8 source files to build target |

### macOS Unit Tests (`FileTransferTests.swift`)

| Test Case | Result |
|-----------|--------|
| `testValidatorRejectsTraversalSizeOverflowAndChecksContainment` | ✅ PASSED (0.002 s) |
| `testEngineChunked256KBDownloadChecksumConflictOwnershipAndRevocationCleanup` | ✅ PASSED (0.007 s) |
| `testLiveMacServerRejectsUnauthenticatedTransfersAndStreamsBidirectionalChunksOverTLS13` | ✅ PASSED (0.851 s) |

**macOS full suite (25/25 tests, 0 failures, 0 skipped) — run 2026-11-29 16:50:57 → 16:51:00:**

| Suite | Tests | Failures |
|-------|-------|----------|
| `ClipboardSyncTests` | 5 | 0 |
| `FileTransferTests` | 3 | 0 |
| `NotificationSyncTests` | 4 | 0 |
| `PairingAndServerTests` | 4 | 0 |
| `ProtocolEnvelopeTests` | 3 | 0 |
| `SessionAndCoordinatorTests` | 6 | 0 |
| **Total** | **25** | **0** |

`** TEST SUCCEEDED **`

> [!NOTE]
> The `boringssl CERTIFICATE_VERIFY_FAILED` lines visible in test output are **expected** and are generated by `testLiveTLS13LoopbackPairingPinningAndWebSocketAuth`, which intentionally connects a client bearing a mismatched pin to verify rejection. The test asserts the rejection and passes.

---

## 4. Security Guarantees

### Path Traversal Prevention
- **Android:** `FileTransferValidator` enforces filename regex `^[^/\\\0]+$`, explicitly rejects `.`, `..`, any path containing `/` or `\`, and verifies that the resolved SAF document URI is within the authorized tree.
- **macOS:** `FileTransferValidator.isValidFilename(_:)` applies the same pattern; `isContained(childURL:insideAuthorizedRoot:)` performs a normalized URL prefix containment check after resolving symlinks.

### Transfer Ownership
- Every `handleInitDownloadFromPhone`, `handleIncomingChunk`, and relay command response verifies `ownerDeviceId == deviceId` (lowercased). Mismatched ownership returns `403`.

### SHA-256 Integrity
- Android: `MessageDigest("SHA-256")` computed over all written bytes; mismatch aborts with `ERR_TRANSFER_CHECKSUM`, deletes the SAF partial document.
- macOS: `SHA256` digest over all staged bytes in `.macconnect.part`; mismatch returns `422 ERR_TRANSFER_CHECKSUM`, deletes the `.part` file.

### File Size Limits
- **Per-file cap:** 2 GB (`2_147_483_648` bytes) enforced in both Android `FileTransferCoordinator` and macOS `FileTransferEngine`. Excess triggers `413` / `ERR_FILE_TOO_LARGE`.
- **Chunk size:** 256 KB (`262_144` bytes) max per PUT request.

### Conflict Handling
- Policies: `rename` (append `_1`, `_2`, …), `skip` (no-op 200), `overwrite` (truncate existing), `fail` (`409 ERR_TRANSFER_CONFLICT`).

### Incomplete File Cleanup
- macOS: `.macconnect.part` staging files are deleted on checksum failure, cancellation, session disconnect, or revocation (`purgeAllOnRevocationOrDisconnect`).
- Android: SAF partial documents are deleted on checksum failure or cancellation; transfer is removed from the bounded semaphore queue.

### Bounded Concurrency
- Max 2 concurrent file transfers (`Semaphore(2)`).
- Max 4 concurrent thumbnail fetches (`maxConcurrentThumbnails = 4`).
- Max 200 media IDs per batch photo picker (`PickMultipleVisualMedia(200)`).

### Logging
- **Metadata only.** File content, private paths, tokens, and fingerprints are never logged.
- Logged fields: transfer ID prefix (8 chars), byte count, SHA-256 prefix (8 chars), category `"Files"`.

### No `MANAGE_EXTERNAL_STORAGE`
- Confirmed absent from `AndroidManifest.xml`. Storage access uses SAF `OpenDocumentTree` grants and `MediaStore` with scoped permissions only.

### Authentication
- All `/v1/files/*` and `/v1/transfers/*` endpoints require `Authorization: Bearer <token>` + `X-MacConnect-Device-Id`.
- Unauthenticated requests return `401`.
- `FileTransferBridge` starts only after `AUTH_ACK` and stops on disconnect/revocation.

---

## 5. Protocol Compatibility

| Aspect | Android | macOS |
|--------|---------|-------|
| Chunk size | 262 144 bytes | 262 144 bytes |
| Max file size | 2 147 483 648 bytes | 2 147 483 648 bytes |
| SHA-256 encoding | Lowercase hex, 64 chars | Lowercase hex, 64 chars |
| Filename validation | `^[^/\\\0]+$`, rejects `.`/`..` | Same regex, rejects `.`/`..` |
| Conflict policies | rename / skip / overwrite / fail | rename / skip / overwrite / fail |
| Auth header | Bearer + Device-Id | Bearer + Device-Id |
| WSS messages used | `FILE_TRANSFER_CONTROL` (receive) | `fileTransferProgress` + `fileTransferControl` (route) |
| MessageType total | 19 (no new types) | 19 (no new types) |

---

## 6. Git Status (Phase 8 — Uncommitted)

**Modified (tracked):**
```
M Android/app/src/main/AndroidManifest.xml
M Android/app/src/main/java/com/macconnect/companion/MainActivity.kt
M Android/app/src/main/java/com/macconnect/companion/networking/MacConnectWebSocketClient.kt
M Android/app/src/main/java/com/macconnect/companion/pairing/PermissionOnboardingState.kt
M Android/app/src/main/java/com/macconnect/companion/ui/MacConnectAppState.kt
M Android/app/src/main/java/com/macconnect/companion/ui/MainNavigationShell.kt
M Android/app/src/main/java/com/macconnect/companion/ui/OnboardingScreen.kt
M macOS/MacConnect.xcodeproj/project.pbxproj
M macOS/MacConnect/Networking/MacServer.swift
M macOS/MacConnect/ViewModels/AppCoordinator.swift
M macOS/MacConnect/Views/RootSplitView.swift
```

**New (untracked):**
```
?? Android/app/src/main/java/com/macconnect/companion/files/
?? Android/app/src/test/java/com/macconnect/companion/Phase8FileTransferTest.kt
?? macOS/MacConnect/Files/
?? macOS/MacConnect/Views/FilesView.swift
?? macOS/MacConnectTests/FileTransferTests.swift
```

> [!IMPORTANT]
> Phase 8 has **not been committed**. No build artifacts, APKs, DerivedData, secrets or private keys are staged.

---

## 7. Physical Redmi 12 5G Testing Instructions

**Device:** Redmi 12 5G (model: `23076RN4BI`, Android 15, API 35)  
**ADB transport:** USB (`1e56379abb09`) — confirmed attached as of 2026-11-29 16:50

### Step 1 — Install the Phase 8 APK

```bash
adb -s 1e56379abb09 install -r \
  "Android/app/build/outputs/apk/debug/app-debug.apk"
```

Expected: `Success`

### Step 2 — Grant Storage Permissions on Device

After launch, complete the MacConnect Companion onboarding:

1. Tap **Grant Media & Storage Access** on the Onboarding screen.
2. When the system permission dialog appears, grant **Photos and Videos** access (allow all, or use limited selection for the partial-access path).
3. Tap **Authorize Download Folder** when prompted, and pick a folder in internal storage (e.g. `Downloads/MacConnect`). This stores an `OpenDocumentTree` persistent grant.

### Step 3 — Build and Launch macOS MacConnect

```bash
xcodebuild -project "macOS/MacConnect.xcodeproj" \
  -scheme MacConnect \
  -destination "platform=macOS,arch=arm64" \
  -derivedDataPath "macOS/DerivedData" \
  -configuration Debug build
open macOS/DerivedData/Build/Products/Debug/MacConnect.app
```

Ensure MacConnect and the Redmi are on the **same Wi-Fi network** and have completed QR pairing (Phase 5).

### Step 4 — Android → Mac: Send a File

1. On the Redmi, tap **Files** in the bottom nav (or the Send Files button).
2. Tap **Select Files** and choose 1–3 files using the system document picker (SAF).
3. Confirm the transfer.
4. Verify on macOS:
   - Transfer appears in the **Files** view queue with progress.
   - File lands in the authorized download folder (no `.macconnect.part` leftover).
   - SHA-256 checksum is verified (no error dialog).

### Step 5 — Mac → Android: Send a File

1. On macOS MacConnect, open **Files → Send to Device**.
2. Use `NSOpenPanel` to select a file (< 2 GB).
3. Confirm the conflict policy if the filename already exists on Android.
4. Verify on the Redmi:
   - Transfer appears in the queue with progress.
   - File lands in the authorized SAF folder.
   - SHA-256 is verified.

### Step 6 — Photo Transfer

1. On the Redmi, tap **Send Photos**.
2. The system Photo Picker (`PickMultipleVisualMedia`) opens — select up to 200 items.
3. Confirm transfer.
4. Verify thumbnails appear on macOS and files land correctly.

### Step 7 — Security Edge Cases

| Scenario | Expected Result |
|----------|----------------|
| Transfer interrupted mid-chunk (kill app) | `.macconnect.part` / SAF partial doc cleaned up on reconnect |
| File > 2 GB selected | Rejected before transfer starts with `ERR_FILE_TOO_LARGE` |
| SHA-256 mismatch (simulate by flipping a byte in test) | `ERR_TRANSFER_CHECKSUM`, incomplete file deleted |
| Path traversal filename `../../../etc/passwd` | Rejected by validator, never reaches storage |
| Unauthenticated chunk PUT to MacServer | `401 Unauthorized` |
| Revoke device trust on macOS during active transfer | Transfer aborted, `.part` files deleted, Android bridge stops |
| Pause and resume transfer | Progress correctly resumes from last committed chunk offset |

### Step 8 — Logging Verification

After any transfer, check that macOS logs contain only:
- `category = "Files"`
- `transferId` prefix (first 8 chars only)
- `bytes` count
- `sha` prefix (first 8 chars only)

Confirm that no file paths, tokens, fingerprints or file contents appear in logs.

---

## 8. Commit Status

**User approved commit 2026-11-29.**

Committed as: `feat(macconnect): implement secure file and photo transfer`

### Physical Device Acceptance Checks (Pending — required before Phase 9 sign-off)

| Check | Status |
|-------|--------|
| Android → Mac file send (SAF doc picker, 1–3 files, correct landing, no `.part` leftover) | ⏳ Pending |
| Mac → Android file send (`NSOpenPanel`, correct SAF landing, SHA-256 verified) | ⏳ Pending |
| Photo transfer via system Photo Picker (thumbnails on macOS, files land correctly) | ⏳ Pending |
| Transfer interrupted mid-chunk → `.part` / SAF partial doc cleaned up | ⏳ Pending |
| File > 2 GB → rejected with `ERR_FILE_TOO_LARGE` before transfer starts | ⏳ Pending |
| Path traversal filename `../../../etc/passwd` → rejected by validator | ⏳ Pending |
| Revoke device trust during active transfer → transfer aborted, `.part` deleted | ⏳ Pending |

> [!WARNING]
> Physical device acceptance checks have not been performed. These must be completed before Phase 8 is considered fully validated on hardware.

---

*Report generated 2026-11-29. Phase 8 committed. Phase 9 in progress.*
