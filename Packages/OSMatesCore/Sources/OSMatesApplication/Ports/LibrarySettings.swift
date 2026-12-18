import Foundation
import OSMatesDomain

// The library's settings that osmatesd keeps (ADR-0124).
public protocol LibrarySettings: Sendable {
    // Off until the person turns it on: machine bundles stay out of Time Machine.
    var backsUpMachines: Bool { get }
    func setBacksUpMachines(_ on: Bool)
    // The offer of the recovery key the app shows next, which each occasion makes once (ADR-0260 point 15).
    var recoveryKeyOffer: RecoveryKeyOffer? { get }
    var madeRecoveryKeyOffers: Set<RecoveryKeyOffer> { get }
    func setRecoveryKeyOffer(_ offer: RecoveryKeyOffer?, made: Set<RecoveryKeyOffer>)
    var storeRecoveryOffer: StoreRecoveryOffer? { get }
    func setStoreRecoveryOffer(_ offer: StoreRecoveryOffer?)
}
