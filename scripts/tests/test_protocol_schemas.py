#!/usr/bin/env python3
"""Automated schema and protocol consistency tests for MacConnect Phase 2."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parent
sys.path.insert(0, str(SCRIPTS_DIR))

from validate_protocol_schemas import (  # noqa: E402
    SchemaValidationError,
    check_all_schemas_structure,
    check_protocol_doc_consistency,
    load_schemas,
    validate_instance,
)

DEVICE_ID = "a" * 64
MAC_ID = "b" * 64
CERT_FP = "c" * 64
SHA256 = "d" * 64
UUID_1 = "550e8400-e29b-41d4-a716-446655440000"
UUID_2 = "660e8400-e29b-41d4-a716-446655440001"
TS_NOW = 1795938221000


def sample_device_info() -> dict:
    return {
        "deviceId": DEVICE_ID,
        "platform": "android",
        "deviceName": "OnePlus Nord CE 4",
        "manufacturer": "OnePlus",
        "model": "CPH2613",
        "osVersion": "15",
        "apiLevel": 35,
        "appVersion": "1.0.0",
        "capabilities": {
            "wirelessAdb": True,
            "notificationSync": True,
            "safFiles": True,
            "mediaStorePhotos": True,
            "callNotifications": True,
            "callControlRole": "none",
            "clipboardPush": True,
        },
    }


class ProtocolSchemaTestSuite(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.schemas = load_schemas(REPO_ROOT / "shared" / "schemas")

    def test_all_schemas_valid_draft_2020_12(self) -> None:
        checked = check_all_schemas_structure(self.schemas)
        self.assertEqual(len(checked), 11)

    def test_protocol_doc_matches_schemas(self) -> None:
        types, codes = check_protocol_doc_consistency(
            REPO_ROOT / "shared" / "protocol" / "protocol-spec-v1.md", self.schemas
        )
        self.assertIn("telemetry.battery", types)
        self.assertIn("ERR_UNAUTHORIZED", codes)

    def test_envelope_valid_and_invalid(self) -> None:
        valid = {
            "id": UUID_1,
            "type": "telemetry.battery",
            "timestamp": TS_NOW,
            "correlationId": UUID_2,
            "deviceId": DEVICE_ID,
            "version": "1.0",
            "payload": {"levelPercent": 82},
        }
        validate_instance(valid, "envelope.schema.json", self.schemas)

        # Reject wrong version
        bad_ver = dict(valid, version="2.0")
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_ver, "envelope.schema.json", self.schemas)

        # Reject unexpected extra field
        bad_extra = dict(valid, injected="evil")
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_extra, "envelope.schema.json", self.schemas)

        # Reject malformed UUID
        bad_uuid = dict(valid, id="not-a-uuid")
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_uuid, "envelope.schema.json", self.schemas)

    def test_device_info_valid_and_invalid(self) -> None:
        info = sample_device_info()
        validate_instance(info, "device-info.schema.json", self.schemas)

        bad_cap = sample_device_info()
        bad_cap["capabilities"]["callControlRole"] = "root_override"
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_cap, "device-info.schema.json", self.schemas)

    def test_pairing_flows_valid_and_invalid(self) -> None:
        qr = {
            "kind": "qr_payload",
            "v": "1.0",
            "ip": "10.220.126.145",
            "port": 51443,
            "macDeviceId": MAC_ID,
            "certFingerprint": CERT_FP,
            "challenge": "AbCdEfGhIjKlMnOpQrStUv",
            "expiresAtMs": TS_NOW + 120000,
        }
        validate_instance(qr, "pairing.schema.json", self.schemas)

        req = {
            "kind": "pairing_request",
            "challenge": "AbCdEfGhIjKlMnOpQrStUv",
            "devicePubKeyBase64": "MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE" + "A" * 40,
            "clientCertFingerprint": CERT_FP,
            "proofSignatureBase64": "MEUCIQ" + "B" * 64,
            "deviceInfo": sample_device_info(),
        }
        validate_instance(req, "pairing.schema.json", self.schemas)

        resp_ok = {
            "kind": "pairing_response",
            "approved": True,
            "macDeviceId": MAC_ID,
            "macCertFingerprint": CERT_FP,
            "accessToken": "tok_" + "x" * 40,
            "refreshToken": "ref_" + "y" * 40,
            "accessTokenExpiresAtMs": TS_NOW + 86400000,
            "refreshTokenExpiresAtMs": TS_NOW + 2592000000,
        }
        validate_instance(resp_ok, "pairing.schema.json", self.schemas)

        # Conditional if/then: approved=true MUST include tokens
        resp_missing_tok = {
            "kind": "pairing_response",
            "approved": True,
            "macDeviceId": MAC_ID,
            "macCertFingerprint": CERT_FP,
        }
        with self.assertRaises(SchemaValidationError):
            validate_instance(resp_missing_tok, "pairing.schema.json", self.schemas)

    def test_auth_and_heartbeat(self) -> None:
        challenge = {
            "kind": "auth_challenge",
            "nonce": "nonce_" + "Z" * 24,
            "serverTimestampMs": TS_NOW,
            "expiresAtMs": TS_NOW + 5000,
        }
        validate_instance(challenge, "auth.schema.json", self.schemas)

        verify = {
            "kind": "auth_verify",
            "nonce": "nonce_" + "Z" * 24,
            "clientTimestampMs": TS_NOW,
            "signatureBase64": "MEUCIQ" + "C" * 64,
            "deviceInfo": sample_device_info(),
        }
        validate_instance(verify, "auth.schema.json", self.schemas)

        ping = {"kind": "ping", "seq": 1, "sentAtMs": TS_NOW}
        pong = {
            "kind": "pong",
            "seq": 1,
            "sentAtMs": TS_NOW,
            "receivedAtMs": TS_NOW + 4,
            "rttMs": 4,
            "sessionState": "connected",
        }
        validate_instance(ping, "heartbeat.schema.json", self.schemas)
        validate_instance(pong, "heartbeat.schema.json", self.schemas)

        bad_ping = {"kind": "ping", "seq": 0, "sentAtMs": TS_NOW}
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_ping, "heartbeat.schema.json", self.schemas)

    def test_notifications_and_battery(self) -> None:
        posted = {
            "kind": "notification_posted",
            "notificationKey": "0|com.whatsapp|123|null|10234",
            "packageName": "com.whatsapp",
            "appName": "WhatsApp",
            "postTimeMs": TS_NOW,
            "title": "Alice",
            "body": "Are we meeting at 5?",
            "isSensitiveRedacted": False,
            "isOngoing": False,
            "isClearable": True,
            "actions": [
                {
                    "actionId": "reply_0",
                    "title": "Reply",
                    "hasRemoteInput": True,
                    "remoteInputLabel": "Reply to Alice",
                }
            ],
        }
        validate_instance(posted, "notification.schema.json", self.schemas)

        bad_pkg = dict(posted, packageName="not a package")
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_pkg, "notification.schema.json", self.schemas)

        battery = {
            "levelPercent": 78,
            "isCharging": True,
            "chargeSource": "ac",
            "batteryHealth": "good",
            "temperatureCelsius": 31.5,
            "voltageMv": 4210,
            "powerSaveMode": False,
            "wifiConnected": True,
            "wifiRssiDbm": -54,
            "wifiLinkSpeedMbps": 866,
            "sampledAtMs": TS_NOW,
        }
        validate_instance(battery, "battery.schema.json", self.schemas)

        bad_battery = dict(battery, levelPercent=105)
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_battery, "battery.schema.json", self.schemas)

    def test_file_transfer_clipboard_calls_and_errors(self) -> None:
        init_req = {
            "kind": "file_transfer_init",
            "transferId": UUID_1,
            "direction": "upload",
            "targetParentEntryId": "tree:primary:Download/MacConnect",
            "fileName": "report.pdf",
            "mimeType": "application/pdf",
            "totalBytes": 1048576,
            "sha256Hex": SHA256,
            "conflictPolicy": "rename",
        }
        validate_instance(init_req, "file-transfer.schema.json", self.schemas)

        # Reject path traversal in fileName
        bad_traversal = dict(init_req, fileName="../etc/passwd")
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_traversal, "file-transfer.schema.json", self.schemas)

        clip = {
            "kind": "clipboard_push",
            "contentType": "text/plain",
            "textUtf8": "https://example.com",
            "contentSha256": SHA256,
            "sourcePlatform": "android",
            "originTrigger": "quick_tile",
        }
        validate_instance(clip, "clipboard.schema.json", self.schemas)

        call_evt = {
            "kind": "call_event",
            "callId": "call-42",
            "state": "ringing",
            "callerDisplayName": "Bob",
            "callerNumberMasked": "+91 ******1234",
            "capabilityLevel": "level1_notifications",
            "supportedActions": [],
            "audioForwardingSupported": False,
        }
        validate_instance(call_evt, "call-event.schema.json", self.schemas)

        # Reject claiming cellular audio forwarding is supported
        bad_call = dict(call_evt, audioForwardingSupported=True)
        with self.assertRaises(SchemaValidationError):
            validate_instance(bad_call, "call-event.schema.json", self.schemas)

        err = {
            "code": "ERR_RATE_LIMITED",
            "category": "auth",
            "message": "Too many pairing attempts; retry after cooldown.",
            "retryable": True,
            "retryAfterMs": 300000,
        }
        validate_instance(err, "error.schema.json", self.schemas)


if __name__ == "__main__":
    unittest.main(verbosity=2)
