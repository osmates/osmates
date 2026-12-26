import Foundation
import OSMatesDomain
import Testing

// Tags in config.json, their rules, and what they follow (ADR-0284).
extension MachineConfigurationTests {
    @Test func tagsAreWrittenOnlyWhenThereAreSome() throws {
        var machine = configuration()
        let bytes = try machine.encoded()
        #expect(!String(decoding: bytes, as: UTF8.self).contains("tags"))
        #expect(try MachineConfiguration.decode(bytes).tags == nil)

        MachineSettingChange.tags(MachineTagEdit(adding: ["work", "client"])).apply(to: &machine)
        let version = machine.version
        #expect(try MachineConfiguration.decode(try machine.encoded()).tags == ["work", "client"])
        #expect(version == configuration().version, "an earlier OSMates reads the file")

        MachineSettingChange.tags(MachineTagEdit(removing: ["Work", "client"])).apply(to: &machine)
        #expect(machine.tags == nil)
        #expect(try machine.encoded() == bytes)
    }

    @Test func anImageHasNoTagsAndACheckpointAlwaysSaysWhich() {
        var machine = configuration()
        #expect(machine.forCheckpoint().tags == [])
        machine.tags = ["work"]
        #expect(machine.forImage().tags == nil)
        #expect(machine.forCheckpoint().tags == ["work"])
        #expect(machine.forCheckpoint().shares.isEmpty && machine.forCheckpoint().startsAtLogin == nil)
    }

    // OSMates 0.9.0's checkpoint has no list, so it takes none away.
    @Test func anArrivingCheckpointsTagsReplaceTheMacsOwn() {
        var here = configuration()
        here.tags = ["work"]
        var travelled = configuration()

        #expect(here.receiving(travelled).tags == ["work"], "sent by 0.9.0")
        travelled.tags = []
        #expect(here.receiving(travelled).tags == nil)
        travelled.tags = ["client"]
        #expect(here.receiving(travelled).tags == ["client"])
    }

    @Test func detailsHaveTheTags() {
        var machine = configuration()
        machine.tags = ["work"]
        #expect(MachineDetails(machine).tags == ["work"])
    }
}

@Suite struct MachineTagTests {
    @Test(arguments: [
        ("", MachineTag.Problem.empty), (" \u{200D} ", .empty), (String(repeating: "a", count: 65), .tooLong),
        ("a\u{202E}b", .hiddenCharacters), ("a\u{1B}b", .hiddenCharacters), ("a,b", .comma),
    ])
    func refuses(_ text: String, _ problem: MachineTag.Problem) {
        #expect(MachineTag.problem(of: MachineTag.normalized(text)) == problem)
    }

    @Test(arguments: ["work", "Khách hàng", "a/b:c", "2026", String(repeating: "a", count: 64)])
    func takes(_ text: String) {
        #expect(MachineTag.problem(of: MachineTag.normalized(text)) == nil)
    }

    @Test func anEditKeepsTheTagThatIsThere() {
        let edit = MachineTagEdit(adding: [" WORK ", "new", "New"], removing: ["old"])
        #expect(edit.applied(to: ["work", "Old"]) == ["work", "new"])
        #expect(MachineTagEdit(adding: ["work"]).spelled(as: ["Work"]).adding == ["Work"])
    }

    @Test func aMachineHasAtMostTwenty() throws {
        let full = (1...20).map { "tag \($0)" }
        #expect(throws: MachineTag.Problem.tooMany) { try MachineTagEdit(adding: ["more"]).validate(for: full) }
        try MachineTagEdit(adding: ["TAG 3"]).validate(for: full)
        try MachineTagEdit(adding: ["more"], removing: ["tag 1"]).validate(for: full)
        try MachineTagEdit(removing: ["tag 1"]).validate(for: full + ["one too many"])
        #expect(throws: MachineTag.Problem.comma) { try MachineTagEdit(adding: ["a,b"]).validate(for: []) }
    }

    // What another Mac sent: only tags, once each, at most a machine's.
    @Test func boundsTagsFromOutside() {
        #expect(MachineTag.accepted([" work ", "WORK", "a,b", "\u{202E}x", "", "client"]) == ["work", "client"])
        #expect(MachineTag.accepted((1...100).map { "tag \($0)" }).count == MachineTag.maximumCount)
    }

    @Test func theLibrarysTagsAreEachOnceInOrder() {
        #expect(MachineTag.all(of: [["work", "b 10"], ["Work", "b 2"], []]) == ["b 2", "b 10", "work"])
    }

    @Test func theChangeRoundTripsAndNeverReachesAWorker() throws {
        let change = MachineSettingChange.tags(MachineTagEdit(adding: ["work"], removing: ["old"]))
        #expect(change.timing == .anyTime)
        #expect(change.description == "add tag \"work\", remove tag \"old\"")
        #expect(
            try JSONDecoder().decode(MachineSettingChange.self, from: JSONEncoder().encode(change)) == change)
    }

    @Test func aListingKeepsTheMachinesWithEveryTag() {
        func listed(_ name: String, _ tags: [String]?) -> ListedMachine {
            let configuration = MachineConfiguration(
                name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "ana"), tags: tags)
            return ListedMachine(
                status: VirtualMachineStatus(id: configuration.id, name: name, state: .stopped),
                configuration: configuration)
        }
        let listing = LibraryListing(machines: [
            listed("dev", ["work", "linux"]), listed("web", ["Work"]), listed("bare", nil),
        ])
        #expect(listing.tagged(["work"]).machines.map(\.status.name) == ["dev", "web"])
        #expect(listing.tagged(["WORK", "linux"]).machines.map(\.status.name) == ["dev"])
        #expect(listing.tagged(["none"]).machines.isEmpty)
    }
}
