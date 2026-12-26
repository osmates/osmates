import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0286: Start Without Saving Changes and Keep This Machine from the library.
extension LibraryModelTests {
    static let screen = DisplaySpec(width: 1280, height: 800)

    // The copy "dev copy", running in worker 7, and the start that waited for it.
    func startWithoutSaving(_ model: LibraryModel) async throws -> LibraryEntry {
        let entry = try #require(item(model, "dev"))
        model.selection = entry.id
        let starting = Task { await model.startWithoutSaving(entry) }
        try await observing { item(model, "dev copy") != nil }
        let copy = try #require(item(model, "dev copy"))
        _ = try await supervisor.checkIn(copy.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: copy.id)
        await starting.value
        return try #require(item(model, "dev copy"))
    }

    @Test func aStartWithoutSavingShowsItsCopy() async throws {
        let dev = try await machine("dev", display: Self.screen)
        let model = makeModel()
        let running = try await run(model)
        activation.isActive = true

        let copy = try await startWithoutSaving(model)

        #expect(copy.isTemporary && copy.state == .running && model.failure == nil)
        #expect(model.selection == copy.id)
        #expect(item(model, "dev")?.state == .stopped)
        try await eventually {
            activation.broughtForward == [LibraryModel.WindowRequest(machine: copy.id, worker: 7)]
        }

        try await supervisor.report(.stopped, detail: nil, for: copy.id)
        launcher.exit(7)
        try await observing { item(model, "dev copy") == nil }
        #expect(item(model, "dev")?.id == dev.id && model.selection == nil)
        running.cancel()
    }

    // The copy that didn't start is gone, and with it the row that would say why.
    @Test func aCopyThatFailsToStartSaysWhyOfTheMachine() async throws {
        _ = try await machine("dev", display: Self.screen)
        let model = makeModel()
        let running = try await run(model)
        let entry = try #require(item(model, "dev"))

        let starting = Task { await model.startWithoutSaving(entry) }
        try await observing { item(model, "dev copy") != nil }
        let copy = try #require(item(model, "dev copy"))
        _ = try await supervisor.checkIn(copy.id, worker: 7, control: control)
        try await supervisor.report(.failed, detail: "the display could not start", for: copy.id)
        launcher.exit(7)
        await starting.value

        let failure = try #require(model.failure)
        #expect(failure.action == .startWithoutSaving && failure.machine == "dev")
        try await observing { item(model, "dev copy") == nil }
        running.cancel()
    }

    // Its alert offers no Start, which would start the machine itself and save its changes.
    @Test func aFailedStartWithoutSavingOffersNoOrdinaryStart() {
        let error = ServiceError.macOSMachineLimit(
            machine: "mac", running: ["a", "b"], othersHoldSlots: false, canWait: true)
        let start = LibraryModel.Failure(action: .start, machine: "mac", error: error).recoverable(title: "")
        let copy = LibraryModel.Failure(action: .startWithoutSaving, machine: "mac", error: error)
            .recoverable(title: "")
        #expect(start.actions.contains { $0.kind == .start })
        #expect(!copy.actions.contains { $0.kind == .start })
    }

    @Test func aRunningOrTemporaryMachineIsNotCopied() async throws {
        let dev = try await machine("dev")
        try await runMachine(dev)
        let model = makeModel()
        let running = try await run(model)

        await model.startWithoutSaving(try #require(item(model, "dev")))

        #expect(model.failure == nil && model.items.count == 1)
        running.cancel()
    }

    @Test func aKeptCopyJoinsTheMachines() async throws {
        _ = try await machine("dev", display: Self.screen)
        let model = makeModel()
        let running = try await run(model)
        let copy = try await startWithoutSaving(model)
        #expect(copy.canKeep)

        await model.keep(copy)

        #expect(model.failure == nil && item(model, "dev copy")?.isTemporary == false)
        #expect(item(model, "dev copy")?.canKeep == false)
        try await supervisor.report(.stopped, detail: nil, for: copy.id)
        launcher.exit(7)
        try await observing { item(model, "dev copy")?.state == .stopped }
        running.cancel()
    }
}
