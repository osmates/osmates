import Foundation
import OSMatesDomain
import Testing

// ADR-0287: a new machine's shares, forwards, network and nested virtualization follow the rules `vm set` has.
@Suite struct MachineRequestSettingsTests {
    static let share = SharedFolder(name: "code", folder: URL(filePath: "/Users/ana/src"))
    static let web = PortForward(hostPort: 8080, guestPort: 80)

    static func host(nested: Bool) -> HostCapacity {
        HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(
                cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30), nestedVirtualization: nested))
    }

    func problems(
        _ image: String, nested: Bool = true, _ change: (inout MachineRequest) -> Void
    ) throws -> [MachineRequestProblem] {
        let template = try #require(MachineTemplate.named(image))
        var request = MachineRequest(template: template, name: "dev")
        change(&request)
        return request.settingProblems(template: template, host: Self.host(nested: nested))
    }

    @Test func takesAllFourOnLinux() throws {
        let found = try problems("debian-13") {
            $0.shares = [Self.share]
            $0.forwards = [Self.web]
            $0.network = .shared(name: "lab")
            $0.nestedVirtualization = true
        }
        #expect(found.isEmpty)
    }

    @Test func refusesWhatBreaksARule() throws {
        #expect(
            try problems("debian-13") { $0.shares = [Self.share, Self.share] }.map(\.field) == [.shares])
        #expect(
            try problems("debian-13") { $0.forwards = [Self.web, Self.web] }
                == [MachineRequestProblem(.forwards, .settingRefused(.forward(.duplicate(Self.web.key))))])
        #expect(
            try problems("debian-13") { $0.forwards = [PortForward(hostPort: 80, guestPort: 80)] }.map(\.field)
                == [.forwards])
        #expect(try problems("debian-13") { $0.network = .shared(name: "") }.map(\.field) == [.network])
    }

    @Test func refusesNestedVirtualizationWhereItIsNot() throws {
        let refusal = { MachineRequestProblem(.nestedVirtualization, .settingRefused(.nestedVirtualization($0))) }
        #expect(
            try problems("debian-13", nested: false) { $0.nestedVirtualization = true } == [refusal(.notOnThisMac)])
        #expect(try problems("debian-13", nested: false) { $0.nestedVirtualization = false }.isEmpty)
        #expect(
            try problems(RestoreImage.catalogID) { $0.nestedVirtualization = true } == [refusal(.notOnMacOS)])
        let freeBSD = try problems(GuestImage.freeBSDID) { $0.nestedVirtualization = true }
        #expect(freeBSD == [refusal(.notOnFreeBSD)])
        #expect(freeBSD.first?.description == "OSMates offers no nested virtualization for FreeBSD machines.")
    }

    @Test func aSystemWithoutAGuestAgentTakesNoShareOrForward() throws {
        let found = try problems(GuestImage.freeBSDID) {
            $0.shares = [Self.share]
            $0.forwards = [Self.web]
            $0.network = .shared(name: "lab")
        }
        #expect(
            found == [
                MachineRequestProblem(.shares, .settingRefused(.noGuestAgent(.shares))),
                MachineRequestProblem(.forwards, .settingRefused(.noGuestAgent(.forwards))),
            ])
    }

    @Test func aCreationThatEndsAsATemplateTakesNone() throws {
        let ending = MachineTemplate.catalog().first { $0.becomesTemplate }
        let template = try #require(ending)
        var request = MachineRequest(template: template, name: "base")
        #expect(request.settingProblems(template: template, host: Self.host(nested: true)).isEmpty)
        request.forwards = [Self.web]
        request.network = .nat
        let found = request.settingProblems(template: template, host: Self.host(nested: true))
        #expect(found.map(\.field) == [.forwards, .network])
        #expect(found.allSatisfy { $0.reason == .settingsNotForTemplate })
    }

    // The record of a creation from before these fields still decodes (ADR-0047).
    @Test func aRequestWithoutThemReadsAsBefore() throws {
        let request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        let data = try JSONEncoder().encode(request)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("forwards") && !text.contains("network") && !text.contains("nestedVirtualization"))
        #expect(try JSONDecoder().decode(MachineRequest.self, from: data) == request)
    }

    // As the API writes a case (ADR-0169); an osmates of 0.9 wrote NAT as an object that holds nothing.
    @Test func aNetworkReadsAsTheAPIWritesIt() throws {
        for (choice, written) in [
            (NetworkChoice.nat, #""nat""#), (.shared(name: "lab"), #"{"shared":{"name":"lab"}}"#),
            (.hostOnly(name: "lab"), #"{"hostOnly":{"name":"lab"}}"#),
        ] {
            let data = try JSONEncoder().encode(choice)
            #expect(String(decoding: data, as: UTF8.self) == written)
            #expect(try JSONDecoder().decode(NetworkChoice.self, from: data) == choice)
        }
        let before = Data(#"{"nat":{}}"#.utf8)
        #expect(try JSONDecoder().decode(NetworkChoice.self, from: before) == .nat)
    }

    @Test func theTrailHasEachSetting() {
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        #expect(AuditDetail.machineRequest(request)["settings"] == nil)
        request.shares = [Self.share]
        request.forwards = [Self.web]
        request.network = .hostOnly(name: "lab")
        request.nestedVirtualization = true
        #expect(
            AuditDetail.machineRequest(request)["settings"]
                == .list(request.settings.map { AuditValue($0.description) }))
        #expect(request.settings.count == 4)
    }
}
