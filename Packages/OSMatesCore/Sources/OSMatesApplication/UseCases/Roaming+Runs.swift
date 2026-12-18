import Foundation
import OSMatesDomain

// A roaming machine starts only on its Mac: its bundle and the newest pointer this Mac kept name this Mac, nothing
// holds it and no write of a park or a move is unresolved (ADR-0260 points 9, 11, 12 and 24). A read that fails
// leaves the record to decide.
extension Roaming: RoamingRuns, MachineEventSink {
    static let runningRead = Duration.seconds(15 * 60)

    public func allowStart(_ machine: MachineConfiguration) async throws {
        guard let roaming = machine.roaming else { return }
        let me = try keys().deviceID.hexText
        guard roaming.mac == me, !holding.contains(roaming.roamingID) else {
            throw ServiceError.roaming(.parked(machine: machine.name))
        }
        if machineWork == 0 {
            do {
                try await onMachineTail { try await self.readPointer(of: roaming, name: machine.name) }
            } catch {
                log("\(machine.name)'s pointer wasn't read before its start: \(error)")
            }
        }
        let record = try stores().first { $0.name == roaming.store }?.machine(roaming.roamingID)
        if let unresolved = record?.unresolved.first, [.park, .moveHere, .forcedMove].contains(unresolved.kind) {
            throw ServiceError.roaming(.writeUnresolved(store: roaming.store, machine: machine.name))
        }
        guard let pointer = record?.pointer else { throw ServiceError.roaming(.parked(machine: machine.name)) }
        guard pointer.mac == me else {
            throw ServiceError.roaming(.movedAway(store: roaming.store, machine: machine.name, to: nil))
        }
    }

    public func noteRun(of machine: MachineConfiguration) async throws {
        try await bundles?.noteRun(machine.id)
    }

    public func kept(_ machine: MachineConfiguration) async -> RoamingMachineStatus? {
        guard let roaming = machine.roaming, let keys = try? keys(),
            let state = try? stores().first(where: { $0.name == roaming.store })
        else { return nil }
        let record = state.machine(roaming.roamingID) ?? RoamingMachineState(roamingID: roaming.roamingID)
        let bundle = RoamingBundle(configuration: machine, isRunning: false, isSuspended: false, ranSinceIndex: false)
        let mac = record.pointer?.mac
        let names = try? Session.chain(of: state).newest.names(kid: keys.recipient.kid, key: keys.agreementKey)
        return RoamingMachineStatus(
            store: roaming.store, roamingID: roaming.roamingID, machine: machine.name,
            place: Self.place(mac, bundle: bundle, record: record, me: keys), mac: mac,
            macName: mac.flatMap { names?[$0] }, sequence: record.pointer?.sequence,
            checkpointAt: record.pointer?.checkpointAt)
    }

    private func readPointer(of roaming: MachineRoaming, name: String) async throws {
        var context = try await context(roaming.store, roamingID: roaming.roamingID, name: name)
        _ = try await readPointer(&context)
    }

    public nonisolated func note(_ event: VirtualMachineEvent) {
        if case .state = event.kind {
            stateIncoming.yield(event)
        }
    }

    public func followRuns() async {
        for await event in stateEvents {
            guard case .state(let state, let detail) = event.kind else { continue }
            let before = runStates.updateValue(state, forKey: event.machine)
            if state.isFinal {
                runReads.removeValue(forKey: event.machine)?.cancel()
            } else if runReads[event.machine] == nil, let roaming = await roamingHere(event.name) {
                let name = event.name
                runReads[event.machine] = Task { await self.readWhileRunning(roaming, name: name) }
            }
            guard state == .stopped, detail == nil, let before, !before.isFinal,
                settings?.checkpointsAtShutdown == true, await roamingHere(event.name) != nil
            else { continue }
            let name = event.name
            Task {
                do {
                    _ = try await self.roaming(.checkpoint(machine: name)) { _ in }
                } catch {
                    self.log("\(name)'s checkpoint at shutdown failed: \(error)")
                }
            }
        }
    }

    private func roamingHere(_ name: String) async -> MachineRoaming? {
        guard let bundle = try? await bundles?.machine(named: name), let roaming = bundle.configuration.roaming,
            let me = try? keys().deviceID.hexText, roaming.mac == me
        else { return nil }
        return roaming
    }

    // A read that finds another Mac named makes this copy a fork, which status shows and no checkpoint or start takes.
    private func readWhileRunning(_ roaming: MachineRoaming, name: String) async {
        while true {
            do {
                try await clock.sleep(until: clock.now + Self.runningRead)
            } catch {
                return
            }
            // Another machine's work only delays the read; this one's own may be its park or move.
            guard machineRequests[name] == nil, machineRequests[roaming.roamingID] == nil else { continue }
            do {
                try await onMachineTail { try await self.readPointer(of: roaming, name: name) }
            } catch {
                log("\(name)'s pointer wasn't read while it runs: \(error)")
                continue
            }
            let record = try? stores().first { $0.name == roaming.store }?.machine(roaming.roamingID)
            if let mac = record?.pointer?.mac, mac != (try? keys().deviceID.hexText) {
                log("\(name) moved to another Mac while it runs here: this copy is a fork.")
            }
        }
    }
}
