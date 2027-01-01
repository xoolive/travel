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

    /// A source's secret set: the old one replaced everywhere it was
    /// copied (sources made from its account take the new one), and
    /// removed sources' copies of the old or new one deleted, with their
    /// `companions` (Flightradar24's token, tied to the login).
    static func replace(_ value: String, _ base: String, of id: UUID, live: Set<UUID>, companions: [String] = []) {
        let old = read(base, of: id)
        write(value, base, of: id)
        for entry in saved(base) where entry.id != id {
            guard let other = read(base, of: entry.id), other == old || other == value else { continue }
            if !live.contains(entry.id) {
                write("", base, of: entry.id)
                for companion in companions { write("", companion, of: entry.id) }
            } else if other == old, old != value {
                write(value, base, of: entry.id)
                for companion in companions { write("", companion, of: entry.id) }
            }
        }
    }

    /// One entry per account: of the entries with the same `key` (the
    /// secret, or Flightradar24's email), a kept source's, else the
    /// latest, stays; removed sources' others are deleted with their
    /// `companions`.
    static func prune(_ base: String, live: Set<UUID>, companions: [String] = [],
                      key: (String) -> String = { $0 }) {
        let entries = saved(base)
        let ordered = entries.filter { live.contains($0.id) } + entries.filter { !live.contains($0.id) }
        var seen = Set<String>()
        for entry in ordered {
            guard let value = read(base, of: entry.id) else { continue }
            if seen.insert(key(value)).inserted || live.contains(entry.id) { continue }
            write("", base, of: entry.id)
            for companion in companions { write("", companion, of: entry.id) }
        }
    }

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
