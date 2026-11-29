# Phase 1 — Feasibility & Test Readiness Checklist

## 1. Environment & Tooling Verification
Verified via [`scripts/verify_environment.sh`](../../scripts/verify_environment.sh):
- [x] Apple Silicon M5 host (`arm64`), macOS `27.2.1`, 251 GiB free storage
- [x] Swift `6.4.2` & Apple Command Line Tools available
- [x] `adb` (`37.0.1-15733141`) & `scrcpy` (`5.0.1`) installed and executable
- [x] Wi-Fi (`en0`), mDNS (`dns-sd`), Bluetooth (`Apple N1`) active
- [ ] Full `Xcode.app` installed (needed for Phase 3 `.app` target & entitlements)
- [ ] JDK 21 installed & `JAVA_HOME` configured (needed for Phase 4 Android Gradle builds)
- [ ] `ANDROID_HOME` exported & `cmdline-tools` installed
- [ ] OnePlus Nord CE 4 physical device connected over USB or Wireless Debugging for OS/API profiling

## 2. Physical Device vs. Simulated Test Boundaries

| Capability | Mac + Emulator / Unit Test | Requires Physical OnePlus Nord CE 4 |
| :--- | :--- | :--- |
| Protocol JSON Envelope & Schema Validation | Yes | No |
| TLS 1.3 Pinning, Challenge Expiry, Rate Limiting | Yes | Final E2E check |
| Bonjour/mDNS Discovery & Network Drop Recovery | Partial (localhost/LAN) | Yes (real Wi-Fi + OxygenOS sleep behavior) |
| QR Camera Pairing & Android Keystore Hardware Backing | Unit tests (mock camera/key) | Yes |
| Notification Sync & OxygenOS Battery Optimization | Emulator partial | Yes |
| SAF File Transfer & `MediaStore` 50MP Photo Thumbnails | Emulator partial | Yes |
| Wireless ADB + `scrcpy` Latency & Input Control | No (requires hardware encoder) | Yes |
| Call Level 1 (Cellular Ring/Missed) & Level 2 (`RoleManager`) | Mock Telecom/Notification tests | Yes (real SIM/cellular call) |
| Call Level 3 (Cellular Audio Forwarding) | N/A — OS Unsupported | N/A — Explicitly out of scope |
