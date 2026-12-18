import Foundation
import OSMatesDomain

// A Mac with no recovery key of its own takes a store's for its machines that don't roam (ADR-0260 point 15). One the
// person gave this Mac, to make the store, to join it or as its new key, it takes at once. One another Mac chose
// waits in osmatesd's status until `recovery-key use --store` takes it: the person decides whether that Mac's choice
// opens this Mac's machines.
extension Roaming {
    func useRecoveryKey(_ name: String) async throws -> RoamingRosterChange {
        try await editions.require(.machineRoaming, .keep)
        var session = try await open(name)
        try await refreshForChange(&session)
        _ = try session.member()
        guard try deviceKeys.recoveryRecipient() == nil else {
            throw ServiceError.invalidInput(
                "This Mac has a recovery key of its own, which covers its machines that don't roam.")
        }
        let newest = try session.chain().newest
        let resealing = try await useRecovery(StoreRecoveryRecipient(store: name, recipient: newest.recovery))
        return RoamingRosterChange(store: name, roster: newest.number, resealing: resealing)
    }

    // After a roster this Mac verified or signed. Only the store whose key this Mac uses, or any while it uses none,
    // and one offer at a time.
    func followRecovery(_ state: RoamingStoreState, me: String, chosenHere: Bool) async {
        guard bundles != nil, let settings, let newest = try? Session.chain(of: state).newest,
            newest.mac(me) != nil
        else { return }
        let used: StoreRecoveryRecipient?
        do {
            guard try deviceKeys.recoveryRecipient() == nil else { return }
            used = try deviceKeys.storeRecoveryRecipient()
        } catch {
            return
        }
        let name = state.name
        if let used, used.store != name { return }
        if used?.recipient.kid == newest.recovery.kid {
            if settings.storeRecoveryOffer?.store == name {
                settings.setStoreRecoveryOffer(nil)
            }
            return
        }
        guard chosenHere else {
            if settings.storeRecoveryOffer.map({ $0.store == name }) ?? true {
                settings.setStoreRecoveryOffer(StoreRecoveryOffer(store: name, roster: newest.number))
            }
            return
        }
        do {
            _ = try await useRecovery(StoreRecoveryRecipient(store: name, recipient: newest.recovery))
        } catch {
            log("\(name)'s recovery key covers none of this Mac's machines that don't roam yet: \(error)")
        }
    }

    // In the keychain before any key protector, as this Mac's own.
    private func useRecovery(_ used: StoreRecoveryRecipient) async throws -> RecoveryKeyResealing {
        let library = try library
        try deviceKeys.setStoreRecoveryRecipient(used)
        if settings?.storeRecoveryOffer?.store == used.store {
            settings?.setStoreRecoveryOffer(nil)
        }
        return try await library.resealToStoreRecovery(used.recipient)
    }
}
