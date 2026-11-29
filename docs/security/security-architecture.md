# MacConnect — Security Architecture & Threat Model

## 1. Security Objectives & Trust Boundaries

MacConnect operates over shared local Wi-Fi networks where untrusted devices may coexist on the same subnet. Every protocol flow enforces **mutual cryptographic trust**, **zero unauthenticated data access**, **least-privilege Android & macOS permissions**, and **explicit user consent**.

```mermaid
flowchart TB
    LAN["Untrusted Local Wi-Fi Subnet"]
    subgraph MacBoundary["macOS Trust Boundary (Non-Sandboxed Hardened App)"]
        NW["NWListener TLS 1.3 + Rate Limiter"]
        KC["macOS Keychain (SecKey + Tokens)"]
        Proc["MirroringManager (Pinned ADB + scrcpy)"]
    end
    subgraph AndroidBoundary["Android Trust Boundary (OnePlus Nord CE 4)"]
        Ktor["TLS 1.3 HTTPS Server + Pinning OkHttp WS"]
        KS["AndroidKeyStore (Hardware-Backed ECDSA)"]
        SAF["SAF + MediaStore + NotificationListener"]
    end

    LAN -->|"Pre-Auth: /v1/pair/request ONLY"| NW
    NW <-->|"TLS 1.3 + SPKI Pin + Bearer + ECDSA Nonce"| Ktor
    NW --- KC
    Ktor --- KS
    Proc -->|"User-Authorized Wireless ADB TLS"| AndroidBoundary
```

---

## 2. Threat Model (STRIDE Summary)

| Threat | Target | Impact | Control |
| :--- | :--- | :--- | :--- |
| **Spoofing** | Rogue phone/laptop impersonates paired peer on LAN | Unauthorized notification/file/remote access | Immutable `deviceId` (SHA-256 of ECDSA P-256 pubkey) + TLS 1.3 SPKI pinning + signed WebSocket nonce (`auth.verify`). |
| **Tampering** | LAN MITM alters file bytes, notification actions, or protocol messages | Corrupted files or injected commands | TLS 1.3 AEAD encryption + SHA-256 checksum verification (`sha256Hex`) on every file transfer. |
| **Repudiation / Hidden Access** | Silent remote control or unlogged pairing/transfers | Undetected unauthorized phone interaction | Local rolling audit log for pairing, revocation, file transfers, and mirroring sessions; visible session indicator required for `scrcpy`. |
| **Information Disclosure** | Packet sniffing, password-manager clipboard leakage, OTP scraping | Exposure of sensitive messages/files/tokens | TLS 1.3 transport; `ConcealedType` pasteboard skip; Android 15 OTP redaction honored; secrets stored only in Keychain / AndroidKeyStore. |
| **Denial of Service** | LAN flood against pairing or HTTPS server | Battery drain / UI freeze | Per-IP sliding-window rate limiter on `/v1/pair/request` and `/v1/auth/*`, connection caps, max payload sizes in schemas. |
| **Elevation of Privilege** | Path traversal in file uploads or command injection via `adb`/`scrcpy` | Arbitrary file overwrite or shell execution | Strict SAF `DocumentFile` URI scoping + `fileName` regex (`^[^/\\\x00]+$`); `Process()` launched with argument arrays (`executableURL` + `[String]`), never `/bin/sh -c`. |

---

## 3. Transport Security (TLS 1.3) & Certificate/Public-Key Pinning

- **Minimum TLS Version:** **TLS 1.3** (`tls_protocol_version_t.TLSv13` in `NWProtocolTLS`; `ConnectionSpec.RESTRICTED_TLS` / TLS 1.3 in OkHttp/Ktor). Legacy TLS 1.0/1.1/1.2 and plaintext HTTP/WS are disabled.
- **Per-Installation Self-Signed Leaf Certificates:** Each Mac and Android installation generates a local ECDSA P-256 TLS certificate bound to its hardware/Keychain identity.
- **Out-of-Band Pinning:**
  - During QR pairing, the Mac embeds `certFingerprint` (64-hex SHA-256 of its TLS SubjectPublicKeyInfo DER bytes) inside the QR code.
  - Android verifies the server's SPKI SHA-256 against `certFingerprint` inside `TrustManager` / OkHttp `CertificatePinner` **before** sending `pairing_request`.
  - Android sends `clientCertFingerprint` inside its signed `pairing_request`, allowing Mac to pin Android's HTTPS server certificate on subsequent connections.
  - Any pin mismatch aborts the connection immediately with `ERR_UNAUTHORIZED` and prompts the user to re-pair if the peer was reinstalled.

---

## 4. QR Pairing Security & Device Identity

- **Challenge Properties:** 128-bit CSPRNG token (`SecRandomCopyBytes` / `SecureRandom`), base64url encoded, **120-second TTL**, **single-use** (invalidated immediately upon first attempt—valid or invalid).
- **Proof of Possession:** Android signs `challenge || macDeviceId || certFingerprint` using its `AndroidKeyStore` ECDSA P-256 private key (`proofSignatureBase64`).
- **Interactive Mac Confirmation:** Even with a valid QR challenge, MacConnect **always** requires an explicit click ("Allow [Device Model]") on the Mac UI before issuing tokens.

---

## 5. Token Lifecycle & Key Storage

### macOS Keychain (`Security.framework`)
- Stores Mac ECDSA private identity key, peer `devicePubKey`, peer `certFingerprint`, and issued token SHA-256 hashes (server never needs to retain raw bearer tokens after issuance, or stores client-side tokens when acting as client).
- Keychain attributes: `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` (never synced to iCloud Keychain), scoped to MacConnect service identifier.

### Android Keystore (`AndroidKeyStore`)
- Long-term device identity keypair generated inside `AndroidKeyStore` (`KeyProperties.PURPOSE_SIGN`, `EC`, `secp256r1`, hardware-backed TEE/StrongBox when available on Snapdragon 7 Gen 3). Private key never leaves hardware boundary.
- `accessToken`, `refreshToken`, and pinned `macCertFingerprint` encrypted via an `AndroidKeyStore` AES-256-GCM wrapping key (`EncryptedSharedPreferences` / Jetpack Security Crypto replacement / Tink AEAD).

### Expiration & Rotation
- **`accessToken`:** 256-bit random token, **24-hour TTL**.
- **`refreshToken`:** 256-bit random token, **30-day idle TTL**, **single-use rotation** via `POST /v1/auth/refresh`. If a previously rotated refresh token is replayed, MacConnect treats it as token theft, immediately revokes the device, and closes all active sessions.

---

## 6. Authorization Boundaries & Replay Protection

- **Pre-Auth Surface:** Unauthenticated peers can only hit `POST /v1/pair/request`. Every other HTTPS endpoint returns `401 ERR_UNAUTHORIZED`.
- **WebSocket Post-Connect Auth:** Upgrading `/v1/ws` requires a valid `Authorization: Bearer` header **plus** completing `auth.challenge` → `auth.verify` (signed nonce + timestamp within `±300s` clock skew).
- **Replay Protection:**
  - Every envelope carries a UUID v4 `id` and UTC `timestamp`.
  - Messages outside `±300,000 ms` of local clock are rejected.
  - A bounded sliding cache (5-minute TTL, max 10,000 IDs) rejects duplicate `id` values on sensitive state-changing actions (`notification.action_request`, `file.transfer_init`, `call.action_request`, `auth.*`).

---

## 7. Rate Limiting

| Endpoint / Surface | Limit | Action on Exceed |
| :--- | :--- | :--- |
| `POST /v1/pair/request` | 5 attempts / minute per source IP | Return `429 ERR_RATE_LIMITED` + 5-minute cooldown; invalidate active QR challenge after 3 bad challenges |
| `POST /v1/auth/refresh` & `WSS /v1/ws` handshake | 10 failed attempts / minute per IP | Exponential backoff cooldown + security audit log entry |
| File upload chunks / API burst | Max 4 concurrent streams per authenticated device | Backpressure (`429`) to prevent memory/CPU exhaustion |

---

## 8. Data Privacy, Secure File Transfer & Process Execution

- **Data Privacy:**
  - Explicit permission rationale screens on Android prior to every OS prompt.
  - Per-app notification allow/deny filters + optional content masking in Mac notifications.
  - Android 15 sensitive/OTP notification redaction honored natively.
  - Mac clipboard observer ignores `org.nspasteboard.ConcealedType`, `AutoGeneratedType`, and `TransientType`; Android → Mac clipboard is strictly manual.
- **Secure File Transfer:**
  - Android strictly uses **Storage Access Framework (`DocumentFile`)** tree URIs persisted by the user—never `MANAGE_EXTERNAL_STORAGE` or raw `/sdcard/` path concatenation.
  - `fileName` validated against `^[^/\\\x00]+$` (rejecting `/`, `\`, NUL, `.`, `..`).
  - Downloads on macOS write to `.macconnect.part` temporary files inside the user-selected folder, verify `sha256Hex`, and atomically rename on completion.
- **Process Execution Security (`adb` & `scrcpy`):**
  - **Zero shell invocation:** `MirroringManager` uses `Foundation.Process` with explicit `executableURL` and an array of validated arguments—never `sh -c` or string interpolation.
  - `adb` serial/target is verified against the paired device's authorized wireless ADB identity before launching `scrcpy`.
  - Active mirroring displays a persistent macOS status bar/window badge.

---

## 9. Logging, Sensitive-Data Redaction & Device Revocation

- **Redacted Audit & Diagnostic Logging:**
  - Never log `accessToken`, `refreshToken`, `challenge`, `signatureBase64`, `textUtf8` (clipboard content), notification titles/bodies, or file contents.
  - Log structured metadata only (event type, truncated `deviceId` prefix `8 chars`, status code, byte counts, RTT).
- **Device Revocation:**
  - Available in one click from macOS `Settings` / `My Device` and Android Companion.
  - Revocation deletes Keychain/Keystore trust entries, broadcasts `auth.revoke` (best-effort if online), terminates WebSocket & HTTPS sessions, and executes `adb disconnect <host:port>` for any active wireless mirroring link.
