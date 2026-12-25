//
//  SynologyKeychainStore.swift
//  iSynoPhotosMessages
//

import Foundation
import Security

protocol SynologyKeychainStoring: Sendable {
    func saveCredentials(_ credentials: SynologyCredentials) throws
    func loadCredentials() throws -> SynologyCredentials?
    func deleteCredentials() throws

    func saveSession(_ session: SynologySession) throws
    func loadSession() throws -> SynologySession?
    func deleteSession() throws
}

/// Stores Synology credentials and session tokens securely in the iOS Keychain.
/// Reads `SynologyKeychainAccessGroup` from Info.plist so both the host app and
/// the iMessage extension share the same keychain items when entitled.
final class SynologyKeychainStore: SynologyKeychainStoring, Sendable {
    private enum Account {
        static let credentials = "synology.credentials"
        static let session = "synology.session"
    }

    private let service: String
    private let accessGroup: String?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        service: String = "com.rylanminer.iSynoPhotos",
        accessGroup: String? = Bundle.main.object(forInfoDictionaryKey: "SynologyKeychainAccessGroup") as? String
    ) {
        self.service = service
        let trimmed = accessGroup?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let trimmed, !trimmed.isEmpty, !trimmed.contains("$(") {
            self.accessGroup = trimmed
        } else {
            self.accessGroup = nil
        }
    }

    func saveCredentials(_ credentials: SynologyCredentials) throws {
        let data = try encoder.encode(credentials)
        try write(data, account: Account.credentials)
    }

    func loadCredentials() throws -> SynologyCredentials? {
        guard let data = try read(account: Account.credentials) else {
            return nil
        }
        return try decoder.decode(SynologyCredentials.self, from: data)
    }

    func deleteCredentials() throws {
        try delete(account: Account.credentials)
    }

    func saveSession(_ session: SynologySession) throws {
        let data = try encoder.encode(session)
        try write(data, account: Account.session)
    }

    func loadSession() throws -> SynologySession? {
        guard let data = try read(account: Account.session) else {
            return nil
        }
        return try decoder.decode(SynologySession.self, from: data)
    }

    func deleteSession() throws {
        try delete(account: Account.session)
    }

    // MARK: - Low-level Keychain Operations

    private func baseQuery(account: String, includeAccessGroup: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        if includeAccessGroup, let accessGroup {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private func write(_ data: Data, account: String) throws {
        do {
            try write(data, account: account, includeAccessGroup: true)
        } catch SynologyError.keychainFailure(errSecMissingEntitlement) where accessGroup != nil {
            // Fall back to default target keychain when running in an unentitled context (e.g. previews).
            try write(data, account: account, includeAccessGroup: false)
        }
    }

    private func write(_ data: Data, account: String, includeAccessGroup: Bool) throws {
        let query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw SynologyError.keychainFailure(updateStatus)
        }

        var addQuery = query
        for (key, value) in attributes {
            addQuery[key] = value
        }

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw SynologyError.keychainFailure(addStatus)
        }
    }

    private func read(account: String) throws -> Data? {
        do {
            return try read(account: account, includeAccessGroup: true)
        } catch SynologyError.keychainFailure(errSecMissingEntitlement) where accessGroup != nil {
            return try read(account: account, includeAccessGroup: false)
        }
    }

    private func read(account: String, includeAccessGroup: Bool) throws -> Data? {
        var query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw SynologyError.keychainFailure(status)
        }
        return result as? Data
    }

    private func delete(account: String) throws {
        do {
            try delete(account: account, includeAccessGroup: true)
        } catch SynologyError.keychainFailure(errSecMissingEntitlement) where accessGroup != nil {
            try delete(account: account, includeAccessGroup: false)
        }
    }

    private func delete(account: String, includeAccessGroup: Bool) throws {
        let query = baseQuery(account: account, includeAccessGroup: includeAccessGroup)
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw SynologyError.keychainFailure(status)
        }
    }
}
