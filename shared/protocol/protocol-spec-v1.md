# MacConnect Wire Protocol Specification — v1.0

**Protocol ID:** `macconnect.v1`  
**Transport:** TLS 1.3 over Local Wi-Fi (HTTPS + WebSocket)  
**Discovery:** Bonjour / mDNS (`_macconnect._tcp.local.`) with manual `IP:Port` fallback  
**Schema Dialect:** JSON Schema Draft 2020-12 (`shared/schemas/*.schema.json`)

---

## 1. Protocol Versioning

- Every JSON envelope carries `"version": "1.0"` (`MAJOR.MINOR`).
- **Major version** increments on breaking envelope/handshake changes. Unsupported major versions MUST fail closed with `ERR_UNSUPPORTED_VERSION` (`426 Upgrade Required` on HTTPS or WebSocket close code `4002`).
- **Minor version** increments only on backward-compatible additive optional fields. Unknown optional fields in payloads MUST be ignored gracefully while unknown envelope top-level fields MUST be rejected (`additionalProperties: false`).
- Negotiated capabilities are exchanged during `auth.verify` and `device.info` using explicit feature flags (`capabilities` object) rather than inferring support from OS strings alone.

---

## 2. Device Identification

- **Immutable Device ID (`deviceId`):** 64-character lowercase hex SHA-256 digest of the device's long-term ECDSA P-256 public key (SPKI DER bytes):
  - **Android:** Generated inside `AndroidKeyStore` (`EC`, `secp256r1`), non-exportable private key.
  - **macOS:** Generated using `CryptoKit` / `Security` (`SecKey` ECDSA P-256), stored in macOS Keychain.
- **Certificate Pinning Fingerprint (`certFingerprint`):** 64-character lowercase hex SHA-256 digest of the TLS leaf certificate's SPKI DER bytes, exchanged out-of-band via QR code during pairing.
- **Duplicate Device Handling:** Peers are keyed exclusively by `deviceId`, never by mutable Wi-Fi IP address or hostname. If a newly discovered mDNS instance resolves to an already-trusted `deviceId`, the active connection pool updates the endpoint address seamlessly without creating a duplicate device record.

---

## 3. Discovery (Bonjour / mDNS)

- **Mac Service Advertisement (`NWListener`):**
  - Service type: `_macconnect._tcp.` (domain `local.`)
  - TXT Record keys (strictly non-sensitive):
    - `v=1.0` (protocol version)
    - `id=<first 16 hex chars of Mac deviceId>` (short hint for paired lookup; full verification happens inside TLS)
    - `name=<user-facing Mac name>`
    - `cap=ws,https`
- **Android Service Advertisement / Discovery (`NsdManager`):**
  - Android discovers `_macconnect._tcp.` when searching for paired Macs, and optionally advertises `_macconnect-companion._tcp.` only while actively awaiting reconnect from a trusted Mac (with no PII or tokens in TXT records).
- **Manual Fallback:** If mDNS multicast is blocked (VPN `utun` or AP client isolation), the user can scan the QR payload (`ip`, `port`) or enter `IP:Port` directly; TLS certificate pinning still enforces identity verification.

---

## 4. Pairing Handshake (QR + Ephemeral Challenge + Confirmation)

1. **QR Generation (Mac):**
   Mac generates an ephemeral 6-digit numeric / 128-bit random challenge (`challengeToken`, base64url, **120-second TTL**), ensures its TLS 1.3 server listener is active on an ephemeral/configured local port, and renders a QR payload conforming to `pairing.schema.json#/$defs/qrPayload`:
   ```json
   {
     "kind": "qr_payload",
     "v": "1.0",
     "ip": "10.220.126.145",
     "port": 51443,
     "macDeviceId": "<64-hex>",
     "certFingerprint": "<64-hex>",
     "challenge": "<base64url-128bit>",
     "expiresAtMs": 1795938341000
   }
   ```
2. **TLS Connect & Pinning Verification (Android):**
   Android scans the QR code, opens a TLS 1.3 connection to `https://<ip>:<port>/v1/pair/request`, and verifies the server certificate's SPKI SHA-256 matches `certFingerprint` **before** transmitting any payload.
3. **Pairing Request (`POST /v1/pair/request`):**
   Android sends `pairingRequest` containing `challenge`, `deviceInfo`, `devicePubKeyPem` (or base64 SPKI), and `clientCertFingerprint`, signed with its Keystore private key (`proofSignature` over `challenge || macDeviceId || certFingerprint`).
4. **Mac Interactive Confirmation:**
   Mac validates:
   - Challenge exists, is unused (single-use), and `now <= expiresAtMs`.
   - Rate limiter allows request (`<= 5` pairing attempts per source IP per minute; lockout 5 minutes on repeated failure).
   - `proofSignature` verifies against `devicePubKey`.
   Mac displays an interactive confirmation dialog: *"Allow OnePlus Nord CE 4 (`deviceId` prefix) to pair?"*.
5. **Pairing Completion (`POST /v1/pair/confirm` or response):**
   Upon user approval, Mac issues:
   - Scoped `accessToken` (256-bit cryptographically random opaque/HMAC token, 24h TTL)
   - `refreshToken` (256-bit random token, 30-day idle TTL)
   - `macCertFingerprint` & `macDeviceId`
   Both sides persist trust metadata in macOS Keychain and Android Keystore / encrypted prefs.

---

## 5. Authentication & Authorization

- **HTTPS Requests:** Must include `Authorization: Bearer <accessToken>` plus pinned TLS 1.3 session and `X-MacConnect-Device-Id: <deviceId>` header (matched against the token's bound `deviceId`).
- **WebSocket Upgrade (`WSS /v1/ws`):**
  1. Client opens TLS 1.3 WebSocket with `Authorization: Bearer <accessToken>` and `X-MacConnect-Device-Id`.
  2. Server sends `auth.challenge` (`nonce`, `serverTimestampMs`) immediately on open.
  3. Client replies within 5s with `auth.verify` containing `nonce`, `clientTimestampMs`, `signature` (ECDSA signature over `nonce || deviceId || clientTimestampMs`), and `deviceInfo`.
  4. Server verifies token hash, device key signature, and clock skew (`|now - clientTimestampMs| <= 300_000` ms), then marks the WebSocket session `AUTHENTICATED`. Unauthenticated sockets sending any other message type are terminated immediately with close code `4001` (`ERR_UNAUTHORIZED`).
- **Token Refresh & Revocation:**
  - `POST /v1/auth/refresh` exchanges a valid `refreshToken` for rotated `accessToken` + `refreshToken` (single-use rotation; reuse of an old refresh token revokes the entire device trust).
  - `POST /v1/auth/revoke` (from either peer) immediately deletes credentials and terminates active WSS/HTTPS/ADB sessions.

---

## 6. WebSocket Message Envelope

All real-time control and event messages on `WSS /v1/ws` MUST conform to `shared/schemas/envelope.schema.json`:

```json
{
  "id": "550e8400-e29b-41d4-a716-446655440000",
  "type": "telemetry.battery",
  "timestamp": 1795938221000,
  "correlationId": "660e8400-e29b-41d4-a716-446655440001",
  "deviceId": "a1b2c3...64hex",
  "version": "1.0",
  "payload": {}
}
```

- `id` (required, UUID v4): Unique per message; used for deduplication and replay window checks (sliding cache of recent IDs over 5 minutes).
- `type` (required, `domain.action`): Identifies payload schema.
- `timestamp` (required, int64 ms): Sender UTC epoch milliseconds.
- `correlationId` (optional, UUID v4): Links responses/acks/errors to originating request `id`.
- `deviceId` (required, 64-hex): Sender's immutable device ID.
- `version` (required, `"1.0"`): Protocol schema version.
- `payload` (required, object): Validated against the message-type-specific schema.

---

## 7. Complete Message Types & Payloads

| Message `type` | Direction | Schema File | Purpose |
| :--- | :--- | :--- | :--- |
| `auth.challenge` | Mac → Android | `auth.schema.json` | Post-connect nonce challenge |
| `auth.verify` | Android → Mac | `auth.schema.json` | Signed challenge + device info |
| `auth.ack` | Mac → Android | `auth.schema.json` | Session authenticated & permissions summary |
| `system.ping` | Bidirectional | `heartbeat.schema.json` | Liveness & RTT probe |
| `system.pong` | Bidirectional | `heartbeat.schema.json` | Heartbeat reply (`correlationId` = ping `id`) |
| `system.error` | Bidirectional | `error.schema.json` | Structured protocol/execution error |
| `device.info` | Bidirectional | `device-info.schema.json` | Hardware, OS, capabilities sync |
| `telemetry.battery` | Android → Mac | `battery.schema.json` | Battery %, charging, Wi-Fi RSSI, link speed |
| `notification.posted` | Android → Mac | `notification.schema.json` | New/updated notification event |
| `notification.removed` | Android → Mac | `notification.schema.json` | Notification cleared on phone |
| `notification.dismiss_request` | Mac → Android | `notification.schema.json` | User dismissed notification on Mac |
| `notification.action_request` | Mac → Android | `notification.schema.json` | User invoked supported action/RemoteInput |
| `notification.filter_policy` | Mac → Android | `notification.schema.json` | Per-app allow/deny & masking preferences |
| `file.transfer_progress` | Bidirectional | `file-transfer.schema.json` | Chunked upload/download byte progress |
| `file.transfer_control` | Bidirectional | `file-transfer.schema.json` | `pause` / `resume` / `cancel` transfer |
| `clipboard.push` | Bidirectional | `clipboard.schema.json` | Opt-in UTF-8 clipboard transfer |
| `clipboard.ack` | Bidirectional | `clipboard.schema.json` | Delivery/exclusion status |
| `call.event` | Android → Mac | `call-event.schema.json` | L1 incoming/active/missed call status |
| `call.action_request` | Mac → Android | `call-event.schema.json` | L2 action (`answer`/`decline`/`end`) if role granted |

---

## 8. HTTPS Endpoints (TLS 1.3)

| Method & Path | Auth | Request / Response Schema | Notes |
| :--- | :--- | :--- | :--- |
| `POST /v1/pair/request` | Challenge + Pinning | `pairing.schema.json` | Initiates pairing; triggers Mac user prompt |
| `POST /v1/auth/refresh` | Refresh Token + Pinning | `auth.schema.json` | Rotates access & refresh tokens |
| `POST /v1/auth/revoke` | Bearer Token | `auth.schema.json` | Revokes device trust & drops sessions |
| `GET /v1/device/info` | Bearer Token | `device-info.schema.json` | Fetch current device info & capabilities |
| `GET /v1/files/roots` | Bearer Token | `file-transfer.schema.json` | List user-authorized SAF tree roots |
| `GET /v1/files/list?rootId=...&entryId=...` | Bearer Token | `file-transfer.schema.json` | Browse SAF folder children |
| `GET /v1/files/download?entryId=...` | Bearer Token | Binary stream + `Range` | Supports HTTP `206 Partial Content` resume & `ETag` |
| `POST /v1/files/upload/init` | Bearer Token | `file-transfer.schema.json` | Negotiate upload ID, collision policy (`rename`/`skip`/`overwrite`), size, SHA-256 |
| `PUT /v1/files/upload/{transferId}` | Bearer Token | `Content-Range` binary chunk | Resumable chunk upload into SAF target |
| `GET /v1/photos/list?cursor=...&limit=...&mediaType=...&sort=...` | Bearer Token | `file-transfer.schema.json` | Paginated `MediaStore` listing |
| `GET /v1/photos/thumbnail/{mediaId}?size=384` | Bearer Token | JPEG/WebP binary | Server-resized thumbnail (`ContentResolver.loadThumbnail`) |
| `GET /v1/photos/download/{mediaId}` | Bearer Token | Binary stream + `Range` | Full-resolution photo/video download |
| `POST /v1/photos/batch-download` | Bearer Token | `file-transfer.schema.json` | Streams/archives multi-select photos |

---

## 9. Connection Lifecycle, Heartbeats & Reconnection

- **States:** `DISCONNECTED` → `DISCOVERING` → `CONNECTING_TLS` → `AUTHENTICATING` → `CONNECTED` → `RECONNECTING` (or `REVOKED` / `AUTH_FAILED`).
- **Heartbeat:** Every **15 seconds** while `CONNECTED`, client sends `system.ping` with monotonic `seq` and `sentAtMs`. Peer replies with `system.pong` echoing `correlationId`. Computed `rttMs` updates Dashboard latency.
- **Timeout & Reconnect:** Missing **2 consecutive pongs** (30s) or `NWPathMonitor` / `NetworkCallback` path loss transitions to `RECONNECTING` with exponential backoff + jitter: `1s → 2s → 4s → 8s → 16s → 30s (cap)`.
- **Network Change:** On Wi-Fi SSID/IP change, immediately cancel stalled sockets, re-trigger Bonjour browse (`NWBrowser` / `NsdManager`), and reconnect cleanly without user re-pairing.

---

## 10. Standardized Error Codes

| Code | HTTP / WS Status | Retryable | Meaning |
| :--- | :--- | :--- | :--- |
| `ERR_INVALID_ENVELOPE` | 400 / WS 1003 | No | Malformed JSON or schema validation failure |
| `ERR_UNSUPPORTED_VERSION` | 426 / WS 4002 | No | Incompatible protocol major version |
| `ERR_UNAUTHORIZED` | 401 / WS 4001 | No | Missing, expired, or revoked token / failed signature |
| `ERR_CHALLENGE_EXPIRED` | 403 | No | Pairing QR challenge expired (>120s) or already consumed |
| `ERR_RATE_LIMITED` | 429 | Yes | Too many pairing/auth failures; honor `retryAfterMs` |
| `ERR_PAIRING_REJECTED` | 403 | No | Mac user declined pairing confirmation |
| `ERR_PERMISSION_MISSING` | 403 | No | Required Android permission/SAF grant/Role not granted |
| `ERR_CAPABILITY_UNSUPPORTED` | 501 | No | Feature unsupported by OS (e.g., L3 cellular audio, L2 without role) |
| `ERR_TRANSFER_CONFLICT` | 409 | No | Destination file collision under `fail` policy |
| `ERR_TRANSFER_CHECKSUM` | 422 | Yes | SHA-256 mismatch on completed chunked transfer |
| `ERR_NOT_FOUND` | 404 | No | File/photo/notification ID no longer exists |
| `ERR_INTERNAL` | 500 | Yes | Unexpected local I/O or subsystem failure |
