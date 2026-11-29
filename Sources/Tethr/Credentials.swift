import Foundation
import Security

public struct Credentials: Codable, Hashable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date

    public init(accessToken: String, refreshToken: String, expiresAt: Date) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    init(_ tokens: Components.Schemas.Tokens) {
        self.init(
            accessToken: tokens.accessToken,
            refreshToken: tokens.refreshToken,
            expiresAt: Date(timeIntervalSince1970: TimeInterval(tokens.createdAt + Int64(tokens.expiresIn)))
        )
    }
}

public protocol CredentialStore: Sendable {
    func load() throws -> Credentials?
    func save(_ credentials: Credentials?) throws
}

public struct KeychainStore: CredentialStore {
    public var service: String
    public var accessGroup: String?
    public var synchronizable: Bool

    public init(service: String = "tv.tethr", accessGroup: String? = nil, synchronizable: Bool = false) {
        self.service = service
        self.accessGroup = accessGroup
        self.synchronizable = synchronizable
    }

    private func query(synchronizable scope: Any? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "credentials",
        ]
        if let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        if let scope {
            query[kSecAttrSynchronizable as String] = scope
        }
        return query
    }

    public func load() throws -> Credentials? {
        guard synchronizable else {
            return try read(query())
        }
        if let synced = try read(query(synchronizable: true)) {
            return synced
        }
        guard let local = try read(query()) else {
            return nil
        }
        if (try? add(local)) != nil {
            SecItemDelete(query() as CFDictionary)
        }
        return local
    }

    private func read(_ query: [String: Any]) throws -> Credentials? {
        var query = query
        query[kSecReturnData as String] = true
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess, let data = result as? Data else {
            throw KeychainError(status: status)
        }
        return try JSONDecoder().decode(Credentials.self, from: data)
    }

    public func save(_ credentials: Credentials?) throws {
        let existing = synchronizable ? query(synchronizable: kSecAttrSynchronizableAny) : query()
        let deleted = SecItemDelete(existing as CFDictionary)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
            throw KeychainError(status: deleted)
        }
        guard let credentials else { return }
        try add(credentials)
    }

    private func add(_ credentials: Credentials) throws {
        let target = synchronizable ? query(synchronizable: true) : query()
        let data = try JSONEncoder().encode(credentials)
        var item = target
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(target as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        }
        guard status == errSecSuccess else {
            throw KeychainError(status: status)
        }
    }
}

public struct KeychainError: Error, Sendable {
    public var status: OSStatus
}

public final class MemoryStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: Credentials?

    public init(_ credentials: Credentials? = nil) {
        self.credentials = credentials
    }

    public func load() throws -> Credentials? {
        lock.withLock { credentials }
    }

    public func save(_ credentials: Credentials?) throws {
        lock.withLock { self.credentials = credentials }
    }
}

actor Session {
    private let store: any CredentialStore
    private let refresher: @Sendable (String) async throws -> Credentials
    private var loaded = false
    private var cached: Credentials?
    private var refreshing: Task<Credentials, any Error>?

    init(store: any CredentialStore, refresher: @escaping @Sendable (String) async throws -> Credentials) {
        self.store = store
        self.refresher = refresher
    }

    func credentials() throws -> Credentials? {
        if !loaded || cached == nil {
            return try reload()
        }
        return cached
    }

    private func reload() throws -> Credentials? {
        cached = try store.load()
        loaded = true
        return cached
    }

    func set(_ credentials: Credentials?) throws {
        try store.save(credentials)
        cached = credentials
        loaded = true
    }

    func accessToken() async throws -> String? {
        guard let current = try credentials() else { return nil }
        if current.expiresAt.timeIntervalSinceNow > 300 {
            return current.accessToken
        }
        return try await refresh(after: current.accessToken)?.accessToken
    }

    func refresh(after rejected: String) async throws -> Credentials? {
        guard let current = try credentials() else { return nil }
        if current.accessToken != rejected {
            return current
        }
        if let refreshing {
            return try await refreshing.value
        }
        guard let stored = try reload() else { return nil }
        if stored.accessToken != rejected {
            return stored
        }
        let task = Task { try await rotate(stored) }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func rotate(_ stale: Credentials) async throws -> Credentials {
        do {
            let fresh = try await refresher(stale.refreshToken)
            cached = fresh
            loaded = true
            try store.save(fresh)
            return fresh
        } catch TethrError.notSignedIn {
            if let newer = try reload(), newer.refreshToken != stale.refreshToken {
                return newer
            }
            try set(nil)
            throw TethrError.notSignedIn
        }
    }
}
