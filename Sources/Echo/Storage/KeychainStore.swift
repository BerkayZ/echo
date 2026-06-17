/// Storage/KeychainStore.swift
/// Bedrock credential storage in macOS Keychain.
///
/// Security contract:
///   - Credentials stored using kSecClassGenericPassword under service name
///     "app.echo.Echo.bedrock".
///   - kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly: survives sleep/wake
///     but does not sync to iCloud Keychain and is not accessible before first
///     unlock after reboot.
///   - kSecAttrSynchronizable is explicitly false; never syncs.
///   - BedrockCredentials is Sendable but NOT Codable to prevent accidental
///     serialization to JSON/disk.
///   - description and debugDescription redact all credential fields.
///   - Never log raw credential values; use logSensitive for any
///     credential-adjacent debug line.

import Foundation
import Security

// MARK: - Redacted<T>

/// Opaque wrapper that prevents stored secret values from leaking through
/// Swift's Mirror-based reflection (e.g. `String(reflecting:)`, Xcode
/// variable inspector, crash reporters that walk the object graph).
///
/// `Mirror.children` returns a single child whose value is the literal string
/// `"<redacted>"` regardless of the wrapped type.  The actual value is
/// accessible only via the `value` property, keeping call-sites explicit.
///
/// Sendable because T is always Sendable (constrained at the type level).
struct Redacted<T: Sendable>: Sendable, CustomReflectable, CustomStringConvertible, CustomDebugStringConvertible {
    /// The actual secret value.  Call sites must never log `value` directly.
    let value: T

    init(_ value: T) { self.value = value }

    /// Mirror suppresses the stored value; `String(reflecting:)` sees only
    /// the redacted placeholder, never the raw credential string.
    var customMirror: Mirror {
        Mirror(self, children: [(label: nil, value: "<redacted>" as Any)])
    }

    var description: String      { "<redacted>" }
    var debugDescription: String { "<redacted>" }
}

// MARK: - BedrockCredentials

/// Holds the four Bedrock credential fields.
/// NOT Codable to prevent accidental serialization.
/// Sendable for safe inter-actor passing.
///
/// Secret fields (`accessKeyID`, `secretAccessKey`, `sessionToken`) are
/// wrapped in `Redacted<String>` so that Swift Mirror-based reflection
/// (used by debugging tools, `String(reflecting:)`, crash reporters) cannot
/// expose raw credential values.
struct BedrockCredentials: Sendable {
    let accessKeyID: Redacted<String>
    let secretAccessKey: Redacted<String>
    let region: String
    let sessionToken: Redacted<String>?

    /// Convenience init that wraps the raw strings for callers.
    init(accessKeyID: String, secretAccessKey: String, region: String, sessionToken: String?) {
        self.accessKeyID     = Redacted(accessKeyID)
        self.secretAccessKey = Redacted(secretAccessKey)
        self.region          = region
        self.sessionToken    = sessionToken.map(Redacted.init)
    }

    // MARK: Redacted description

    /// Description always redacts secret values.
    var description: String {
        "BedrockCredentials(region: \(region), accessKeyID: [REDACTED], secretAccessKey: [REDACTED], sessionToken: \(sessionToken == nil ? "nil" : "[REDACTED]"))"
    }

    var debugDescription: String { description }
}

// MARK: - KeychainStore

/// Actor-isolated Keychain access for Bedrock credentials and tool policies.
/// All mutations are serialised through the actor.
///
/// Two logical services:
///   "app.echo.Echo.bedrock"  - Bedrock credentials
///   "app.echo.Echo.policies" - Per-tool ActionGate policies
///
/// Policies are stored as a JSON blob under account "tool-policies".
/// They use the same accessibility level as credentials (AfterFirstUnlockThisDeviceOnly)
/// and are never synchronized to iCloud Keychain.
actor KeychainStore {

    // MARK: - Error types

    enum Error: Swift.Error, CustomStringConvertible {
        case notFound
        case duplicateItem
        case osStatus(OSStatus)
        case invalidData

        var description: String {
            switch self {
            case .notFound:          return "KeychainStore: no credentials found"
            case .duplicateItem:     return "KeychainStore: duplicate item (should not happen with update path)"
            case .osStatus(let s):   return "KeychainStore: OSStatus \(s)"
            case .invalidData:       return "KeychainStore: stored data is malformed"
            }
        }
    }

    // MARK: - Constants

    /// Production Keychain service name for Bedrock credentials.
    /// Use `init(serviceName:)` to inject a different name in tests.
    static let defaultServiceName = "app.echo.Echo.bedrock"
    /// Production Keychain service name for per-tool ActionGate policies.
    static let defaultPoliciesServiceName = "app.echo.Echo.policies"
    /// Account name: a single logical account for the Bedrock key set.
    private static let accountName = "bedrock-credentials"
    /// Account name for the policies blob.
    private static let policiesAccountName = "tool-policies"

    /// Injected at init; defaults to the production service name.
    private let serviceName: String

    /// Encode all four fields as a newline-separated blob.
    /// Format: accessKeyID\nsecretAccessKey\nregion\nsessionToken (or empty for nil).
    /// This format is intentionally simple and NOT JSON to avoid any route
    /// by which a library could accidentally log the Codable representation.
    private static let separator: Character = "\n"

    private let log = EchoLogger.storage

    // MARK: - Init

    /// Creates a KeychainStore.
    /// - Parameter serviceName: Keychain service name.  Defaults to the
    ///   production value (`"app.echo.Echo.bedrock"`).  Pass a test-specific
    ///   string from tests to avoid touching production Keychain entries.
    init(serviceName: String = KeychainStore.defaultServiceName) {
        self.serviceName = serviceName
    }

    // MARK: - Public API

    /// Save Bedrock credentials to the Keychain.
    /// Overwrites any existing entry for the same service + account.
    func saveBedrockCredentials(
        accessKey: String,
        secretKey: String,
        region: String,
        sessionToken: String?
    ) throws {
        // Validate before writing.
        guard !accessKey.isEmpty else { throw Error.invalidData }
        guard !secretKey.isEmpty else { throw Error.invalidData }
        guard !region.isEmpty else { throw Error.invalidData }

        let blob = buildBlob(
            accessKey: accessKey,
            secretKey: secretKey,
            region: region,
            sessionToken: sessionToken
        )
        guard let data = blob.data(using: .utf8) else { throw Error.invalidData }

        // Attempt an update first; if nothing to update, add a new item.
        let updateQuery = buildQuery()
        let updateAttributes: [CFString: Any] = [
            kSecValueData: data
        ]

        let updateStatus = SecItemUpdate(updateQuery as CFDictionary, updateAttributes as CFDictionary)

        if updateStatus == errSecItemNotFound {
            // No existing item; add it.
            var addQuery = buildQuery()
            addQuery[kSecValueData] = data
            addQuery[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addQuery[kSecAttrSynchronizable] = kCFBooleanFalse

            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                if addStatus == errSecDuplicateItem { throw Error.duplicateItem }
                throw Error.osStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw Error.osStatus(updateStatus)
        }

        // logSensitive so the debug line appears only at private OSLog level.
        log.logSensitive("KeychainStore: saved bedrock credentials region=\(region) keyLen=\(accessKey.count)")
    }

    /// Load Bedrock credentials from the Keychain.
    /// Returns nil if no credentials have been saved.
    func loadBedrockCredentials() throws -> BedrockCredentials? {
        var query = buildQuery()
        query[kSecReturnData]       = kCFBooleanTrue
        query[kSecMatchLimit]       = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Error.osStatus(status) }

        guard let data = result as? Data,
              let blob = String(data: data, encoding: .utf8) else {
            throw Error.invalidData
        }

        return try parseBlob(blob)
    }

    /// Delete the stored Bedrock credentials.
    func clearBedrockCredentials() throws {
        let query = buildQuery()
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecItemNotFound { return } // idempotent
        guard status == errSecSuccess else { throw Error.osStatus(status) }
        log.info("KeychainStore: cleared bedrock credentials")
    }

    // MARK: - Policy API

    /// Save a single tool policy to the Keychain.
    ///
    /// This performs a read-modify-write on the policies blob: the full policy
    /// dictionary is loaded, the given `tool` key is updated, and the blob is
    /// written back atomically.
    func savePolicy(tool: String, policy: ToolPolicy) throws {
        var current: [String: ToolPolicy]
        do {
            current = (try? loadPoliciesInternal()) ?? [:]
        }
        current[tool] = policy
        try writePolicies(current)
        log.info("KeychainStore: saved policy tool=\(tool) policy=\(policy.rawValue)")
    }

    /// Load all persisted tool policies from the Keychain.
    ///
    /// Returns an empty dictionary when no policies have been saved.
    func loadPolicies() throws -> [String: ToolPolicy] {
        (try loadPoliciesInternal()) ?? [:]
    }

    /// Delete all persisted tool policies.
    func clearPolicies() throws {
        let query = buildPoliciesQuery()
        let status = SecItemDelete(query as CFDictionary)
        if status == errSecItemNotFound { return } // idempotent
        guard status == errSecSuccess else { throw Error.osStatus(status) }
        log.info("KeychainStore: cleared tool policies")
    }

    // MARK: - Private policy helpers

    private func loadPoliciesInternal() throws -> [String: ToolPolicy]? {
        var query = buildPoliciesQuery()
        query[kSecReturnData]   = kCFBooleanTrue
        query[kSecMatchLimit]   = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Error.osStatus(status) }

        guard let data = result as? Data else { throw Error.invalidData }
        let decoded = try JSONDecoder().decode([String: String].self, from: data)
        // Convert raw strings to ToolPolicy, dropping unknown values.
        return decoded.compactMapValues { ToolPolicy(rawValue: $0) }
    }

    private func writePolicies(_ policies: [String: ToolPolicy]) throws {
        let rawDict = Dictionary(uniqueKeysWithValues: policies.map { ($0.key, $0.value.rawValue) })
        guard let data = try? JSONEncoder().encode(rawDict) else { throw Error.invalidData }

        let updateQuery = buildPoliciesQuery()
        let updateAttributes: [CFString: Any] = [kSecValueData: data]
        let updateStatus = SecItemUpdate(updateQuery as CFDictionary, updateAttributes as CFDictionary)

        if updateStatus == errSecItemNotFound {
            var addQuery = buildPoliciesQuery()
            addQuery[kSecValueData]        = data
            addQuery[kSecAttrAccessible]   = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            addQuery[kSecAttrSynchronizable] = kCFBooleanFalse
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                if addStatus == errSecDuplicateItem { throw Error.duplicateItem }
                throw Error.osStatus(addStatus)
            }
        } else if updateStatus != errSecSuccess {
            throw Error.osStatus(updateStatus)
        }
    }

    private func buildPoliciesQuery() -> [CFString: Any] {
        [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: serviceName,  // injected service name (production or test)
            kSecAttrAccount: Self.policiesAccountName,
        ]
    }

    // MARK: - Private helpers

    /// Build the base Keychain query dictionary for the Bedrock entry.
    private func buildQuery() -> [CFString: Any] {
        [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: Self.accountName,
        ]
    }

    /// Encode credentials into a simple delimiter-separated blob.
    /// sessionToken is stored as an empty string when nil.
    private func buildBlob(
        accessKey: String,
        secretKey: String,
        region: String,
        sessionToken: String?
    ) -> String {
        [accessKey, secretKey, region, sessionToken ?? ""].joined(separator: String(Self.separator))
    }

    /// Parse a stored blob back into BedrockCredentials.
    private func parseBlob(_ blob: String) throws -> BedrockCredentials {
        let parts = blob.components(separatedBy: String(Self.separator))
        // Expect exactly 4 parts: accessKeyID, secretAccessKey, region, sessionToken
        guard parts.count == 4 else { throw Error.invalidData }
        let accessKeyID   = parts[0]
        let secretKey     = parts[1]
        let region        = parts[2]
        let sessionToken  = parts[3].isEmpty ? nil : parts[3]

        guard !accessKeyID.isEmpty, !secretKey.isEmpty, !region.isEmpty else {
            throw Error.invalidData
        }
        return BedrockCredentials(
            accessKeyID: accessKeyID,
            secretAccessKey: secretKey,
            region: region,
            sessionToken: sessionToken
        )
    }
}
