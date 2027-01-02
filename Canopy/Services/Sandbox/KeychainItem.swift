import Foundation
import Security

/// One secret.
protocol SecretStore: Sendable {
    func read() throws -> String?
    /// Does not read it, for which macOS may have to ask the person.
    func exists() throws -> Bool
    func save(_ secret: String) throws
    func delete() throws
}

/// A secret in the person's Keychain.
struct KeychainItem: SecretStore {
    let service: String
    let account: String

    private var item: [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
    }

    private func find(_ wanted: CFString) throws -> CFTypeRef? {
        var found: CFTypeRef?
        let query = item.merging([wanted: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 }
        switch SecItemCopyMatching(query as CFDictionary, &found) {
        case errSecSuccess: return found
        case errSecItemNotFound: return nil
        case let status: throw KeychainError(status: status)
        }
    }

    func read() throws -> String? {
        (try find(kSecReturnData) as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    func exists() throws -> Bool { try find(kSecReturnAttributes) != nil }

    func save(_ secret: String) throws {
        let data = [kSecValueData: Data(secret.utf8)]
        var status = SecItemAdd(item.merging(data) { $1 } as CFDictionary, nil)
        if status == errSecDuplicateItem { status = SecItemUpdate(item as CFDictionary, data as CFDictionary) }
        if status != errSecSuccess { throw KeychainError(status: status) }
    }

    func delete() throws {
        let status = SecItemDelete(item as CFDictionary)
        if status != errSecSuccess, status != errSecItemNotFound { throw KeychainError(status: status) }
    }
}

struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? {
        "The Keychain said: \(SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)")"
    }
}
