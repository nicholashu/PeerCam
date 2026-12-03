import Foundation
import Security
#if SWIFT_PACKAGE
import PeerCamCore
#endif

/// A single atomic Keychain item holds this Mac's identity and its paired Macs.
/// Codes and per-session video keys are never persisted.
final class KeychainTrustStore: PairingTrustStore {
    enum StoreError: LocalizedError {
        case keychain(OSStatus), invalidData, full
        var errorDescription: String? {
            switch self {
            case .keychain(let status): return "Paired devices could not be saved in Keychain (\(status))."
            case .invalidData: return "The saved pairing information could not be read."
            case .full: return "Forget a paired device before adding another."
            }
        }
    }
    private struct State: Codable {
        let version: Int
        let localDeviceID: UUID
        var records: [TrustedDevice]
    }
    private static let maximumDevices = 32
    private static let query: [CFString: Any] = [
        kSecClass: kSecClassGenericPassword,
        kSecAttrService: "com.peercam.PeerCam.trust.v1",
        kSecAttrAccount: "paired-devices",
        kSecAttrSynchronizable: false,
        kSecUseDataProtectionKeychain: true
    ]
    let localDeviceID: UUID
    private let lock = NSLock()
    private var state: State

    init() throws {
        var query = Self.query
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            let fresh = State(version: 1, localDeviceID: UUID(), records: [])
            try Self.persist(fresh)
            state = fresh
        } else {
            guard status == errSecSuccess else { throw StoreError.keychain(status) }
            guard let data = item as? Data, data.count <= 65_536,
                  let decoded = try? JSONDecoder().decode(State.self, from: data),
                  decoded.version == 1, decoded.records.count <= Self.maximumDevices,
                  !decoded.records.contains(where: { $0.peerID == decoded.localDeviceID }),
                  Set(decoded.records.map(\.pairID)).count == decoded.records.count,
                  Set(decoded.records.map(\.peerID)).count == decoded.records.count else {
                throw StoreError.invalidData
            }
            state = decoded
        }
        localDeviceID = state.localDeviceID
    }

    func allRecords() throws -> [TrustedDevice] {
        lock.lock(); defer { lock.unlock() }
        return state.records
    }
    func record(forPeerID peerID: UUID) throws -> TrustedDevice? {
        lock.lock(); defer { lock.unlock() }
        return state.records.first { $0.peerID == peerID }
    }
    func save(_ record: TrustedDevice) throws {
        lock.lock(); defer { lock.unlock() }
        guard record.peerID != localDeviceID,
              !state.records.contains(where: { $0.pairID == record.pairID && $0.peerID != record.peerID }) else {
            throw StoreError.invalidData
        }
        var next = state
        next.records.removeAll { $0.peerID == record.peerID }
        guard next.records.count < Self.maximumDevices else { throw StoreError.full }
        next.records.append(record)
        try Self.persist(next)
        state = next
    }
    func remove(pairID: UUID) throws {
        lock.lock(); defer { lock.unlock() }
        var next = state
        next.records.removeAll { $0.pairID == pairID }
        try Self.persist(next)
        state = next
    }

    /// Tests persistence from the signed, sandboxed app without exposing keys.
    static func diagnose() throws {
        let store = try KeychainTrustStore()
        let before = try store.allRecords()
        var secret = Data(count: TrustedDevice.secretLength)
        let result = secret.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard result == errSecSuccess else { throw StoreError.keychain(result) }
        let record = try TrustedDevice(pairID: UUID(), peerID: UUID(), peerName: "PeerCam persistence check", secret: secret)
        try store.save(record)
        do {
            let reloaded = try KeychainTrustStore()
            guard reloaded.localDeviceID == store.localDeviceID,
                  try reloaded.record(forPeerID: record.peerID) == record else { throw StoreError.invalidData }
            try reloaded.remove(pairID: record.pairID)
            guard try KeychainTrustStore().allRecords() == before else { throw StoreError.invalidData }
        } catch {
            try? KeychainTrustStore().remove(pairID: record.pairID)
            throw error
        }
    }

    private static func persist(_ state: State) throws {
        let data = try JSONEncoder().encode(state)
        let result = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if result == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData] = data
            attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(attributes as CFDictionary, nil)
            guard added == errSecSuccess else { throw StoreError.keychain(added) }
        } else if result != errSecSuccess {
            throw StoreError.keychain(result)
        }
    }
}
