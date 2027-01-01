import Foundation
import Security

/// Secrets kept by Travel in the user's login keychain (generic passwords,
/// service `Travel`): they persist across launches and never appear in
/// preferences or files.
enum Keychain {
    static let service = "Travel"

    /// A source's own secret (two SeRo sources, two accounts): its
    /// account named with the source's id.
    static func account(_ base: String, of id: UUID) -> String { "\(base) \(id.uuidString)" }

    static func read(_ base: String, of id: UUID) -> String? { read(account(base, of: id)) }

    /// The sources with a secret of this kind saved, removed sources
    /// included (their secret stays), latest first.
    static func saved(_ base: String) -> [(id: UUID, modified: Date?)] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var items: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &items) == errSecSuccess,
              let list = items as? [[String: Any]] else { return [] }
        let prefix = base + " "
        return list.compactMap { item -> (id: UUID, modified: Date?)? in
            guard let account = item[kSecAttrAccount as String] as? String, account.hasPrefix(prefix),
                  let id = UUID(uuidString: String(account.dropFirst(prefix.count))) else { return nil }
            return (id, item[kSecAttrModificationDate as String] as? Date)
        }
        .sorted { ($0.modified ?? .distantPast) > ($1.modified ?? .distantPast) }
    }

    @discardableResult
    static func write(_ value: String, _ base: String, of id: UUID) -> Bool { write(value, for: account(base, of: id)) }

    /// Secrets saved once for all sources (before they had their own):
    /// given to each source of their kind, then removed.
    static func migrate(_ base: String, to ids: [UUID]) {
        guard !ids.isEmpty, let shared = read(base), !shared.isEmpty else { return }
        for id in ids where read(base, of: id) == nil { write(shared, base, of: id) }
        write("", for: base)
    }

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Stores the value, or removes it when empty.
    @discardableResult
    static func write(_ value: String, for account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return true }
        var item = query
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrLabel as String] = "Travel: \(account)"
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
