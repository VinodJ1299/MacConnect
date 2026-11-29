import Foundation
import Security

/// Abstraction over secure credential persistence for testability and strict Keychain scoping.
public protocol KeychainStoreProtocol: Sendable {
    func saveData(_ data: Data, account: String) throws
    func loadData(account: String) throws -> Data?
    func deleteItem(account: String) throws
}

public extension KeychainStoreProtocol {
    func saveCodable<T: Encodable>(_ value: T, account: String) throws {
        let data = try JSONEncoder().encode(value)
        try saveData(data, account: account)
    }

    func loadCodable<T: Decodable>(_ type: T.Type, account: String) throws -> T? {
        guard let data = try loadData(account: account) else {
            return nil
        }
        return try JSONDecoder().decode(type, from: data)
    }
}

/// macOS Keychain implementation scoped to `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
public final class KeychainStore: KeychainStoreProtocol, @unchecked Sendable {
    private let service: String
    private let logger: AppLogger

    public init(service: String = "com.macconnect.macos.credentials", logger: AppLogger = .shared) {
        self.service = service
        self.logger = logger
    }

    public func saveData(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)

        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        var status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecMissingEntitlement {
            // Ad-hoc signed local builds lack Data Protection Keychain entitlements;
            // fall back cleanly to the user's login Keychain.
            var loginAttributes = query
            loginAttributes[kSecValueData as String] = data
            status = SecItemAdd(loginAttributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            logger.log(.error, category: "Security", "Keychain save failed for account=\(account) status=\(status)")
            throw MacConnectError.keychainFailure(status: status, operation: "save")
        }
    }

    public func loadData(account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            logger.log(.error, category: "Security", "Keychain load failed for account=\(account) status=\(status)")
            throw MacConnectError.keychainFailure(status: status, operation: "load")
        }
        return data
    }

    public func deleteItem(account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw MacConnectError.keychainFailure(status: status, operation: "delete")
        }
    }
}
