import Foundation
import Security

/// Keeps the token assistants connect with.
struct MCPTokenKeychain {
    var service = "com.tsubuzaki.Libretto.mcp"

    private var query: [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: "MCPServerAuthToken",
        ]
    }

    /// Builds signed without a provisioning profile have no access to the data
    /// protection keychain, and use the login keychain instead. Reading from
    /// one finds nothing there, rather than failing.
    private func perform(
        retryingOn retried: Set<OSStatus> = [errSecMissingEntitlement], _ body: ([CFString: Any]) -> OSStatus
    ) -> OSStatus {
        let status = body(query.merging([kSecUseDataProtectionKeychain: true]) { $1 })
        return retried.contains(status) ? body(query) : status
    }

    /// Nil when no token has been kept yet.
    func load() throws -> String? {
        var result: CFTypeRef?
        let status = perform(retryingOn: [errSecMissingEntitlement, errSecItemNotFound]) { query in
            SecItemCopyMatching(
                query.merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &result
            )
        }
        guard status != errSecItemNotFound else { return nil }
        guard status == errSecSuccess else { throw Self.failure(status) }
        return (result as? Data).map { String(decoding: $0, as: UTF8.self) }
    }

    func save(_ token: String) throws {
        let data = Data(token.utf8)
        let status = perform { query in
            let updated = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
            guard updated == errSecItemNotFound else { return updated }
            return SecItemAdd(query.merging([
                kSecValueData: data, kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Self.failure(status) }
    }

    private static func failure(_ status: OSStatus) -> any Error {
        let message = SecCopyErrorMessageString(status, nil) as String? ?? String(status)
        return NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: message])
    }
}
