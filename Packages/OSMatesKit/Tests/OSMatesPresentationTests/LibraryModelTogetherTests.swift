import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Duplicate, tags and several machines (ADR-0284).
extension LibraryModelTests {
    private static func copy(_ name: String) -> String { "\(name) copy" }

    private func ids(_ model: LibraryModel, _ names: String...) throws -> Set<VirtualMachineID> {
        Set(try names.map { try #require(item(model, $0)).id })
    }

    // MARK: Selection

    @Test func severalMachinesLeaveNoOneMachineSelected() async throws {
        let (model, running) = try await loadedModel("dev", "web", "zoo")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        let several = try ids(model, "web", "dev")

        navigation.selectedItems = Set(several.map(SidebarItem.machine))

        #expect(model.selectedItems.map(\.name) == ["dev", "web"], "the sidebar's order")
        #expect(model.selection == nil && model.selectedItem == nil && navigation.selection == nil)
        #expect(navigation.selectedItems == Set(several.map(SidebarItem.machine)))
        let detail = navigation.detail(updatePending: false, serviceRegistered: true)
        #expect(detail == .machines(model.selectedItems))
        #expect(navigation.scope == .machines)
    }

    // Command-A takes every row, and a Command-click on a page adds nothing to machines.
    @Test func onlyMachinesAreSelectedTogether() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        let machines = Set(try ids(model, "dev", "web").map(SidebarItem.machine))
        navigation.selection = .activity

        navigation.selectedItems = machines.union(SidebarItem.agents)
        #expect(navigation.selectedItems == machines && model.destination == nil)

        navigation.selectedItems = [.recordings]
        #expect(navigation.selection == .recordings && model.selectedMachines.isEmpty)
        navigation.selectedItems = [.recordings, .activity]
        #expect(navigation.selection == .activity, "the one just clicked")
        navigation.selectedItems = navigation.selectedItems
        #expect(navigation.selection == .activity, "what the list takes back changes nothing")
        navigation.selectedItems = [.activity, try #require(machines.first)]
        #expect(navigation.selectedItems == [try #require(machines.first)])
        navigation.selectedItems = []
        #expect(navigation.selection == nil)
    }

    @Test func aMachineThatGoesOrHidesLeavesTheSelection() async throws {
        let (model, running) = try await loadedModel("dev", "web", "zoo")
        defer { running.cancel() }
        model.selectedMachines = try ids(model, "dev", "web", "zoo")

        try await supervisor.deleteMachine(named: "zoo")
        try await observing { model.selectedMachines.count == 2 }
        model.searchText = "we"

        #expect(model.selectedItem?.name == "web")
    }

    // MARK: Tags

    @Test func tagsFilterAndSearch() async throws {
        let (model, running) = try await loadedModel("dev", "web", "zoo")
        defer { running.cancel() }
        func change(_ edit: MachineTagEdit, _ names: String...) async throws {
            await model.change(edit, of: try names.map { try #require(item(model, $0)) })
        }
        try await change(MachineTagEdit(adding: ["work"]), "dev", "web")
        try await change(MachineTagEdit(adding: ["homework"]), "zoo")
        try await change(MachineTagEdit(adding: ["linux"]), "dev")
        #expect(model.tags == ["homework", "linux", "work"] && model.togetherProgress == nil)

        model.searchText = "work"
        #expect(model.visibleItems.count == 3, "plain text finds part of a tag")
        #expect(model.suggestedTags == ["homework", "work"])
        model.searchText = ""
        model.searchTags = ["Work"]
        #expect(model.visibleItems.map(\.name) == ["dev", "web"], "a token is the whole tag")
        #expect(model.suggestedTags == ["homework", "linux"])
        model.searchTags = ["work", "linux"]
        #expect(model.visibleItems.map(\.name) == ["dev"])

        model.selection = item(model, "zoo")?.id
        #expect(model.searchTags.isEmpty, "a machine shown from elsewhere clears the search that hides it")
    }

    @Test func aRefusedTagIsTheMachinesFailure() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        await model.change(MachineTagEdit(adding: ["a,b"]), of: [try #require(item(model, "dev"))])
        #expect(model.failure?.action == .tags && model.failure?.machine == "dev")
        #expect(model.failure?.error as? ServiceError == .invalidInput(.tag(.comma)))
    }

    // MARK: Several

    @Test func eachActionTakesTheMachinesThatCan() async throws {
        let (model, running) = try await loadedModel("off", "up")
        defer { running.cancel() }
        try await runMachine(try await library.machine(named: "up"))
        try await observing { item(model, "up")?.state == .running }

        let machines = SeveralMachines(model.items)
        #expect(machines.targets(of: .start).map(\.name) == ["off"])
        #expect(machines.targets(of: .shutDown).map(\.name) == ["up"])
        #expect(machines.targets(of: .takeSnapshot).count == 2 && machines.targets(of: .tags).count == 2)
        #expect(machines.targets(of: .delete).isEmpty, "all or none")
        #expect(machines.targets(of: .forceStop).isEmpty)
    }

    @Test func aRoamingMachineIsDeletedAlone() throws {
        var entry = LibraryEntry.items(
            from: LibraryListing(machines: [
                ListedMachine(
                    status: VirtualMachineStatus(id: VirtualMachineID(), name: "win", state: .stopped),
                    configuration: MachineConfiguration(
                        name: "win", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                        account: GuestAccount(user: "ana")))
            ]), templates: [])[0]
        #expect(SeveralMachines([entry]).targets(of: .delete).count == 1)
        entry.configuration?.roaming = MachineRoaming(store: "home", roamingID: "r", mac: nil)
        #expect(SeveralMachines([entry]).targets(of: .delete).isEmpty)
    }

    @Test func deletesSeveralAndEmptiesTheSelection() async throws {
        let (model, running) = try await loadedModel("dev", "web", "zoo")
        defer { running.cancel() }
        model.selectedMachines = try ids(model, "dev", "web")

        await model.perform(.delete, on: model.selectedItems)

        #expect(model.items.map(\.name) == ["zoo"])
        #expect(model.selectedMachines.isEmpty && model.togetherFailure == nil && model.togetherProgress == nil)
    }

    @Test func oneAlertNamesTheMachinesThatFailed() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        launcher.fail(with: TestFailure())

        await model.perform(.start, on: model.items)

        let failure = try #require(model.togetherFailure)
        #expect(failure.action == .start && failure.total == 2)
        #expect(failure.machines.map(\.name) == ["dev", "web"], "the second is tried after the first failed")
        #expect(model.failure == nil && model.togetherProgress == nil)
    }

    @Test func oneMachinesFailureIsTheLibrarysAlert() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        launcher.fail(with: TestFailure())

        await model.perform(.start, on: model.items)

        #expect(model.failure?.action == .start && model.togetherFailure == nil)
    }

    // MARK: Duplicate

    @Test func duplicatesAndSelectsTheCopy() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let dev = try #require(item(model, "dev"))
        #expect(DuplicateQuestion(dev) == nil)
        model.selection = dev.id

        await model.duplicate(dev, as: model.duplicateName(of: dev, copy: Self.copy))

        #expect(model.selectedItem?.name == "dev copy" && model.selectedItem?.hostName == "dev-copy")
        #expect(model.duplicates.isEmpty && item(model, "dev")?.isDuplicating == false)
        #expect(model.duplicateName(of: dev, copy: Self.copy) == "dev copy 2")
    }

    @Test func aRefusedDuplicateIsTheLibrarysAlert() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let dev = try #require(item(model, "dev"))

        await model.duplicate(dev, as: "dev")

        #expect(model.failure?.action == .duplicate && model.failure?.error as? ServiceError == .machineExists("dev"))
        #expect(model.selection != dev.id && item(model, "dev")?.isDuplicating == false)
    }

    // Asked again with force, for a running Windows machine whose disk may stall it (ADR-0053).
    @Test func duplicateAnywayIsOffered() {
        let action = RecoveryAction.goAheadWhileRunning(machine: "win", .clone(name: "win copy", tpm: .copy))
        let error = ServiceFailure(explanation: Explanation(problem: "It may stall.", actions: [action]))
        let duplicate = LibraryModel.Failure(action: .duplicate, machine: "win", error: error)
        #expect(duplicate.recoverable(title: "").actions == [action])
        #expect(
            LibraryModel.Failure(action: .start, machine: "win", error: error).recoverable(title: "").actions.isEmpty)
    }

    @Test(arguments: [
        ("dev", [], "dev copy"), ("dev", ["dev copy"], "dev copy 2"), ("dev copy", ["dev copy"], "dev copy 2"),
        ("dev copy 2", ["dev copy", "dev copy 2"], "dev copy 3"), ("dev 2", [], "dev 2 copy"),
        ("copy", [], "copy copy"),
    ])
    func countsCopies(_ name: String, _ taken: [String], _ expected: String) {
        #expect(DuplicateName.next(for: name, copy: Self.copy) { taken.contains($0) } == expected)
    }

    @Test func aLongNameIsCutToFit() {
        let name = String(repeating: "a", count: MachineName.maximumLength)
        let copy = DuplicateName.next(for: name, copy: Self.copy) { _ in false }
        #expect(copy.count == MachineName.maximumLength && copy.hasSuffix("a copy"))
    }

    @Test func asksWhereTheCopyDiffersFromWhatThePersonSees() throws {
        func question(_ scenario: MachineScenario) throws -> DuplicateQuestion? {
            DuplicateQuestion(try #require(scenario.entry))
        }
        #expect(try question(MachineScenario(state: .stopped)) == nil)
        #expect(try question(MachineScenario(state: .running))?.leftOut == .openWork)
        #expect(try question(MachineScenario(state: .suspended))?.leftOut == .savedMemory)
        let windows = try #require(try question(MachineScenario(state: .stopped, system: .windows)))
        #expect(windows.needsTPM && windows.leftOut == nil)
    }
}
