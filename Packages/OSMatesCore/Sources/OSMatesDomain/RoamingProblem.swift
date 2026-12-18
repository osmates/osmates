import Foundation

// What stops roaming, as `ServiceError.roaming` carries it (ADR-0260 point 26): the store, the machine's Mac, then this
// Mac's place among the store's Macs and the keys they share. Each names the store as this Mac knows it.
public enum RoamingProblem: Error, Codable, Hashable, Sendable, CustomStringConvertible {
    case unknownStore(String)
    // The write probe's step that showed it, in words.
    case storeLacksConditionalWrites(store: String, reason: String)
    case storeIsPublic(store: String)
    // `status` is the store's answer, nil for an endpoint or a bucket this Mac won't use; `code` is the provider's
    // error code, empty when it gave none.
    case storeRefused(store: String, status: Int?, code: String, reason: String)
    // A failed connection, or a 429 or 5xx at the last attempt: a write may or may not have landed.
    case storeUnavailable(store: String, reason: String)
    // An object the store should hold is missing or isn't what OSMates wrote.
    case storeDamaged(store: String, reason: String)
    // Another Mac has the machine: `mac` is its device ID and `name` its name where this Mac opens the roster's names.
    // A forced move names that Mac and `sequence` back, so that it replaces only the pointer the person was shown.
    case onAnotherMac(store: String, machine: String, mac: String, name: String?, since: Date, sequence: UInt64)
    // A forced move took the machine to another Mac, named by its name or device ID: this copy no longer starts as it.
    case movedAway(store: String, machine: String, to: String?)
    // Another Mac of the store has the machine, or none does and it waits in the store: this bundle is its seed.
    case parked(machine: String)
    // A write of the machine's pointer has no answer yet; the next request that reaches the store sends it again.
    case writeUnresolved(store: String, machine: String)
    // The store holds an older pointer or manifest than this Mac kept, at `found`.
    case rollbackRefused(store: String, machine: String, held: UInt64, found: UInt64)
    // A newer OSMates made the checkpoint.
    case manifestTooNew(store: String, machine: String, oldestReader: String)
    case deviceNotApproved(store: String)
    // The store holds no roster as new as the one this Mac verified.
    case rosterRollback(store: String, held: UInt64)
    case rosterUnverified(store: String, number: UInt64, reason: String)
    // A roster at a number this Mac verified, with other bytes, that the roster before it signs.
    case rosterReplaced(store: String, number: UInt64)
    // A roster in a format a newer build writes, which this one leaves in place.
    case rosterTooNew(store: String, number: UInt64)
    case objectUnverified(store: String, key: String, reason: String)
    case notARecipient(store: String, key: String)
    // The recovery key typed is not the one the store's newest roster names.
    case recoveryKeyInvalid(store: String)

    public var description: String {
        explanation.description
    }

    public var explanation: Explanation {
        switch self {
        case .unknownStore(let name):
            Explanation(
                problem: "This Mac has no store named \(host: name).", suggestion: "Add the store first.",
                kind: .wrongInput)
        case .storeLacksConditionalWrites(let store, let reason):
            Explanation(
                problem: "\(host: store) doesn't check the conditions of its writes: \(host: reason).",
                suggestion: "Use a provider that documents conditional writes on PutObject. Two Macs could otherwise "
                    + "run one machine at once.",
                kind: .wrongInput)
        case .storeIsPublic(let store):
            Explanation(
                problem: "\(host: store) lets anyone read its objects, without a signature.",
                suggestion: "Make the bucket private, then test the store again.", kind: .wrongInput)
        case .storeRefused(let store, _, "RequestTimeTooSkewed", _):
            Explanation(
                problem: "\(host: store) refused the request: this Mac's clock is off.",
                suggestion: "Set the date and time automatically in System Settings, then try again.",
                kind: .wrongInput)
        case .storeRefused(let store, let status?, let code, let reason):
            Explanation(
                problem: "\(host: store) answered \(status)" + (code.isEmpty ? "" : ", \(guest: code)")
                    + (reason.isEmpty ? "." : ": \(guest: reason)"),
                suggestion: "Check the store's endpoint, region, bucket and access key.", kind: .failed)
        case .storeRefused(let store, nil, _, let reason):
            Explanation(problem: "\(host: store) can't be used: \(host: reason).", kind: .wrongInput)
        case .storeUnavailable(let store, let reason):
            Explanation(
                problem: "\(host: store) can't be reached: \(host: reason).",
                suggestion: "Check the Mac's connection, then try again.", kind: .temporary)
        case .storeDamaged(let store, let reason):
            Explanation(
                problem: "\(host: store) is damaged: \(host: reason).",
                suggestion: "Someone with the store's credential may have deleted or changed its objects.",
                kind: .failed)
        case .onAnotherMac(let store, let machine, let mac, let name, let since, _):
            Explanation(
                problem: "\(host: machine) is on \(host: name ?? mac) since \(host: since.formatted(.iso8601)), as "
                    + "\(host: store) says.",
                suggestion: "Park it on that Mac, or force its move here: what that Mac did since its last checkpoint "
                    + "is then lost to this copy.",
                kind: .wrongInput)
        case .movedAway(let store, let machine, let to):
            Explanation(
                problem: to.map {
                    "A forced move through \(host: store) took \(host: machine) to \(host: $0), so this copy no longer "
                        + "starts as it."
                } ?? "A forced move through \(host: store) took \(host: machine) from this Mac, so this copy no longer "
                    + "starts as it.",
                suggestion: "Delete this copy, clone it into a machine of its own, or force the machine's move back "
                    + "here.",
                kind: .wrongInput)
        case .parked(let machine):
            Explanation(
                problem: "\(host: machine) is parked on this Mac: its disks wait here for its next move.",
                suggestion: "Move the machine here first.", kind: .wrongInput)
        case .writeUnresolved(let store, let machine):
            Explanation(
                problem: "A write of \(host: machine)'s pointer to \(host: store) has no answer yet.",
                suggestion: "Check the Mac's connection, then try again: OSMates sends it again first.",
                kind: .temporary)
        case .rollbackRefused(let store, let machine, let held, let found):
            Explanation(
                problem: "\(host: store) holds checkpoint \(found) of \(host: machine), older than checkpoint \(held) "
                    + "this Mac saw: someone with the store's credential put back an older pointer.",
                suggestion: "The machine's Mac writes its own pointer again at its next start or checkpoint.",
                kind: .failed)
        case .manifestTooNew(let store, let machine, let oldestReader):
            Explanation(
                problem:
                    "\(host: machine)'s checkpoint in \(host: store) needs OSMates \(host: oldestReader) or later.",
                suggestion: "Update OSMates on this Mac, then try again.", kind: .failed)
        case .deviceNotApproved(let store):
            Explanation(
                problem: "This Mac isn't one of \(host: store)'s Macs yet.",
                suggestion: "Approve it on a Mac of the store, or join with the store's recovery key.",
                kind: .wrongInput)
        case .rosterRollback(let store, let held):
            Explanation(
                problem:
                    "\(host: store) holds no roster as new as roster \(held), which this Mac verified: someone with the "
                    + "store's credential deleted rosters.",
                suggestion: "A change of the store's Macs on this Mac puts back the rosters it keeps.", kind: .failed)
        case .rosterUnverified(let store, let number, let reason):
            Explanation(
                problem: "Roster \(number) of \(host: store) doesn't verify: \(guest: reason). Only someone with the "
                    + "store's credential could have put it there.",
                suggestion: "A change of the store's Macs on one of its Macs takes its place.", kind: .failed)
        case .rosterReplaced(let store, let number):
            Explanation(
                problem: "Roster \(number) of \(host: store) isn't the one this Mac verified. Someone with the store's "
                    + "credential deleted it, and a Mac of the store or its recovery key signed another in its place.",
                suggestion: "Compare the store's Macs on each of them, and remove any you don't know.", kind: .failed)
        case .rosterTooNew(let store, let number):
            Explanation(
                problem: "Roster \(number) of \(host: store) is in a format a newer OSMates writes.",
                suggestion: "Update OSMates on this Mac, then try again.", kind: .failed)
        case .objectUnverified(let store, let key, let reason):
            Explanation(
                problem: "\(host: key) in \(host: store) doesn't verify: \(guest: reason)",
                suggestion: "Only a Mac of the store or its recovery key signs what it keeps there.", kind: .failed)
        case .notARecipient(let store, let key):
            Explanation(
                problem: "\(host: key) in \(host: store) isn't sealed to this Mac.",
                suggestion: "A Mac of the store seals it again to every Mac once it opens it.", kind: .failed)
        case .recoveryKeyInvalid(let store):
            Explanation(
                problem: "That recovery key isn't the one \(host: store)'s newest roster names.",
                suggestion: "Check the key you typed, or ask a Mac of the store to approve this one.",
                kind: .wrongInput)
        }
    }
}
