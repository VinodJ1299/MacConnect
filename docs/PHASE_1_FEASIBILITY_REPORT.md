# MacConnect — Phase 1: Requirements & Technical Feasibility Report

**Date:** 2026-11-29  
**Workspace:** `~/Documents/Phonelink for mac`  
**Target Pair:** MacBook Air M5 (`macOS 27.2.1`, Apple Silicon `arm64`) ↔ OnePlus Nord CE 4 (adaptive Android OS / OxygenOS detection)

---

## 1. Executive Summary

MacConnect is technically feasible as a **native, local-Wi-Fi-only** companion system built with **Swift + SwiftUI** on macOS and **Kotlin + Jetpack Compose** on Android, separating the **encrypted control/data plane** (Bonjour/mDNS + TLS 1.3 HTTPS + WebSocket) from the **media/mirroring plane** (ADB Wireless Debugging + `scrcpy`).

Key architectural takeaways verified against official Apple and Android documentation:
1. **Core Features Are Fully Feasible:** Secure QR pairing, Bonjour/mDNS discovery, battery/device telemetry, notification sync & dismissal, SAF file transfers, `MediaStore` photo browsing, and Wi-Fi screen mirroring + remote input via `scrcpy` all rely on public, supported APIs.
2. **Hard Platform Constraints Must Be Respected:**
   - **Cellular Call Audio Routing (Level 3):** Unsupported for third-party Android apps (`CAPTURE_AUDIO_OUTPUT` is `signature|privileged`).
   - **Cellular Call Control (Level 2):** Gated strictly by `RoleManager` (`ROLE_DIALER` / `ROLE_CALL_SCREENING`) and `TelecomManager` — never via `NotificationListenerService`.
   - **Android 10+ Background Clipboard:** Blocked for non-IME background apps; Android → Mac clipboard sync requires an explicit foreground/Quick-Settings action.
   - **Android 15+ OTP Notification Redaction:** System redacts sensitive notifications (`RECEIVE_SENSITIVE_NOTIFICATIONS` is `signature|role`); MacConnect must honor this without workarounds.
   - **macOS App Sandbox vs. External `scrcpy`/`adb`:** macOS App Sandbox blocks executing arbitrary binaries outside the app bundle (such as `/opt/homebrew/bin/scrcpy`), and bundling Homebrew's `ffmpeg` (`GPL-3.0-or-later`) triggers GPL obligations. Recommended initial distribution: **non-sandboxed local/Developer-ID macOS build** invoking user-managed `scrcpy`/`adb` out-of-process, or an LGPL-only `ffmpeg` build if bundled later.

---

## 2. Fact Classification: Verified vs. Assumed vs. Physical-Device-Pending

### A. Verified Facts (Host & Official Documentation)
- **Host Toolchain Ready:** `macOS 27.2.1` (`arm64`), `Xcode 27.2` (`27B52`), `Swift 6.4.2`, `Temurin JDK 21.0.13.1`, `Android CLI 1.1.16919734` (`cmdline-tools/latest` `23.0.0`), `Android Studio 2026.2.2.11`, `platforms/android-37.0`, `build-tools/36.0.0`, `adb 1.0.41` (`37.0.1-15733141`), `scrcpy 5.0.1`, `Homebrew 7.0.17`, `git 2.54.0`.
- **Workspace & Git:** Git initialized at `~/Documents/Phonelink for mac` (`main`, 0 commits).
- **Licensing (`brew info`):** `scrcpy 5.0.1` is `Apache-2.0`; Homebrew `ffmpeg 9.0.2_1` is `GPL-3.0-or-later`; `libusb 1.0.30` is `LGPL-2.1-or-later`; `sdl3 3.4.18` is `Zlib`.
- **Official Android Constraints:**
  - Android 14+ (API 34+) requires manifest & runtime `foregroundServiceType` (`connectedDevice` or `dataSync`); Android 15+ enforces strict time limits on `dataSync` foreground services.
  - Android 15+ redacts sensitive/OTP notification payloads for standard `NotificationListenerService` implementations.
  - Android 10+ (API 29+) returns empty clipboard data to background non-IME apps.
  - Android 14+ (API 34+) introduces `READ_MEDIA_VISUAL_USER_SELECTED` for partial photo access.
  - `CAPTURE_AUDIO_OUTPUT` is a privileged system permission unavailable to third-party apps.
- **Official Apple Constraints:**
  - Local Network Privacy (macOS 15+ / Technote `TN3179`) requires `NSLocalNetworkUsageDescription` and `NSBonjourServices` in `Info.plist`, and ties consent to app bundle code identity.
  - App Sandbox restricts arbitrary external child binary execution (`Process()`).

### B. Engineering Assumptions
- The Android Gradle project will use the **Gradle Wrapper (`./gradlew`)** and Kotlin Gradle Plugin, removing the need for global `gradle` or `kotlinc`.
- The OnePlus Nord CE 4 runs Android 14 or newer (supporting Wireless Debugging `_adb-tls-pairing._tcp` / `_adb-tls-connect._tcp`).
- Both Mac and phone share a home/office Wi-Fi LAN without AP client isolation blocking mDNS multicast (`224.0.0.251:5353`) or local TCP ports.

### C. Features Requiring Physical OnePlus Nord CE 4 Testing
- Exact installed Android OS / API level and OxygenOS / ColorOS build behavior.
- OxygenOS battery-optimization / background-process killing behavior on `ForegroundService` and `NotificationListenerService`.
- Hardware H.264/H.265 encoder latency and input injection over Wi-Fi with `scrcpy 5.0.1` + `adb 37.0.1`.
- Real cellular incoming/missed call notification structures and `RoleManager` (`ROLE_DIALER` / `ROLE_CALL_SCREENING`) prompts on OxygenOS.
- CameraX/QR pairing autofocus & TLS handshake latency over real Wi-Fi.
- 50MP `MediaStore` thumbnail generation speed and large-file SAF transfer throughput (`MB/s`).

---

## 3. Functional Requirements & Feature Breakdown (Requirements Matrix)

| ID | Category | Requirement Summary | Priority | Phase |
| :--- | :--- | :--- | :--- | :--- |
| `REQ-DISC-01` | Discovery | Discover Mac via Bonjour (`_macconnect._tcp.`) and advertise Android companion; manual `IP:Port` fallback | MVP | 5 |
| `REQ-PAIR-01` | Pairing | QR-code pairing with 120s ephemeral challenge, user confirmation on Mac, mutual TLS fingerprint pinning | MVP | 5 |
| `REQ-PAIR-02` | Trust | Store credentials in macOS Keychain & Android Keystore; support device revocation & duplicate-device deduplication | MVP | 5 |
| `REQ-NET-01` | Connection | Authenticated TLS 1.3 HTTPS + WebSocket with 15s heartbeat, exponential backoff reconnect, network-change detection | MVP | 2–5 |
| `REQ-DEV-01` | Telemetry | Sync device model, Android OS/API, battery %, charging state, Wi-Fi status, latency, last sync time | MVP | 7 |
| `REQ-NOTIF-01` | Notifications | Forward active notifications to `UNUserNotificationCenter`, identify source app, deduplicate, support dismissal | MVP | 6 |
| `REQ-NOTIF-02` | Privacy | Per-app notification toggle, sensitive-content masking, reply action exposed **only** when `RemoteInput` exists | MVP | 6 |
| `REQ-FILE-01` | Files | Two-way SAF folder browse, upload/download, progress, cancel, collision handling, error recovery | MVP | 8 |
| `REQ-FILE-02` | Files Adv. | Pause/resume via HTTP `Range` / chunked state + persistent transfer history | Post-MVP | 8 |
| `REQ-PHOTO-01` | Photos | Thumbnail grid (`MediaStore.loadThumbnail`), preview, date sort, type filter, single & batch download | MVP | 8 |
| `REQ-MIR-01` | Mirroring | Wireless ADB pairing/connect + managed `scrcpy` window, resize, fullscreen, bitrate/FPS/rotation controls | MVP | 9 |
| `REQ-REM-01` | Remote Ctrl | Mouse, keyboard, scroll, Back/Home/Recents, screenshot, rotation inside visible authorized session | MVP | 10 |
| `REQ-CALL-01` | Calls L1 | Incoming/missed call alerts and caller info when exposed by notification/phone state | MVP | 11 |
| `REQ-CALL-02` | Calls L2 | Answer/Decline controls strictly gated by `RoleManager` (`ROLE_DIALER` / `ROLE_CALL_SCREENING`) | Advanced | 11 |
| `REQ-CALL-03` | Calls L3 | Cellular call audio over Wi-Fi — **explicitly excluded/documented unsupported**; optional WebRTC VoIP separate | Out of Scope | 11 |
| `REQ-CLIP-01` | Clipboard | Opt-in manual & Mac→Android clipboard sync with `ConcealedType` / app exclusions | Advanced | 12 |
| `REQ-UI-01` | macOS UI | Native SwiftUI 9-section sidebar (`Dashboard`, `My Device`, `Notifications`, `Screen Mirroring`, `Remote Control`, `Files`, `Photos`, `Calls`, `Settings`), Dark/Light, Menu Bar (`MenuBarExtra`), shortcuts, Accessibility | MVP | 3 |

---

## 4. Feature Feasibility & Technical Deep-Dive

| # | Area | Feasibility | Technical Mechanism & Platform Constraints |
| :--- | :--- | :--- | :--- |
| **1** | **Wi-Fi Discovery & QR Pairing** | **Full** | Mac runs `NWListener` (`_macconnect._tcp.`) + CoreImage QR; Android uses `NsdManager` + CameraX/ZXing. Manual `IP:Port` fallback handles networks/VPNs blocking multicast. |
| **2** | **Notification Sync** | **Full (Policy-Bounded)** | Android `NotificationListenerService` (`BIND_NOTIFICATION_LISTENER_SERVICE`) listens for `onNotificationPosted`/`Removed`. Honors Android 15 OTP redaction; only exposes inline reply if `Action.getRemoteInputs()` is non-empty. Mac uses `UNUserNotificationCenter` (`UNNotificationCategory` for Dismiss/Reply). |
| **3** | **Battery & Device Info** | **Full** | Android `Build.MODEL`, `Build.VERSION.RELEASE`/`SDK_INT`, `BatteryManager` (`ACTION_BATTERY_CHANGED` + `BATTERY_PROPERTY_*`), `ConnectivityManager` (`NetworkCapabilities`). Pushed via event + 15s WebSocket heartbeat (no aggressive polling). |
| **4** | **File & Photo Transfer** | **Full** | **Files:** Android Storage Access Framework (`ACTION_OPEN_DOCUMENT_TREE` + `takePersistableUriPermission`, `DocumentFile`/`ContentResolver`) streamed over TLS HTTPS (`Content-Range` for resume). **Photos:** `MediaStore.Images`/`Video` with `READ_MEDIA_IMAGES`/`READ_MEDIA_VIDEO` + Android 14+ `READ_MEDIA_VISUAL_USER_SELECTED`; thumbnails generated on Android via `ContentResolver.loadThumbnail()` and cached in memory/disk on Mac. |
| **5** | **Screen Mirroring (`scrcpy`)** | **Full** | Android 11+ Wireless Debugging (`_adb-tls-pairing._tcp` & `_adb-tls-connect._tcp`). Mac `MirroringManager` verifies paired device identity, executes `adb connect`, and spawns `scrcpy` with `--video-bit-rate`, `--max-fps`, `--max-size`, `--stay-awake`, `--window-title`, rotation, and clean termination/disconnect reporting. |
| **6** | **Remote Control** | **Full (Visible Session)** | `scrcpy` natively forwards mouse, scroll, keyboard, and shortcut keys (`Ctrl/Cmd` modifiers), supplemented by explicit user-triggered `adb shell input keyevent` (`KEYCODE_BACK`, `HOME`, `APP_SWITCH`) and `adb exec-out screencap -p`. Active visible session banner required; zero hidden input hooks. |
| **7** | **Clipboard Sync** | **Partial (OS-Bounded)** | Mac monitors `NSPasteboard.changeCount` only when enabled, skipping `org.nspasteboard.ConcealedType` / `AutoGeneratedType` / `TransientType` (password managers). Android → Mac cannot read clipboard in background (Android 10+ restriction), so Android uses explicit foreground "Send Clipboard" button / Quick Settings Tile / Share Sheet. |
| **8** | **Call Notifications & Control** | **L1 Full / L2 Conditional / L3 Impossible** | **L1:** `NotificationListenerService` (+ optional `READ_PHONE_STATE`/`READ_CALL_LOG`). **L2:** `InCallService` (`ROLE_DIALER`) or `CallScreeningService` (`ROLE_CALL_SCREENING`) + `TelecomManager` — UI hides/disables Answer/Decline unless `RoleManager.isRoleHeld(...)` returns `true`. **L3:** Public Android APIs cannot capture/inject cellular voice audio; documented clearly in UI & docs. |
| **9** | **macOS Integration & Permissions** | **Full (Sandbox Trade-off)** | SwiftUI `NavigationSplitView` + `MenuBarExtra`. Needs `NSLocalNetworkUsageDescription`, `NSBonjourServices`, UserNotifications auth, and Keychain. **Crucial finding:** App Sandbox prevents running external `/opt/homebrew/bin/scrcpy` or `/opt/homebrew/bin/adb`; Phase 3 will target a non-sandboxed hardened macOS build (or revisit bundled LGPL helpers in Phase 14). |
| **10** | **Protocol (HTTPS/WSS/TLS/mDNS)** | **Full** | Bonjour `_macconnect._tcp.` advertises Mac TLS endpoint. Control/events use TLS 1.3 WebSocket (`/v1/ws`); bulk files/thumbnails/pairing use TLS 1.3 HTTPS (`/v1/*`). Every message uses a validated JSON envelope (`id`, `type`, `timestamp`, `deviceId`, `version`, `payload`). |

---

## 5. Android & macOS API Requirements Summary

### Android (Kotlin + Jetpack Compose)
- **Networking & Discovery:** `android.net.nsd.NsdManager`, `ConnectivityManager.NetworkCallback`, OkHttp / Ktor (TLS 1.3 + WebSocket + HTTPS).
- **Lifecycle & Services:** `ForegroundService` (`foregroundServiceType="connectedDevice"` for active companion session; `WorkManager` / `JOB_INFO` for deferred sync to respect Android 15 `dataSync` timeout limits).
- **Permissions (All Rationed Before Prompting):**
  - `INTERNET`, `ACCESS_NETWORK_STATE`, `CHANGE_NETWORK_STATE`, `ACCESS_WIFI_STATE`
  - `CAMERA` (QR pairing only)
  - `POST_NOTIFICATIONS` (API 33+, Foreground Service & status)
  - `BIND_NOTIFICATION_LISTENER_SERVICE` (Special App Access — user navigates to Settings with explanation)
  - `READ_MEDIA_IMAGES`, `READ_MEDIA_VIDEO`, `READ_MEDIA_VISUAL_USER_SELECTED` (API 33+/34+ Photos)
  - SAF `ACTION_OPEN_DOCUMENT_TREE` (User-selected folders — avoids broad `MANAGE_EXTERNAL_STORAGE`)
  - Optional: `READ_PHONE_STATE`, `READ_CALL_LOG`, `RoleManager` (`ROLE_DIALER` / `ROLE_CALL_SCREENING`) for Calls L1/L2
- **Security:** `java.security.KeyStore` (`AndroidKeyStore`), `EncryptedSharedPreferences` / Tink AES-GCM, `BatteryManager`, `Build`.

### macOS (Swift 6.4 + SwiftUI)
- **Networking & Discovery:** `Network.framework` (`NWListener`, `NWBrowser`, `NWConnection`, `NWParameters.tls`, `NWPathMonitor`), `URLSession` (with pinned delegate).
- **Security & UI:** `Security.framework` (Keychain `SecItem*`), `CryptoKit` (ECDSA/SHA-256/HMAC), `CoreImage` (`CIQRCodeGenerator`), `UserNotifications` (`UNUserNotificationCenter`), `AppKit` (`NSPasteboard`, `NSWorkspace`), `SwiftUI` (`NavigationSplitView`, `MenuBarExtra`).
- **Process Management:** `Foundation.Process` for `adb` and `scrcpy` lifecycle, stdout/stderr error parsing, and graceful shutdown.
- **Info.plist / Entitlements:** `NSLocalNetworkUsageDescription`, `NSBonjourServices` (`_macconnect._tcp`, `_adb-tls-pairing._tcp`, `_adb-tls-connect._tcp`), `com.apple.security.network.client` / `server` (if sandboxed later).

---

## 6. Security Assessment & Threat Model

| Threat | Attack Vector | Mitigation |
| :--- | :--- | :--- |
| **Rogue LAN Device Connecting** | Unauthenticated device probes local HTTPS/WS port | Only `POST /v1/pair/complete` is reachable pre-auth; requires valid 120s single-use QR challenge + explicit Mac UI confirmation + per-IP rate limiting (e.g., 5 attempts/min). |
| **LAN MITM / Eavesdropping** | ARP spoofing or rogue cert on shared Wi-Fi | Mandatory **TLS 1.3** + **SHA-256 SPKI certificate pinning** bootstrapped via the out-of-band QR code. |
| **Stolen Session Token** | Filesystem inspection or compromised backup | Tokens & keys stored exclusively in **macOS Keychain** (`ThisDeviceOnly`) and **Android Keystore**; 30-day idle expiry + instant **Revoke Device** invalidates token & drops ADB/WSS. |
| **Path Traversal in File Transfer** | Crafted `../` filename in upload/download request | Android accesses files solely through validated SAF `DocumentFile` URIs; Mac canonicalizes filenames and restricts writes to user-chosen download directories. |
| **Unauthorized Remote Control** | Silent background input injection or ADB abuse | `scrcpy` & ADB only connect after explicit user-authorized pairing; MacConnect requires a visible active session indicator and logs start/stop events in the local audit log. |
| **Password / OTP Leakage** | Clipboard sync or notifications exposing 2FA codes | Mac skips `ConcealedType` pasteboard items; Android honors OS Android 15 OTP redaction and lets users exclude banking/auth apps from notification & clipboard sync. |

---

## 7. Technical Risks & Fallback Approaches

| Risk | Severity | Fallback / Mitigation |
| :--- | :--- | :--- |
| **OxygenOS kills background companion** | High | Visible `connectedDevice` Foreground Service + guided Battery Optimization exemption UI + instant mDNS rediscovery on wake. |
| **VPN (e.g. ProtonVPN) or AP isolation blocks mDNS** | Medium | Detect active `utun` interfaces / timeout in `NWBrowser`; provide **Manual IP:Port + QR** connection fallback and user diagnostic alert. |
| **Dual `adb` binaries (`brew` vs SDK) diverge** | Low | Pin canonical `adb` path in `MirroringManager` (`Settings` configurable) and verify version on startup. |
| **`ffmpeg` GPL-3.0 licensing if bundling `scrcpy`** | High | Keep `scrcpy`/`adb` externally invoked (`Process()`) for MVP/local builds; for standalone App distribution, either compile LGPL-only `ffmpeg` or publish full GPL-3.0 source bundle. |
| **Xcode signing (`0` identities currently)** | Medium | Configure local Apple ID Personal Team or ad-hoc signing in Phase 3; note Keychain access groups & Local Network prompts work best with a consistent team identifier. |
| **Android `platforms/android-37.0` + `build-tools/36.0.0`** | Low | Specify tested `compileSdk`/`targetSdk` in Gradle `libs.versions.toml` and install matching `build-tools` via `sdkmanager` if Gradle requests it in Phase 4. |

---

## 8. MVP vs. Advanced Features Recommendation

- **MVP (Core End-to-End Companion — Phases 2–10 + 11 L1):**
  1. Bonjour/mDNS discovery (+ manual IP fallback) & TLS-pinned QR pairing + revocation.
  2. Dashboard & `My Device` live telemetry (battery, charging, Wi-Fi, latency, OS info).
  3. Notification sync (`NotificationListenerService` → `UNUserNotificationCenter`), app filter, dismissal.
  4. SAF 2-way file transfer (browse, upload/download, progress, cancel) + `MediaStore` photo grid, preview, batch download.
  5. Wireless ADB + `scrcpy` mirroring with bitrate/FPS/rotation/fullscreen + visible-session remote control (mouse/KB/nav/screenshot).
  6. Menu Bar quick controls (`MenuBarExtra`).
  7. Calls **Level 1** (incoming/missed call notifications).
- **Advanced / Post-MVP (Phases 8b, 11 L2, 12–14):**
  - HTTP `Range` pause/resume & persistent transfer history.
  - Calls **Level 2** (`RoleManager` gated answer/decline) + optional separate WebRTC VoIP feature (explicitly not cellular forwarding).
  - Opt-in clipboard sync (Mac→Android + explicit Android→Mac action) with concealed-type exclusions.
  - Security/performance benchmark harness & distribution packaging.

---

## 9. Recommended Development Roadmap (Phases 2–14)

- **Phase 2:** System architecture diagrams, protocol specification (`shared/protocol/protocol-spec-v1.md`), JSON schemas (`shared/schemas/*.json`), TLS/pairing state machine, and schema validation tests.
- **Phase 3:** macOS SwiftUI foundation (9-section `NavigationSplitView`, `MenuBarExtra`, Keychain wrapper, `NWBrowser`/`NWListener` skeleton, unit tests).
- **Phase 4:** Android Kotlin/Compose foundation (Gradle project, permission rationale onboarding, Android Keystore identity, `NsdManager`, `ForegroundService`, unit tests).
- **Phase 5:** End-to-end discovery, QR pairing, TLS 1.3 pinning, challenge verification, reconnection & revocation.
- **Phase 6:** Notification sync, per-app filters, deduplication, dismissal, and `RemoteInput` replies where exposed.
- **Phase 7:** Battery & device telemetry + Dashboard / `My Device` live state.
- **Phase 8:** SAF file transfer + `MediaStore` photo gallery, caching & batch download.
- **Phase 9:** Wireless ADB pairing/connect + managed `scrcpy` engine & presets.
- **Phase 10:** Remote control toolbar & keyboard shortcuts.
- **Phase 11:** Call integration (Level 1 + role-gated Level 2 + Level 3 limitation notice).
- **Phase 12:** Opt-in clipboard synchronization with privacy exclusions.
- **Phase 13:** Security & performance hardening (rate limiting, audit log, profiling).
- **Phase 14:** Full automated test suite, physical OnePlus Nord CE 4 acceptance sign-off, and packaging.

---

## 10. Open Questions & First Physical-Device Checks (For Phase 1/2 Transition)

1. **App Sandbox Preference:** Do you prefer **non-sandboxed Developer-ID / local build** (seamless external `scrcpy` + `adb` invocation without GPL `ffmpeg` bundling) for Phases 3–13?
2. **Physical OnePlus Nord CE 4 Baseline:** Can you connect the phone once via USB or Wireless Debugging at the start of Phase 2/4 so we can record its exact Android version, API level, and OxygenOS build?
3. **Initial Git Commit:** Would you like to stage and commit the Phase 0–1 documentation baseline now or keep the working tree uncommitted until Phase 2?
