# MacConnect — System Architecture

## 1. Architecture Overview

MacConnect uses a **dual-plane local-Wi-Fi architecture** connecting a native macOS SwiftUI desktop app and a native Android Jetpack Compose companion:

1. **MacConnect Control & Data Plane (TLS 1.3 HTTPS + WebSocket):** Discovers peers via Bonjour/mDNS (`_macconnect._tcp.`) and carries pairing, device/battery telemetry, notifications, SAF file transfers, `MediaStore` photos, call alerts, and manual clipboard sync.
2. **Screen Mirroring & Remote Input Plane (Wireless ADB + `scrcpy`):** Managed out-of-process on macOS by `MirroringManager` (`Foundation.Process`), delegating video encoding/decoding and HID input injection to `adb` and `scrcpy 5.0.1` only for user-authorized paired devices.

```mermaid
flowchart TB
    subgraph macOS["macOS Application (Swift 6.4 / SwiftUI — Non-Sandboxed)"]
        MacUI["SwiftUI App (9 Navigation Sections + MenuBarExtra)"]
        AppState["AppCoordinator & SessionStateMachine"]
        DiscMac["DiscoveryService (NWBrowser / NWListener + NWPathMonitor)"]
        SecMac["SecurityManager (Keychain + CryptoKit + TLS Pinner)"]
        NetMac["TransportServer (TLS 1.3 WSS + HTTPS Endpoints)"]
        NotifMac["MacNotificationBridge (UNUserNotificationCenter)"]
        FileMac["FileTransferCoordinator + PhotoGalleryCache"]
        ClipMac["ClipboardBridge (NSPasteboard + Concealed Filter)"]
        CallMac["CallCoordinator (Level 1 Alerts + Level 2 Gate)"]
        MirMac["MirroringManager (adb + scrcpy Child Processes)"]
    end

    subgraph Android["Android Companion (Kotlin / Jetpack Compose — OnePlus Nord CE 4)"]
        AndUI["Compose UI (Pairing, Permissions, Status, Clipboard Action)"]
        FGS["MacConnectForegroundService (connectedDevice)"]
        DiscAnd["NsdDiscoveryClient (NsdManager + NetworkCallback)"]
        SecAnd["IdentityManager (AndroidKeyStore + Encrypted Prefs)"]
        NetAnd["Ktor/OkHttp TLS 1.3 Client (WSS) & HTTPS File/Photo Server"]
        NL["MacConnectNotificationListener (NotificationListenerService)"]
        BatAnd["TelemetryCollector (BatteryManager + ConnectivityManager)"]
        SafAnd["SafFileProvider + MediaStorePhotoService"]
        TelAnd["CallMonitor (Notification/PhoneState + RoleManager Probe)"]
        ClipAnd["Foreground / Tile Clipboard Pusher"]
    end

    DiscMac <-->|"Bonjour / mDNS (_macconnect._tcp.)"| DiscAnd
    NetMac <-->|"WSS /v1/ws (Events, Telemetry, Heartbeat)"| NetAnd
    FileMac <-->|"TLS 1.3 HTTPS (/v1/files/*, /v1/photos/*)"| NetAnd
    MirMac <-->|"Wireless ADB TLS + scrcpy Video/Input"| Android
```

---

## 2. Network Topology & Service Discovery

- **Topology:** Both devices operate on the same local Wi-Fi subnet (`en0` on Mac ↔ `wlan0` on OnePlus Nord CE 4). No internet relay, cloud broker, or external signaling server is used.
- **Discovery Flow:**
  - Mac publishes `_macconnect._tcp.local.` via `NWListener` advertising protocol version (`v=1.0`) and truncated Mac ID prefix (`id=...`).
  - Android uses `NsdManager.discoverServices` to locate the Mac's current IP and port when reconnecting after DHCP lease changes.
  - **Fallback:** If multicast mDNS is blocked (VPN `utun` active or router AP isolation), users scan the QR code or use last-known/manual `IP:Port`, still protected by TLS SPKI pinning.
- **Network Change Detection:** `NWPathMonitor` (macOS) and `ConnectivityManager.NetworkCallback` (Android) detect Wi-Fi drops or IP changes immediately, cancel stale sockets, and trigger fast reconnection.

---

## 3. Component Responsibilities

### macOS Application (`MacConnect/macOS/MacConnect/`)
- **`App/` & `Views/`:** `NavigationSplitView` hosting the 9 primary sections (`Dashboard`, `My Device`, `Notifications`, `Screen Mirroring`, `Remote Control`, `Files`, `Photos`, `Calls`, `Settings`) plus `MenuBarExtra` popover for quick status, connect/disconnect, mirror toggle, and notification mute.
- **`ViewModels/`:** Observable state stores (`@Observable`) driving Dashboard metrics, transfer queues, gallery pagination, and connection banners without blocking the main actor.
- **`Security/`:** `KeychainStore`, ECDSA identity management, QR challenge generator (`CIQRCodeGenerator`), per-IP rate limiter, and TLS 1.3 SPKI verification.
- **`Networking/`:** `NWListener` / `NWBrowser` discovery, TLS 1.3 HTTPS router, WebSocket frame codec, JSON envelope validator, 15s heartbeat loop, and exponential-backoff reconnect coordinator.
- **`Mirroring/`:** `MirroringManager` locating canonical `adb` and `scrcpy`, parsing `adb pair` / `adb connect` / `adb devices -l`, spawning `scrcpy` with user presets (bitrate, max-fps, max-size, rotation, fullscreen), and sending supported remote nav/screenshot commands.
- **`Notifications/`, `Files/`, `Calls/`, `Services/`:** `UNUserNotificationCenter` delegate (dedup + dismiss + conditional reply), SAF/MediaStore HTTP client with disk/memory thumbnail cache, Call Level 1/2 UI coordinator, and opt-in `NSPasteboard` bridge.

### Android Companion (`MacConnect/Android/app/src/main/java/`)
- **`pairing/` & `security/`:** CameraX/QR scanner, `AndroidKeyStore` ECDSA P-256 identity keypair, pinned Mac TLS `TrustManager`, and encrypted token storage.
- **`networking/`:** `NsdManager` browser/advertiser, OkHttp WebSocket client (reconnect + heartbeat), and embedded local TLS 1.3 Ktor/Netty HTTPS server for SAF files and `MediaStore` photos.
- **`device/`:** `MacConnectForegroundService` (`foregroundServiceType="connectedDevice"`), `BatteryManager` & Wi-Fi telemetry sampler, OS/API level capability detector, and OxygenOS battery-optimization guidance helper.
- **`notifications/`:** `NotificationListenerService` with per-app filter policy enforcement, Android 15 OTP redaction flag forwarding, `cancelNotification`, and `RemoteInput` execution.
- **`files/`:** SAF `ACTION_OPEN_DOCUMENT_TREE` root manager + `DocumentFile` streaming (`Range` support) + `MediaStore` paginated queries & `loadThumbnail` generation.
- **`calls/`:** Level 1 incoming/missed state collector + `RoleManager` (`ROLE_DIALER` / `ROLE_CALL_SCREENING`) capability probe for Level 2 actions.
- **`ui/`:** Jetpack Compose onboarding, transparent permission rationale screens, paired-device management, manual clipboard push button / Quick Settings Tile, and audit log viewer.

---

## 4. Core Sequence Diagrams

### A. Session Establishment & Reconnect Flow

```mermaid
sequenceDiagram
    participant M as macOS App
    participant A as Android Companion

    M->>M: Publish _macconnect._tcp via NWListener (TLS 1.3)
    A->>M: NsdManager resolves IP:Port
    A->>M: WSS /v1/ws Connect (Pinned TLS 1.3 + Bearer Token)
    M->>A: auth.challenge {nonce, serverTimestampMs}
    A->>M: auth.verify {nonce, clientTimestampMs, ECDSA signature, deviceInfo}
    M->>A: auth.ack {authenticated: true, sessionId}
    loop Every 15s while CONNECTED
        A->>M: system.ping {seq, sentAtMs}
        M->>A: system.pong {seq, sentAtMs, receivedAtMs, rttMs}
    end
    Note over M,A: If 2 pongs missed or Wi-Fi drops -> RECONNECTING (1s..30s backoff)
```

### B. Screen Mirroring & Remote Control Flow

```mermaid
sequenceDiagram
    participant U as User (Mac)
    participant MM as MirroringManager
    participant ADB as adb (External)
    participant SC as scrcpy (External)
    participant P as OnePlus Nord CE 4

    U->>MM: Click "Start Mirroring" (Device already MacConnect-paired)
    MM->>ADB: adb devices -l (verify authorized wireless endpoint)
    alt Not connected yet
        MM->>ADB: adb connect <phone_ip>:<adb_port>
    end
    MM->>SC: spawn scrcpy -s <target> --video-bit-rate=... --max-fps=...
    SC->>P: Push scrcpy-server over ADB TLS & start video/HID stream
    U->>SC: Keyboard / Mouse / Scroll / Nav actions inside visible window
    MM-->>U: Display active mirroring badge & bitrate/FPS status
```

### C. Two-Way SAF File & Photo Transfer Flow

```mermaid
sequenceDiagram
    participant M as Mac Files/Photos UI
    participant AS as Android HTTPS Server (TLS 1.3)
    participant SAF as SAF / MediaStore

    M->>AS: GET /v1/files/roots (Bearer Token + Pin)
    AS->>SAF: Enumerate persisted tree URIs
    AS-->>M: 200 OK {roots}
    M->>AS: GET /v1/photos/thumbnail/{id}?size=384
    AS->>SAF: ContentResolver.loadThumbnail(384x384)
    AS-->>M: 200 OK (JPEG bytes) -> NSCache on Mac
    M->>AS: POST /v1/files/upload/init {transferId, fileName, totalBytes, sha256Hex}
    AS-->>M: 201 Created
    M->>AS: PUT /v1/files/upload/{id} (Content-Range chunks)
    AS->>SAF: Stream to DocumentFile & verify SHA-256
    AS-->>M: WSS file.transfer_progress {state: "completed"}
```

---

## 5. Failure & Recovery Scenarios

| Failure Scenario | Detection Mechanism | Automated Recovery & User Feedback |
| :--- | :--- | :--- |
| **Wi-Fi brief drop / roaming** | `NWPathMonitor` / `NetworkCallback` + missed 2× heartbeats | Sockets closed cleanly; `RECONNECTING` banner shown; exponential backoff `1s..30s` + mDNS re-resolve restores session automatically. |
| **OxygenOS kills Android background service** | Mac heartbeat timeout | Android `NotificationListenerService` rebinds on notification or user opens companion; foreground service restarts with guided OxygenOS battery-exemption prompt. |
| **Wireless ADB port rotates after phone reboot** | `adb connect` fails / `adb devices` shows `offline` | `MirroringManager` discovers new `_adb-tls-connect._tcp` port via Bonjour or guides user to toggle Wireless Debugging and reconnect. |
| **File transfer interrupted mid-upload/download** | HTTP stream EOF / socket reset | Transfer marked `paused`/`failed`; retry uses `Content-Range` / HTTP `Range` from last committed byte offset and re-verifies final `sha256Hex`. |
| **Token expired or revoked on peer** | `401 ERR_UNAUTHORIZED` or WS close `4001` | Refresh attempted once via `/v1/auth/refresh`; if refresh fails or device revoked, clear local credentials and return to "Pair Device" state with clear explanation. |
| **ProtonVPN / AP Isolation blocks LAN** | Discovery timeout + active `utun` interface detected | Show actionable diagnostic tip (*"VPN active or router blocks local discovery — disable LAN blocking or enter IP manually"*). |
