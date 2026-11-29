# MacConnect — Phase 5: Wireless Discovery & Secure Pairing Final Validation Report

**Date:** 2026-11-29  
**Phase Status:** **Final Validation Completed** (Core cross-device Wi-Fi pairing, TLS 1.3 SPKI pinning, WSS auth, 15s heartbeat, and Mac-restart auto-reconnect verified live on MacBook Air M5 ↔ Redmi 12 5G; 2 manual/system-setting physical scenarios remain untested and are explicitly separated below.)  
**Git Status:** Uncommitted working tree changes across `macOS/`, `Android/`, and `docs/` (`HEAD` remains at Phase 4 commit `b05b2db`).

---

## 1. Automated Test Results (Unchanged From Build Validation)

### macOS (`xcodebuild test`, `MacConnectTests`)
- **Result:** **13/13 passed (`0` failures, `0.815s`)**
  - `PairingAndServerTests` (4/4):
    - `testLiveTLS13LoopbackPairingPinningAndWebSocketAuth`: Wrong-pin TLS rejection, TLS 1.3 `POST /v1/pair/request` + interactive approval, `WSS /v1/ws` `auth.challenge` → signed `auth.verify` → `auth.ack`, `system.ping` → `system.pong`.
    - `testPairingApprovalAndRefreshReuseRevocation`: Single-use refresh token rotation, automatic device revocation upon refresh-token reuse, and per-IP `429 ERR_RATE_LIMITED` (>5 attempts/min).
    - `testPairingExpiryRateLimitApprovalAndRefreshReuseRevocation`: `403 ERR_CHALLENGE_EXPIRED` after 120s TTL.
    - `testWebSocketFramingAcceptAndRoundTrip`: RFC 6455 accept hash & frame codec.
  - `ProtocolEnvelopeTests` (3/3) & `SessionAndCoordinatorTests` (6/6): Passed.

### Android (`./gradlew assembleDebug testDebugUnitTest lint`)
- **APK:** `Android/app/build/outputs/apk/debug/app-debug.apk` built (`BUILD SUCCESSFUL`).
- **Unit Tests (`testDebugUnitTest`):** **11/11 passed (`0` failures, `0` skipped)**
  - `Phase5PairingAndPinningTest` (4/4): Valid/expired/malformed QR parsing, trust save/revoke, invalid SPKI pin format rejection, `1s..30s` exponential backoff cap.
  - `KeystoreAndLoggerTest` (3/3), `PermissionOnboardingTest` (2/2), `ProtocolModelsTest` (2/2): Passed.
- **Lint:** Passed with `0` errors (`24` informational notes).

---

## 2. Physical-Device Test Results — Redmi 12 5G (`23076RN4BI`, Android 15 / API 35)

| Test Scenario | Result | Directly Observed Evidence |
| :--- | :--- | :--- |
| **Normal QR Pairing & Connection** | **Passed** | Redmi (`10.42.176.85`) paired with Mac (`10.42.176.145:51443`) at `15:23:51–15:23:54 IST`. Android logged `Paired successfully with macPrefix=5f93b333` → `TLS 1.3 WebSocket opened` → `Authenticated session established`. Mac logged `Saved paired device prefix=693ff6cc` → `Authenticated WSS session for prefix=693ff6cc`. `netstat -tn` showed `ESTABLISHED` socket to port `51443`. |
| **Bonjour & NSD Discovery** | **Passed** | `dns-sd -B _macconnect._tcp local.` confirmed `_macconnect._tcp.` advertised on Wi-Fi `en0` (`if 12`, `Vinod's Mac`); Android logged `NsdManager started browsing _macconnect._tcp.`. |
| **Heartbeat & Stability** | **Passed** | Continuous 15s `system.ping`/`system.pong` heartbeats observed over 4+ minutes (`15:24:09` → `15:28:09`) with measured RTTs (`53 ms`–`789 ms`, typical `~70 ms`) and `MacConnectForegroundService` (`FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE`) active. |
| **Revocation & Re-Pairing** | **Passed** | Mac unified logs recorded `Revoked paired device credentials` (`15:22:20`) followed by a fresh QR challenge (`15:23:33`) and re-pairing (`15:23:51`). |
| **Mac Application Restart** | **Passed** | Killed MacConnect (`PID 39178`) and relaunched (`PID 40598` at `15:29:02`). Redmi detected `Missed 2 consecutive heartbeats; reconnecting` (`15:29:39`), entered `Reconnecting (Attempt 1)` (`1s` backoff), and auto-reconnected + re-authenticated at `15:29:41` (`Connected to Mac (70 ms)` on socket `39154 → 51443`). |
| **Android Application Restart (Cold Launch)** | **Partial / Observed Behavior** | `am force-stop` + relaunch (`PID 32270` at `15:30:20`) initialized cleanly (`MacConnectApplication initialized`) with persisted `PairedMacTrust` retained in `macconnect_secure_store.xml` (`760` bytes). App remains in `Disconnected` state on cold launch until the user taps **Connect** (does not auto-connect on startup). |

---

## 3. Verified Security Properties

- **TLS 1.3 Only (Live Server Verified):** `openssl s_client -connect 10.42.176.145:51443 -tls1_3` negotiated `Protocol: TLSv1.3`, `Cipher is TLS_AES_256_GCM_SHA384`; `openssl s_client -tls1_2` was rejected (`tlsv1 alert protocol version`).
- **Exact SPKI Fingerprint Validation:** Live server leaf SPKI SHA-256 prefix (`5f93b333...`) matched Android's `Paired successfully with macPrefix=5f93b333`. Wrong-pin rejection verified in automated macOS loopback and Android unit tests.
- **Unauthenticated Access Blocked (Live Server Verified):** `GET https://10.42.176.145:51443/v1/device/info` without a Bearer token returned `HTTP/1.1 401 Unauthorized` (`ERR_UNAUTHORIZED`).
- **Expired / Reused Challenge Rejection (Live Server Verified):** `POST /v1/pair/request` without an active challenge returned `HTTP/1.1 403 Forbidden` (`ERR_CHALLENGE_EXPIRED`). 120s expiry & single-use consumption verified in `PairingAndServerTests`.
- **Interactive Approval, Rate Limiting & Token Rotation:** Verified in `PairingAndServerTests` (`429 ERR_RATE_LIMITED` >5 attempts/min, explicit approval gate, single-use refresh rotation, and automatic revocation on refresh reuse).
- **Secure Credential Storage & Log Redaction:** Verified macOS `login.keychain-db` entries (`paired.primary.device`, `paired.primary.tokens`, `mac.identity.p12.default`) and Android `AndroidKeyStore`-encrypted `macconnect_secure_store.xml` (`0660 u0_a182`). No secrets, private keys, QR challenges, or tokens appear in macOS or Android logs.

---

## 4. Failed, Untested, or Manual-Only Features

1. **Wi-Fi Interruption & Recovery (Physical):** **Not executed autonomously** to avoid altering system Wi-Fi settings and dropping the active Wireless ADB connection (`10.42.176.85:43495`). Code path (`ConnectivityManager.NetworkCallback` + `MacConnectWebSocketClient` backoff) is implemented; live router/Wi-Fi toggle should be verified manually.
2. **UI Disconnect / Reconnect Button Flow (Physical):** Not exercised via UI tap automation during this check (socket disconnect/reconnect recovery was verified via Mac app restart).
3. **24h Access Token Expiry & Live Refresh-Token Reuse on Physical Phone:** Covered in automated macOS tests (`PairingAndServerTests`); not waited out 24 hours on the physical phone.
4. **Cold-Launch Auto-Connect Preference (Design Note):** After Android force-stop/reboot, `MacConnectAppState` loads persisted trust in `Disconnected` state requiring a manual tap on **Connect** (safe default for Phase 5; auto-connect toggle can be evaluated in later UX polish if desired).
5. **Non-Blocking Build Warning:** `QrScannerView.kt` has 1 deprecation warning for CameraX `setTargetResolution`.
