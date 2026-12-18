import Foundation

// config.json's `roaming` (ADR-0260 point 16): the store as this Mac names it, the machine's `roamingID`, and the device
// ID of the machine's Mac. It names this Mac only once `roam enable` or a move here ends, and none while the bundle is
// parked here.
public struct MachineRoaming: Codable, Hashable, Sendable {
    public var store: String
    public var roamingID: String
    public var mac: String?

    public init(store: String, roamingID: String, mac: String?) {
        self.store = store
        self.roamingID = roamingID
        self.mac = mac
    }
}
