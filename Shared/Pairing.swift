import Foundation
import Security

// The Watch never holds a credential. Only the signed Mac and iPhone targets
// share this one synchronisable, submission-only item.
struct Pairing: Codable, Equatable {
    let url: URL
    let key: String

    var isValid: Bool {
        url.scheme == "https" && url.host?.hasSuffix(".ts.net") == true &&
        url.port == 8797 && url.user == nil && url.password == nil &&
        url.query == nil && url.fragment == nil && url.path.isEmpty &&
        key.utf8.count == 64 && key.allSatisfy(\.isHexDigit)
    }

    private static var query: [String: Any] {
        let group = Bundle.main.object(forInfoDictionaryKey: "InboxGroup") as! String
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: group,
            kSecAttrAccount as String: "submit",
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrSynchronizable as String: true
        ]
    }

    static func read() throws -> Pairing? {
        var request = query
        request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = item as? Data else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        let pair = try JSONDecoder().decode(Self.self, from: bytes)
        guard pair.isValid else { throw URLError(.badURL) }
        return pair
    }

    #if os(macOS)
    func publish() throws {
        guard isValid else { throw URLError(.badURL) }
        let bytes = try JSONEncoder().encode(self)
        var addition = Self.query
        addition[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        addition[kSecValueData as String] = bytes
        var status = SecItemAdd(addition as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(Self.query as CFDictionary, [kSecValueData: bytes] as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
        guard try Self.read() == self else { throw URLError(.cannotDecodeContentData) }
    }

    static func forget() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }
    #endif
}
