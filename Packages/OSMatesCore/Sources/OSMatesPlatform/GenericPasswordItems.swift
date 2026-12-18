import Foundation
import Security

// osmatesd's generic password items of one service (ADR-0260 points 5 and 15). With osmatesd's access group, in the
// data protection keychain, available after the first unlock and on this Mac alone; without it, in the login keychain,
// whose access list names osmatesd as the program that added them. An item is found by its attributes, then read,
// changed and deleted by its persistent reference.
struct GenericPasswordItems: Sendable {
    enum Added { case added, duplicate }

    let service: String
    let accessGroup: String?

    func add(_ data: Data, account: String) throws -> Added {
        var item = keychain()
        item[kSecAttrAccount] = account
        item[kSecValueData] = data
        if accessGroup != nil {
            item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            item[kSecAttrSynchronizable] = false
        }
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return .duplicate }
        try check(status)
        return .added
    }

    func set(_ data: Data, account: String) throws {
        if try reference(account) == nil, try add(data, account: account) == .added { return }
        guard let item = try reference(account) else { throw KeychainError(status: errSecItemNotFound, message: "") }
        try check(SecItemUpdate(byReference(item) as CFDictionary, [kSecValueData: data] as CFDictionary))
    }

    func read(_ account: String) throws -> Data? {
        guard let item = try reference(account) else { return nil }
        var query = byReference(item)
        query[kSecReturnData] = true
        query[kSecReturnAttributes] = true
        var answer: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &answer)
        guard status != errSecItemNotFound else { return nil }
        try check(status)
        let found = answer as? [CFString: Any] ?? [:]
        guard found[kSecAttrService] as? String == service, found[kSecAttrAccount] as? String == account else {
            return nil
        }
        return found[kSecValueData] as? Data
    }

    func delete(_ account: String) throws {
        guard let item = try reference(account) else { return }
        let status = SecItemDelete(byReference(item) as CFDictionary)
        guard status != errSecItemNotFound else { return }
        try check(status)
    }

    // The persistent reference of the one item with this service and account.
    private func reference(_ account: String) throws -> Data? {
        var query = keychain()
        query[kSecAttrAccount] = account
        query[kSecReturnPersistentRef] = true
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        try check(status)
        return (found as? [[CFString: Any]] ?? []).first { item in
            item[kSecAttrService] as? String == service && item[kSecAttrAccount] as? String == account
        }?[kSecValuePersistentRef] as? Data
    }

    private func keychain() -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        if let accessGroup {
            query[kSecUseDataProtectionKeychain] = true
            query[kSecAttrAccessGroup] = accessGroup
        }
        return query
    }

    private func byReference(_ item: Data) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecValuePersistentRef: item]
        if accessGroup != nil {
            query[kSecUseDataProtectionKeychain] = true
        }
        return query
    }

    private func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw KeychainError(status: status, message: SecCopyErrorMessageString(status, nil) as String? ?? "")
        }
    }
}
