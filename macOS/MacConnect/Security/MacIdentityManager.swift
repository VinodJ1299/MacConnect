import CryptoKit
import Foundation
import Security

/// Manages MacConnect's persistent ECDSA P-256 identity key and self-signed TLS 1.3 certificate (`ADR-003`).
/// Uses `SecPKCS12Import` so `SecIdentity` works cleanly on both ad-hoc local builds and signed Developer ID builds.
public final class MacIdentityManager: @unchecked Sendable {
    public let macDeviceId: String
    public let certFingerprint: String
    public let secIdentity: SecIdentity

    private static let p12AccountPrefix = "mac.identity.p12."
    private static let p12Passphrase = "macconnect-local-identity"

    public init(
        keychain: KeychainStoreProtocol = KeychainStore(),
        identityLabel: String = "default",
        logger: AppLogger = .shared
    ) throws {
        let account = "\(Self.p12AccountPrefix)\(identityLabel)"
        let p12Data: Data
        if let stored = try keychain.loadData(account: account) {
            p12Data = stored
        } else {
            p12Data = try Self.generateECP256PKCS12(passphrase: Self.p12Passphrase)
            try keychain.saveData(p12Data, account: account)
            logger.log(.info, category: "Security", "Generated persistent Mac ECDSA P-256 TLS identity")
        }

        let (identity, cert) = try Self.importPKCS12(p12Data: p12Data, passphrase: Self.p12Passphrase)
        guard let pubKey = SecCertificateCopyKey(cert),
              let spki = TLSConfigurationProvider.spkiDERData(from: pubKey) else {
            throw MacConnectError.keychainFailure(status: errSecParam, operation: "extractSPKI")
        }

        let fingerprint = TLSConfigurationProvider.sha256Hex(spki)
        self.secIdentity = identity
        self.macDeviceId = fingerprint
        self.certFingerprint = fingerprint
    }

    public static func cleanupKeychainIdentity(identityLabel: String, keychain: KeychainStoreProtocol = KeychainStore()) {
        try? keychain.deleteItem(account: "\(p12AccountPrefix)\(identityLabel)")
    }

    // MARK: - PKCS#12 Generation & Import

    private static func importPKCS12(p12Data: Data, passphrase: String) throws -> (SecIdentity, SecCertificate) {
        var items: CFArray?
        let options: [String: Any] = [
            kSecImportExportPassphrase as String: passphrase,
        ]
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess,
              let list = items as? [[String: Any]],
              let first = list.first,
              let identityObj = first[kSecImportItemIdentity as String] else {
            throw MacConnectError.keychainFailure(status: status, operation: "SecPKCS12Import")
        }
        let identity = identityObj as! SecIdentity
        var cert: SecCertificate?
        let certStatus = SecIdentityCopyCertificate(identity, &cert)
        guard certStatus == errSecSuccess, let leafCert = cert else {
            throw MacConnectError.keychainFailure(status: certStatus, operation: "SecIdentityCopyCertificate")
        }
        return (identity, leafCert)
    }

    private static func generateECP256PKCS12(passphrase: String) throws -> Data {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("macconnect-id-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPath = dir.appendingPathComponent("identity.key").path
        let certPath = dir.appendingPathComponent("identity.crt").path
        let p12Path = dir.appendingPathComponent("identity.p12").path
        let opensslURL = URL(fileURLWithPath: "/usr/bin/openssl")

        try runProcess(
            executable: opensslURL,
            arguments: ["ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", keyPath]
        )
        try runProcess(
            executable: opensslURL,
            arguments: ["req", "-new", "-x509", "-key", keyPath, "-out", certPath, "-days", "365", "-subj", "/CN=MacConnect"]
        )
        try runProcess(
            executable: opensslURL,
            arguments: ["pkcs12", "-export", "-inkey", keyPath, "-in", certPath, "-out", p12Path, "-passout", "pass:\(passphrase)"]
        )

        return try Data(contentsOf: URL(fileURLWithPath: p12Path))
    }

    private static func runProcess(executable: URL, arguments: [String]) throws {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        proc.standardOutput = Pipe()
        proc.standardError = Pipe()
        try proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            throw MacConnectError.keychainFailure(status: proc.terminationStatus, operation: "openssl")
        }
    }
}
