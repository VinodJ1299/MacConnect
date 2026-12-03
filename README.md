# MacConnect

### Your Android phone. Seamlessly connected to your Mac.

**MacConnect** is a native macOS and Android companion application designed to bring your smartphone and Mac together through a secure local Wi-Fi connection.

Built with **SwiftUI** and **Jetpack Compose**, MacConnect provides encrypted device connectivity, real-time notifications, bidirectional clipboard synchronization, file and photo transfers, wireless screen mirroring, remote interaction, device monitoring, and call alerts.

The goal is simple: create a seamless, secure, and reliable connection between Android and macOS — without depending on cloud services for local device communication.

---

## ✨ Features

| Feature | Description |
|---|---|
| 🔐 Secure Pairing | QR-based device pairing with authenticated, encrypted communication |
| 📡 Wireless Connectivity | Automatic device discovery using Bonjour/mDNS |
| 🔔 Notification Sync | Receive Android notifications on your Mac |
| 📋 Clipboard Sync | Bidirectional clipboard synchronization with user control |
| 📁 File Transfer | Transfer files and photos between Android and macOS |
| 🖥️ Screen Mirroring | Mirror your Android screen using ADB and scrcpy |
| 🎮 Remote Interaction | Interact with your Android device through supported mirroring controls |
| 🔋 Device Monitoring | View battery, charging, network, and device information |
| 📞 Call Alerts | Receive incoming-call notifications on your Mac |
| 🔒 Privacy & Security | TLS encryption, certificate pinning, and secure credential storage |

## 🛠️ Technology Stack

<details>
<summary><strong>macOS Application</strong></summary>

- **Language:** Swift
- **UI Framework:** SwiftUI
- **Networking:** Network Framework
- **Security:** Keychain, TLS 1.3, certificate pinning
- **Device Integration:** ADB and scrcpy
</details>

<details>
<summary><strong>Android Application</strong></summary>

- **Language:** Kotlin
- **UI Framework:** Jetpack Compose
- **Architecture:** Native Android components
- **Networking:** WebSocket and HTTPS
- **Security:** Android Keystore and TLS certificate pinning
- **Device Integration:** Android system APIs, Notification Listener, Storage Access Framework
</details>

<details>
<summary><strong>Shared Communication Layer</strong></summary>

- Bonjour / mDNS device discovery
- Authenticated WebSocket communication
- HTTPS API endpoints
- JSON message envelopes and schemas
- TLS 1.3 encrypted transport
- Capability negotiation and event validation
</details>

## 🏗️ Architecture

MacConnect uses a native cross-platform architecture. The macOS application acts as the host, while the Android application operates as its companion.

```text
              ANDROID DEVICE
        ┌─────────────────────────┐
        │    MacConnect Android  │
        │                         │
        │    Kotlin + Compose     │
        │                         │
        │  Notifications          │
        │  Clipboard              │
        │  Files & Photos         │
        │  Device Telemetry       │
        │  Call Notifications     │
        └────────────┬────────────┘
                     │
              Local Wi-Fi Network
                     │
          Bonjour / mDNS Discovery
                     │
             TLS 1.3 + WSS
                     │
        ┌────────────┴────────────┐
        │                         │
        │     MacConnect macOS   │
        │                         │
        │     Swift + SwiftUI     │
        │                         │
        │  Dashboard              │
        │  Notifications          │
        │  Clipboard              │
        │  Files & Photos         │
        │  Screen Mirroring       │
        │  Device Information     │
        │  Call Alerts            │
        └─────────────────────────┘

         ADB Wireless Debugging
                + scrcpy
          (Screen Mirroring)
```

## 🔐 Security & Privacy

Security is a core part of MacConnect's architecture.

- **TLS 1.3:** Encrypted local network communication.
- **Secure Pairing:** QR-based pairing and authenticated sessions.
- **Certificate Pinning:** Helps prevent unauthorized server impersonation.
- **Keychain:** Secure storage of macOS credentials.
- **Android Keystore:** Protected Android cryptographic credentials.
- **Session Management:** Authenticated sessions, revocation, and reconnect handling.
- **Privacy Controls:** User-controlled clipboard sharing and notification privacy filtering.
- **File Integrity:** SHA-256 verification for transferred files.

MacConnect is designed around local Wi-Fi communication. Certain features, including screen mirroring, use Android Wireless Debugging and scrcpy.

## 📂 Repository Structure

```text
MacConnect/
│
├── macOS/
│   └── Native Swift + SwiftUI application
│
├── Android/
│   └── Native Kotlin + Jetpack Compose application
│
├── shared/
│   ├── protocol/
│   │   └── Communication protocol specification
│   │
│   ├── schemas/
│   │   └── JSON message schemas
│   │
│   └── documentation/
│       └── Shared interface contracts
│
├── docs/
│   ├── architecture/
│   ├── security/
│   ├── testing/
│   └── setup/
│
└── scripts/
    └── Build, verification and QA automation
```

## 💻 Primary Development Environment

| Component | Configuration |
|---|---|
| Mac | MacBook Air – Apple M5 |
| Memory | 16 GB RAM |
| Operating System | macOS 27.2.1 |
| Android Device | OnePlus Nord CE 4 |
| Android OS | OxygenOS / Android |
| Connection | Local Wi-Fi |
| Discovery | Bonjour / mDNS |
| Secure Transport | TLS 1.3, HTTPS and WebSocket |
| Screen Mirroring | ADB Wireless Debugging + scrcpy |

*The above represents the primary development and target hardware, not a minimum hardware requirement.*

## 🚀 Development Roadmap

MacConnect is developed through structured implementation phases.

| Phase | Development Area | Status |
|---:|---|---|
| 0 | Environment Discovery & Blueprint | Working |
| 1 | Requirements & Feasibility Analysis | Working |
| 2 | System Architecture & Communication Protocol | Working |
| 3 | macOS Application Foundation | Working |
| 4 | Android Companion Foundation | Working |
| 5 | Wireless Discovery & Secure Pairing | Working |
| 6 | Notification Synchronization | Working |
| 7 | Device Information & Battery Monitoring | Working |
| 8 | File & Photo Transfer | Working |
| 9 | Wireless Screen Mirroring | Working |
| 10 | Remote Control | Working |
| 11 | Call Integration | Working |
| 12 | Clipboard Synchronization | Working |
| 13 | Security & Performance Hardening | Working |
| 14 | Testing & Packaging | Working |

*Development status should be updated as implementation and physical-device validation are completed.*

## ⚙️ Requirements

### macOS
- macOS-compatible Mac
- Xcode
- Swift toolchain
- ADB
- scrcpy

### Android
- Android device
- Android Studio / Android SDK
- Kotlin and Jetpack Compose toolchain
- Wireless Debugging enabled for screen mirroring

### Network
- Both devices connected to the same local Wi-Fi network
- Local network discovery permitted
- Required application permissions granted

## 📌 Project Goals

MacConnect aims to provide:

- A seamless Android-to-Mac experience.
- Secure, encrypted local communication.
- Reliable synchronization across devices.
- Native user experiences on both platforms.
- Transparent privacy and permission controls.
- A modular architecture that can evolve with future features.

## ⚠️ Current Limitations

- Some Android features depend on OS version and manufacturer restrictions.
- Screen mirroring requires ADB and scrcpy.
- Call audio forwarding is not supported by the current architecture.
- Certain call-control operations require privileged Android roles.
- Background clipboard access is restricted by Android.
- Some features require explicit permissions and user interaction.

## 📜 License

This project is licensed under the **MIT License**.

See the [LICENSE](LICENSE) file for details.

---

<div align="center">

### MacConnect

**One connection. Two devices. A seamless experience.**

Built with ❤️ using Swift, SwiftUI, Kotlin and Jetpack Compose.

</div>
