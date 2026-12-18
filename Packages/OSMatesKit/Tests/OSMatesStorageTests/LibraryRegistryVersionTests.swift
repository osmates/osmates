import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesStorage

// `.volumes.json` as this build writes it, read by v0.7.0-beta.1, which refuses the whole file for one machine of a
// newer configuration version, and by a later build (ADR-0260 point 16).
@Suite struct LibraryRegistryVersionTests {
    // v0.7.0-beta.1's record and migration, as `git show v0.7.0-beta.1:` has them in LibraryFolders.swift and
    // MachineConfiguration.swift; its MachineConfiguration reads a version 2 machine as this build's does.
    enum Earlier {
        struct Record: Decodable {
            var volume: String
            var machines: [MachineConfiguration]
        }

        struct Registry: Decodable {
            var libraries: [Record] = []
        }

        static let currentVersion = 2

        static func migrate(_ object: inout [String: Any]) throws {
            guard let version = object["version"] as? Int else { throw MachineConfigurationError.unreadable("") }
            guard version <= currentVersion else { throw MachineConfigurationError.newerVersion(version) }
            if version == 1 {
                object["hostName"] = object["name"]
                object["version"] = 2
            }
        }

        static func migrated(_ data: Data) throws -> Data {
            guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                let libraries = object["libraries"] as? [[String: Any]]
            else { return data }
            object["libraries"] = try libraries.map { library in
                var library = library
                if let machines = library["machines"] as? [[String: Any]] {
                    library["machines"] = try machines.map { machine in
                        var machine = machine
                        try migrate(&machine)
                        return machine
                    }
                }
                return library
            }
            return try JSONSerialization.data(withJSONObject: object)
        }
    }

    static func machine(_ name: String, sealed: Bool) -> MachineConfiguration {
        var machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "me"))
        if sealed {
            machine.sealedTPM = true
        }
        return machine
    }

    static func registry(_ machines: [MachineConfiguration]) throws -> Data {
        let record = LibraryFolders.Record(
            volume: "7A1B2C3D-0000-4000-8000-0000000000E7", name: "Samsung T7", canLeaveTheMac: true,
            bookmark: Data([1]), path: "/Volumes/Samsung T7", machines: machines)
        return try JSONEncoder().encode(LibraryFolders.Registry(libraries: [record]))
    }

    @Test func anEarlierReleaseReadsTheFileWithoutTheSealedMachines() throws {
        let unsealed = Self.machine("dev", sealed: false)
        let sealed = Self.machine("win", sealed: true)
        let data = try Self.registry([unsealed, sealed])

        let earlier = try JSONDecoder().decode(Earlier.Registry.self, from: Earlier.migrated(data))

        #expect(earlier.libraries.map(\.machines) == [[unsealed]])
        #expect(sealed.version == 3 && unsealed.version == 2)
    }

    // A Linux machine that roams has no TPM, and is version 3 all the same: an earlier release never starts a machine
    // another Mac has.
    @Test func anEarlierReleaseLeavesARoamingMachineOut() throws {
        let unsealed = Self.machine("dev", sealed: false)
        var roaming = MachineConfiguration(
            name: "box", operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "me"))
        roaming.roaming = MachineRoaming(store: "home", roamingID: String(repeating: "ab", count: 16), mac: nil)
        let data = try Self.registry([unsealed, roaming])

        let earlier = try JSONDecoder().decode(Earlier.Registry.self, from: Earlier.migrated(data))

        #expect(earlier.libraries.map(\.machines) == [[unsealed]])
        #expect(roaming.version == 3)
        var bundle = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(roaming)) as? [String: Any])
        #expect(throws: MachineConfigurationError.newerVersion(3)) { try Earlier.migrate(&bundle) }
        let read = try JSONDecoder().decode(
            LibraryFolders.Registry.self, from: LibraryFolders.migrated(Self.registry([unsealed, roaming])))
        #expect(read.libraries.map(\.machines) == [[unsealed, roaming]])
        roaming.roaming = nil
        #expect(roaming.version == 2)
    }

    @Test func thisBuildReadsEveryMachineBack() throws {
        let machines = [Self.machine("dev", sealed: false), Self.machine("win", sealed: true)]

        let read = try JSONDecoder().decode(
            LibraryFolders.Registry.self, from: LibraryFolders.migrated(Self.registry(machines)))

        #expect(read.libraries.map(\.machines) == [machines])
    }

    // A later build's machine is left out, and the rest of the file is read.
    @Test func aNewerMachineIsLeftOutAlone() throws {
        let unsealed = Self.machine("dev", sealed: false)
        let data = try Self.registry([unsealed, Self.machine("win", sealed: true)])
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        var libraries = try #require(object["libraries"] as? [[String: Any]])
        var newer = try #require(libraries[0]["newerMachines"] as? [[String: Any]])
        newer[0]["version"] = MachineConfiguration.currentVersion + 1
        newer.append(["version": 4, "unknown": true])
        libraries[0]["newerMachines"] = newer
        object["libraries"] = libraries

        let read = try JSONDecoder().decode(
            LibraryFolders.Registry.self,
            from: LibraryFolders.migrated(JSONSerialization.data(withJSONObject: object)))

        #expect(read.libraries.map(\.machines) == [[unsealed]])
    }
}
