import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Software keys in memory, in place of the keychain, which no test touches.
public final class FakeDeviceKeyStore: DeviceKeyStore {
    private struct State {
        var keys: DeviceKeys?
        var recovery: RecoveryRecipient?
        var storeRecovery: StoreRecoveryRecipient?
        var failure: (any Error & Sendable)?
        var made = 0
    }

    private let state = Mutex(State())

    public init() {}

    // Another Mac's keys, as a backup restored there finds none of this one's.
    public func forgetKeys() {
        state.withLock { $0.keys = nil }
    }

    // Each call throws `error` from now on, or answers again with nil.
    public func fail(with error: (any Error & Sendable)?) {
        state.withLock { $0.failure = error }
    }

    public var keysMade: Int { state.withLock { $0.made } }

    public func deviceKeys() throws -> DeviceKeys {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            if let keys = state.keys { return keys }
            let keys = DeviceKeys(
                deviceID: DeviceKeys.makeDeviceID(), kind: .software, agreementKey: P256.KeyAgreement.PrivateKey(),
                signingKey: P256.Signing.PrivateKey())
            state.keys = keys
            state.made += 1
            return keys
        }
    }

    public func recoveryRecipient() throws -> RecoveryRecipient? {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            return state.recovery
        }
    }

    public func setRecoveryRecipient(_ recipient: RecoveryRecipient) throws {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.recovery = recipient
        }
    }

    public func storeRecoveryRecipient() throws -> StoreRecoveryRecipient? {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            return state.storeRecovery
        }
    }

    public func setStoreRecoveryRecipient(_ recipient: StoreRecoveryRecipient) throws {
        try state.withLock { state in
            if let failure = state.failure { throw failure }
            state.storeRecovery = recipient
        }
    }
}
