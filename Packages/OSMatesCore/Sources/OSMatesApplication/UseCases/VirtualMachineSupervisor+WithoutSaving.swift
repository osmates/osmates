import Foundation
import OSMatesDomain

// A run whose changes are thrown away is a temporary copy's: the machine's own files are only read, so no end of the
// run can leave it changed (ADR-0286).
extension VirtualMachineSupervisor {
    func startWithoutSavingChanges(_ name: String, options: StartOptions) async throws -> VirtualMachineStatus {
        guard !options.queue else {
            throw ServiceError.invalidInput("A start without saving changes doesn't wait in line.")
        }
        guard !options.installsDrivers else {
            throw ServiceError.invalidInput("A start without saving changes installs no drivers.")
        }
        let source = try await library.machine(named: name)
        let copy = try await temporaryCopy(of: source, for: options)
        var options = options
        options.discardsChanges = false
        do {
            return try await startMachine(named: copy.id.description, options: options, handedOn: false)
        } catch {
            // In a task of its own: a cancelled job's task would leave the copy behind.
            await Task { await self.removeIfEphemeral(copy.id) }.value
            throw Self.refusal(error, naming: source.name)
        }
    }

    // In the machine's turn, so that it neither starts nor changes while it is copied. The TPM goes along, as BitLocker
    // and Windows Hello need it, and a Mac's identifier, as its iCloud account and Xcode's devices do (ADR-0176).
    private func temporaryCopy(of source: MachineConfiguration, for options: StartOptions) async throws
        -> MachineConfiguration
    {
        let turn = Turn(machine: source.id, kind: .settings)
        await waitForTurn(turn)
        defer { endTurn(turn) }
        let machine = try await library.machine(named: source.id.description)
        guard !machine.isEphemeral else {
            throw ServiceError.invalidInput(.machine(.alreadyTemporary(machine.name)))
        }
        if options.inRecovery, machine.operatingSystem != .macOS {
            throw ServiceError.recoveryRefused(machine: machine.name, .notMacOS(system: machine.operatingSystem))
        }
        try refuseWhileBusy(machine.id, name: machine.name)
        try await refuseTemplate(machine)
        guard !isActive(machine.id), waitingStatus(of: machine) == nil else {
            throw ServiceError.alreadyRunning(machine.name)
        }
        try Self.refuse(options, of: machine)
        try await library.checkHardware(of: machine)
        try await refuseHeldElsewhere(machine)
        try await library.refuseUnopenedTPM(of: machine)
        // Its disk is as a power cut would leave it until it resumes.
        guard await library.suspension(of: machine) == nil else {
            throw ServiceError.invalidInput(.machine(.suspendedBeforeDiscarding(machine.name)))
        }
        return try await cloneMachine(
            CloneRequest(
                source: machine.id.description,
                name: MachineName.copy(of: machine.name, avoiding: try await library.nameIndex()), isEphemeral: true,
                keepsIdentifier: machine.operatingSystem == .macOS
                    && library.machineIdentifier(of: machine.id) != nil,
                tpm: .copy),
            ownedByRun: false)
    }

    // The copy is gone by now, so the refusal names the machine the person started.
    private static func refusal(_ error: any Error, naming source: String) -> any Error {
        switch error {
        case ServiceError.macOSMachineLimit(_, let running, let othersHoldSlots, _):
            ServiceError.macOSMachineLimit(
                machine: source, running: running, othersHoldSlots: othersHoldSlots, canWait: false)
        case ServiceError.machineIdentifierInUse(_, let running):
            ServiceError.machineIdentifierInUse(machine: source, running: running)
        default:
            error
        }
    }

    // A crashed worker is otherwise noticed at the next request, and the copy would stay until then.
    func watchWorker(of id: VirtualMachineID) {
        guard let worker = records[id]?.status.workerProcessIdentifier else { return }
        Task { [weak self, launcher] in
            await launcher.exited(worker)
            await self?.reapExitedWorkers()
        }
    }

    // Its deletion reads the mark again once it has begun, so either the machine is kept or this is refused.
    func keep(_ configuration: MachineConfiguration?) async throws {
        guard let configuration else {
            throw ServiceError.invalidSpecification(.machine(.fromSpecFileOnlyLive))
        }
        let (id, name) = (configuration.id, configuration.name)
        guard configuration.isEphemeral else {
            throw ServiceError.invalidInput(.machine(.notTemporary(name)))
        }
        guard !configuration.goesWithItsOwner else {
            throw ServiceError.invalidInput(.machine(.goesWithItsOwner(name)))
        }
        if records[id]?.status.state == .stopping {
            throw ServiceError.machineStopping(name)
        }
        try refuseWhileBusy(id, name: name)
        keeping.insert(id)
        do {
            try await library.record(.keep, for: configuration)
            keeping.remove(id)
        } catch {
            keeping.remove(id)
            // Its end may have left it to this change.
            if records[id] != nil {
                await removeIfEphemeral(id)
            }
            throw error
        }
        if let record = records[id], !record.status.state.isFinal, let control = record.control {
            // The machine is kept; a window that says otherwise until osmatesd's next start is all a lost answer costs.
            _ = try? await answered(by: id, call: "that it is kept", within: timing.quickAnswer) {
                try await control.apply(.keep)
            }
        }
        append(.settingsChanged, for: id, name: name)
    }
}
