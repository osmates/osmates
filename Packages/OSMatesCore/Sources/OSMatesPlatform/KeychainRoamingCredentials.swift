import Foundation
import OSMatesApplication
import OSMatesDomain

// Each store's access key as a generic password item, account the HostIdentity ID and the store's name, in the
// keychain osmatesd's device keys are in (ADR-0260 point 5). Never synchronizable.
public struct KeychainRoamingCredentials: RoamingCredentialStore {
    static let service = "com.osmates.OSMates.roaming-credential"

    private let host: any HostIdentity
    private let items: GenericPasswordItems

    public init(host: any HostIdentity, accessGroup: String?) {
        self.host = host
        items = GenericPasswordItems(service: Self.service, accessGroup: accessGroup)
    }

    public func credential(store: String) throws -> RoamingCredential? {
        try items.read(account(store)).map { try JSONDecoder().decode(RoamingCredential.self, from: $0) }
    }

    public func setCredential(_ credential: RoamingCredential, store: String) throws {
        try items.set(JSONEncoder().encode(credential), account: account(store))
    }

    public func removeCredential(store: String) throws {
        try items.delete(account(store))
    }

    private func account(_ store: String) throws -> String {
        try host.machineID + " " + store
    }
}
