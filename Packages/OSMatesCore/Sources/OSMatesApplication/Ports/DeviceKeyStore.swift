import Foundation
import OSMatesDomain

// Where osmatesd keeps this Mac's device keys and the recovery recipient that covers its machines (ADR-0260 point 15).
public protocol DeviceKeyStore: Sendable {
    // Made at the first call on this Mac, and bound to its HostIdentity ID.
    func deviceKeys() throws -> DeviceKeys
    func recoveryRecipient() throws -> RecoveryRecipient?
    func setRecoveryRecipient(_ recipient: RecoveryRecipient) throws
    // The store's that covers this Mac's machines that don't roam while it has no recovery key of its own.
    func storeRecoveryRecipient() throws -> StoreRecoveryRecipient?
    func setStoreRecoveryRecipient(_ recipient: StoreRecoveryRecipient) throws
}

// What a bundle holds of its TPM's state, in its tpm folder, its snapshots' and its saved memory's machine.plist
// (ADR-0260 point 16).
public struct TPMFiles: Hashable, Sendable {
    // libtpms's permanent state in the bundle's own tpm folder, sealed or not.
    public var hasPermanentState: Bool
    // Anything sealed already, which only the machine's key opens.
    public var hasSealedState: Bool
    // Files and volatile states an earlier build wrote, which a start seals.
    public var plain: Int

    public init(hasPermanentState: Bool = false, hasSealedState: Bool = false, plain: Int = 0) {
        self.hasPermanentState = hasPermanentState
        self.hasSealedState = hasSealedState
        self.plain = plain
    }
}

// A clone's copy of its source's TPM state, opened with the source's seal, or read plain where an earlier build left
// it so, and sealed with the clone's, beside the clone's key protector (ADR-0260 point 17).
public struct TPMCopy: Sendable {
    public var source: TPMSeal?
    public var clone: TPMSeal
    public var keyProtector: Data

    public init(source: TPMSeal?, clone: TPMSeal, keyProtector: Data) {
        self.source = source
        self.clone = clone
        self.keyProtector = keyProtector
    }
}
