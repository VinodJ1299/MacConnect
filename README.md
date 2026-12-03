# MacConnect

Native macOS (Swift + SwiftUI) and Android (Kotlin + Jetpack Compose) companion providing encrypted Wi-Fi connectivity, notifications, device telemetry, SAF file & photo transfer, wireless screen mirroring (`adb` + `scrcpy`), remote interaction, and capability-gated call alerts.

**Primary Target Hardware:**
- **Mac:** MacBook Air (Apple M5, 16 GB RAM, macOS 27.2.1)
- **Phone:** OnePlus Nord CE 4 (adaptive Android OS / OxygenOS detection)
- **Transport:** Local Wi-Fi only (Bonjour/mDNS discovery, TLS 1.3 HTTPS + WebSocket, ADB Wireless Debugging + `scrcpy`)

## Repository Structure

```text
MacConnect/ (Workspace root)
├── macOS/                  # Phase 3+: Native Swift + SwiftUI macOS application
├── Android/                # Phase 4+: Native Kotlin + Jetpack Compose companion
├── shared/
│   ├── protocol/           # Phase 2+: Independent wire protocol specification
│   ├── schemas/            # Phase 2+: JSON Schemas for validated message envelopes
│   └── documentation/      # Shared interface contracts
├── docs/
│   ├── architecture/       # Requirements, feasibility, and system architecture
│   ├── security/           # Threat model, TLS pinning, Keychain/Keystore design
│   ├── testing/            # Test strategy, physical device matrix, benchmarks
│   └── setup/              # Environment audit, prerequisites, and licensing
└── scripts/                # Verification, build, and QA automation scripts
```

## Development Phases

| Phase | Name | Status |
| :--- | :--- | :--- |
| 0 | Environment Discovery & Blueprint | **Working** |
| 1 | Requirements & Feasibility Analysis | **Working** |
| 2 | System Architecture & Communication Protocol | **Working** |
| 3 | macOS Application Foundation | **Working** |
| 4 | Android Companion Foundation | **Working** |
| 5 | Wireless Discovery & Secure Pairing | **Working** |
| 6 | Notification Synchronization | **Working** |
| 7 | Device Information & Battery Monitoring | **Working** |
| 8 | File & Photo Transfer | **Working** |
| 9 | Wireless Screen Mirroring | **Working** |
| 10 | Remote Control | **Working** |
| 11 | Call Integration | **Working** |
| 12 | Clipboard Synchronization | **Working** |
| 13 | Security & Performance Hardening | **Working** |
| 14 | Testing & Packaging | **Working** |
