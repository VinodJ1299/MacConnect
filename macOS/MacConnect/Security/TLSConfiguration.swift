import CryptoKit
import Foundation
import Network
import Security

/// Strict TLS 1.3 and SHA-256 SPKI certificate pinning configuration for MacConnect (`ADR-003`).
public struct TLSConfigurationProvider: Sendable {
    public let expectedLeafKeySHA256Hex: String?

    public init(expectedLeafKeySHA256Hex: String?) {
        self.expectedLeafKeySHA256Hex = expectedLeafKeySHA256Hex?.lowercased()
    }

    /// Creates client `NWProtocolTLS.Options` enforcing TLS 1.3 and strict SPKI SHA-256 pinning.
    /// Fails closed whenever `expectedLeafKeySHA256Hex` is absent or does not match.
    public func makeTLSOptions(verifyQueue: DispatchQueue = DispatchQueue(label: "com.macconnect.tls.verify")) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let secOptions = options.securityProtocolOptions

        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(secOptions, "http/1.1")

        let expectedPin = expectedLeafKeySHA256Hex
        sec_protocol_options_set_verify_block(secOptions, { _, secTrust, complete in
            let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
            let accepted = Self.verifyLeafPublicKeyPin(trust: trust, expectedSHA256Hex: expectedPin)
            complete(accepted)
        }, verifyQueue)

        return options
    }

    /// Creates server `NWProtocolTLS.Options` enforcing TLS 1.3 with the local `SecIdentity`.
    public static func makeServerTLSOptions(identity: SecIdentity) -> NWProtocolTLS.Options {
        let options = NWProtocolTLS.Options()
        let secOptions = options.securityProtocolOptions

        sec_protocol_options_set_min_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_set_max_tls_protocol_version(secOptions, .TLSv13)
        sec_protocol_options_add_tls_application_protocol(secOptions, "http/1.1")

        if let secIdentity = sec_identity_create(identity) {
            sec_protocol_options_set_local_identity(secOptions, secIdentity)
        }
        return options
    }

    /// Evaluates whether the peer certificate's SPKI SHA-256 digest matches `expectedSHA256Hex`.
    public static func verifyLeafPublicKeyPin(trust: SecTrust, expectedSHA256Hex: String?) -> Bool {
        guard let expected = expectedSHA256Hex?.lowercased(),
              expected.count == 64,
              let actual = leafPublicKeySHA256Hex(from: trust) else {
            return false
        }
        return constantTimeEqual(actual, expected)
    }

    public static func leafPublicKeySHA256Hex(from trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first,
              let key = SecCertificateCopyKey(leaf),
              let spki = spkiDERData(from: key) else {
            return nil
        }
        let digest = SHA256.hash(data: spki)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Converts an EC P-256 `SecKey` to standard X.509 SubjectPublicKeyInfo (91-byte DER)
    /// so macOS and Android (`PublicKey.encoded`) compute identical SHA-256 fingerprints.
    public static func spkiDERData(from publicKey: SecKey) -> Data? {
        guard let rawKey = SecKeyCopyExternalRepresentation(publicKey, nil) as Data? else {
            return nil
        }
        if let p256Key = try? P256.Signing.PublicKey(x963Representation: rawKey) {
            return p256Key.derRepresentation
        }
        return rawKey
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }
}
