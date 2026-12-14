import Foundation
import Security

/// Bearer token for a remote backend (the bundled local one needs none). Lives in the Keychain; the first launch
/// seeds it from the `JoeBroBackendToken` Info.plist key (fed by the gitignored
/// Secrets.xcconfig) when the Keychain entry is empty.
enum BackendToken {
    private static var service: String {  (Bundle.main.bundleIdentifier ?? "app.joebro") + ".backend" }
    private static let account = "backendBearerToken"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    // Read once, then from memory: a Keychain read is an IPC round trip (it ran on every request), and when the
    // Keychain wants to ask "allow access?" (every new build's signature) a read at launch blocked App.init: no window.
    private static let lock = NSLock()
    private static var cached: String??        // nil = not read yet

    static func load() -> String? {
        lock.lock(); if let c = cached { lock.unlock(); return c }; lock.unlock()
        let v = readKeychain()
        lock.lock(); defer { lock.unlock() }
        if cached == nil { cached = .some(v) }
        return cached!
    }

    private static func readKeychain() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let s = String(data: data, encoding: .utf8), !s.isEmpty
        else { return nil }
        return s
    }

    static func save(_ token: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); cached = .some(t.isEmpty ? nil : t); lock.unlock()
        writeKeychain(t)
    }

    private static func writeKeychain(_ t: String) {
        SecItemDelete(query as CFDictionary)
        guard !t.isEmpty else { return }
        var attrs = query
        attrs[kSecValueData as String] = Data(t.utf8)
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(attrs as CFDictionary, nil)
    }

    /// Call once at launch; never touches the Keychain on the calling thread. A build whose Info.plist carries
    /// JoeBroBackendToken (personal) starts with it at once; the Keychain is read in the background (a token you
    /// set in Settings wins) and seeded if empty.
    static func seedIfEmpty() {
        let raw = (Bundle.main.object(forInfoDictionaryKey: "JoeBroBackendToken") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let baked = raw.isEmpty || raw.hasPrefix("$(") ? nil : raw   // "$(…)" = no Secrets.xcconfig at build time
        if let baked { lock.lock(); if cached == nil { cached = .some(baked) }; lock.unlock() }
        Thread.detachNewThread {
            let k = readKeychain()
            if let k { lock.lock(); cached = .some(k); lock.unlock() }
            else if let baked { writeKeychain(baked) }
        }
    }

    static func authorize(_ req: inout URLRequest) {
        if let t = load() { req.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
    }
}
