# Phase 1 — Requirements & Feasibility Analysis

## 1. Functional Requirements Baseline

| ID | Domain | Requirement | Target Implementation | Feasibility |
| :--- | :--- | :--- | :--- | :--- |
| `REQ-DISC-01` | Discovery | Discover Mac & phone over local Wi-Fi without cloud relay | Mac `NWBrowser`/`NWListener` (`_macconnect._tcp`); Android `NsdManager` + manual IP fallback | Full |
| `REQ-PAIR-01` | Pairing | QR-code pairing with short-lived challenge (120s TTL) & user approval | Mac CoreImage QR `{ip, port, certFingerprint, challenge, expiresAt}` + Android scanner | Full |
| `REQ-PAIR-02` | Trust | Persistent mutual trust & single-click device revocation | macOS Keychain + Android Keystore (`deviceId` = SHA-256 pubkey) | Full |
| `REQ-DEV-01` | Telemetry | Model, Android OS/SDK version, battery %, charging, Wi-Fi, latency, sync time | Android `Build`, `BatteryManager`, `ConnectivityManager` + WebSocket heartbeat | Full |
| `REQ-NOTIF-01` | Notifications | Real-time notification forwarding, app attribution, deduplication, dismissal | Android `NotificationListenerService` + macOS `UNUserNotificationCenter` | Full |
| `REQ-NOTIF-02` | Privacy | Per-app allow/deny filter, sensitive-content masking, honest reply capability | Never spoof unsupported reply actions; require `Notification.Action` + `RemoteInput` | Full |
| `REQ-MIR-01` | Mirroring | Wi-Fi screen mirroring with quality/bitrate/FPS/rotation/fullscreen controls | Out-of-process `adb` Wireless Debugging + `scrcpy` child process manager | Full |
| `REQ-REM-01` | Remote Control | Mouse, keyboard, scroll, Back/Home/Recents, screenshot in active visible session | Supported `scrcpy` HID/input injection + ADB keyevents; no hidden capture | Full |
| `REQ-FILE-01` | Files | Two-way folder browsing, upload/download, progress, pause/resume, cancel, history | Android Storage Access Framework (`DocumentFile`) + HTTPS chunked/`Range` endpoints | Full |
| `REQ-PHOTO-01` | Photos | Thumbnail grid, preview, date sort, type filter, multi-select batch download | Android `MediaStore` (`READ_MEDIA_IMAGES` / `READ_MEDIA_VISUAL_USER_SELECTED`) + `loadThumbnail` | Full |
| `REQ-CALL-01` | Calls L1 | Incoming/active/missed call status & caller display info when exposed | `NotificationListenerService` + optional user-approved `READ_PHONE_STATE`/`CallLog` | Full |
| `REQ-CALL-02` | Calls L2 | Answer/decline/end only when explicitly permitted by Android OS roles | Probe `RoleManager` (`ROLE_DIALER` / `ROLE_CALL_SCREENING`) + `TelecomManager`; otherwise disable controls | Conditional |
| `REQ-CALL-03` | Calls L3 | Cellular call audio forwarding over Wi-Fi | **Unsupported on unrooted Android** (`CAPTURE_AUDIO_OUTPUT` is system-only). Explicitly documented as unavailable. | Unsupported |
| `REQ-CLIP-01` | Clipboard | Opt-in clipboard sync with sensitive-type exclusions & manual sync button | Mac `NSPasteboard` (excluding `ConcealedType`) → Android; Android → Mac via foreground/Tile trigger | Partial (Android 10+ OS rule) |
| `REQ-MENUBAR-01` | Menu Bar | Quick status, battery, connect/disconnect, mirror toggle, pause notifications | SwiftUI `MenuBarExtra` | Full |

---

## 2. OnePlus Nord CE 4 & Android OS Adaptation Strategy

Because Android versions and OxygenOS/ColorOS power policies vary across updates, the Android companion must adapt dynamically at runtime:

1. **Runtime SDK Detection (`Build.VERSION.SDK_INT`):**
   - **Android 11+ (API 30+):** Wireless Debugging (`adb pair` + `adb connect`) natively supported. Scoped storage enforced; SAF mandatory.
   - **Android 13+ (API 33+):** Request `POST_NOTIFICATIONS` runtime permission before starting Foreground Service notifications, and `READ_MEDIA_IMAGES`/`READ_MEDIA_VIDEO` instead of legacy `READ_EXTERNAL_STORAGE`.
   - **Android 14+ (API 34+):** Declare explicit `foregroundServiceType` (`connectedDevice|dataSync`) and support `READ_MEDIA_VISUAL_USER_SELECTED` partial photo access cleanly.
2. **OxygenOS / ColorOS Background Execution Resilience:**
   - OnePlus devices aggressively restrict background processes under **Battery Optimization** and **App Auto-Launch / Pause app activity if unused**.
   - Strategy: Run an explicit, user-visible `ForegroundService` during active Mac sessions, guide the user with deep links (`Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` / app battery settings) with clear rationale, and never attempt silent wake-lock abuse.
3. **Android 10+ (API 29+) Clipboard Privacy Enforcement:**
   - Background clipboard reads are blocked by Android OS for non-IME apps.
   - MacConnect will **never** use Accessibility Services to scrape clipboard data. Instead, Android → Mac clipboard sync is triggered explicitly from the app foreground UI, notification action, or a Quick Settings Tile.

---

## 3. Non-Functional & Security Requirements

- **Zero Unauthenticated Local Services:** Pre-pairing exposes only a rate-limited pairing completion endpoint guarded by an ephemeral QR challenge + interactive Mac user confirmation.
- **Transport & Identity:** TLS 1.3 with SHA-256 certificate fingerprint pinning; bearer tokens stored only in macOS Keychain and Android Keystore.
- **No Silent Data Collection:** Every Android permission (Notifications, Storage/SAF, Photos, Camera for QR, Phone State/Roles) presents a plain-language rationale screen before prompting.
- **Measured Performance Targets (No Fabricated Metrics):** Establish baseline measurements in Phase 13 for app startup time, discovery latency, notification end-to-end delay, file transfer throughput (`MB/s`), CPU/RAM footprint, and mirroring glass-to-glass latency.
