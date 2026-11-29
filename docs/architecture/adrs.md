# Architectural Decision Records (ADRs)

## ADR-001: Non-Sandboxed macOS App with Out-of-Process `adb` & `scrcpy` (MVP)
- **Status:** Accepted (Phase 2)
- **Context:** macOS App Sandbox forbids spawning arbitrary external binaries outside the app container (`/opt/homebrew/bin/scrcpy` and `adb`). Additionally, Homebrew's `ffmpeg` dependency for `scrcpy` is licensed under `GPL-3.0-or-later`.
- **Decision:** Build MacConnect for macOS as a **non-sandboxed native Swift/SwiftUI application** (Hardened Runtime for local/Developer-ID use) that manages user/Homebrew-installed `adb` and `scrcpy` out-of-process via `Foundation.Process`.
- **Consequences:** Enables full `scrcpy 5.0.1` + `adb 37.0.1` mirroring/HID control without duplicating video codecs or triggering GPL-3.0 bundling obligations in MVP. Revisit LGPL-only `ffmpeg` bundling only if Mac App Store distribution is pursued later.

## ADR-002: Dual-Plane Separation (TLS Control/Data vs. Wireless ADB/scrcpy)
- **Status:** Accepted (Phase 2)
- **Context:** Screen video encoding + low-latency HID input requires MediaCodec hardware pipelines already solved by `scrcpy`, whereas notifications, SAF files, photos, telemetry, and pairing need an independent, authenticated application protocol.
- **Decision:** Keep MacConnect's TLS 1.3 HTTPS + WebSocket protocol completely independent from `adb`/`scrcpy`, using `MirroringManager` solely for screen mirroring and remote input.
- **Consequences:** Notifications, files, photos, battery, and calls work over pure companion Wi-Fi even when Wireless Debugging is turned off; mirroring starts cleanly on demand.

## ADR-003: TLS 1.3 with Out-of-Band QR Certificate Pinning
- **Status:** Accepted (Phase 2)
- **Context:** Local Wi-Fi devices cannot use public CA-issued certificates for ephemeral LAN IP addresses (`10.x.x.x` / `192.168.x.x`).
- **Decision:** Use self-signed ECDSA P-256 certificates on both peers, mandating TLS 1.3 and exchanging 64-hex SPKI SHA-256 fingerprints out-of-band via the pairing QR code and signed pairing request.
- **Consequences:** Eliminates MITM attacks on shared Wi-Fi without relying on internet access or insecure trust-all TLS delegates.

## ADR-004: `connectedDevice` Foreground Service + SAF (No `MANAGE_EXTERNAL_STORAGE`)
- **Status:** Accepted (Phase 2)
- **Context:** Android 14/15 enforces strict `foregroundServiceType` declarations and limits `dataSync` foreground service runtimes; Google Play and Android privacy guidelines discourage `MANAGE_EXTERNAL_STORAGE`.
- **Decision:** Use `foregroundServiceType="connectedDevice"` for active companion sessions, Storage Access Framework (`ACTION_OPEN_DOCUMENT_TREE`) for folder access, and `MediaStore` (`READ_MEDIA_VISUAL_USER_SELECTED` compatible) for photos.
- **Consequences:** Complies fully with Android 14–16+ policies and respects user-scoped folder/photo grants.

## ADR-005: Capability-Gated 3-Level Call Architecture
- **Status:** Accepted (Phase 2)
- **Context:** Android blocks third-party cellular call audio capture (`CAPTURE_AUDIO_OUTPUT`) and restricts call answer/decline to `RoleManager` (`ROLE_DIALER` / `ROLE_CALL_SCREENING`) apps.
- **Decision:** Implement Level 1 (call notifications) unconditionally via `NotificationListenerService`; gate Level 2 (answer/decline/end) strictly behind `RoleManager.isRoleHeld(...)`; explicitly mark Level 3 (cellular audio forwarding) unsupported in schema (`audioForwardingSupported: false`), docs, and UI.
- **Consequences:** Zero misleading UI controls and full compliance with Android Telecom security boundaries.

## ADR-006: Explicit Opt-In Clipboard Sync Respecting Android 10+ Restrictions
- **Status:** Accepted (Phase 2)
- **Context:** Android 10+ denies background clipboard reads to non-IME apps; silent clipboard scraping violates user privacy.
- **Decision:** Support Mac → Android push with `NSPasteboard` concealed-type exclusions (`org.nspasteboard.ConcealedType`), and implement Android → Mac strictly via explicit foreground UI button or Quick Settings Tile (`originTrigger` = `manual_button` | `quick_tile`).
- **Consequences:** Respects OS security without Accessibility Service workarounds.
