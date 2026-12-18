import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// Roaming machines between Macs of one store, each over the S3 client, a bucket in the test process and a library in
// memory: enable, checkpoint, park, move here, a forced move, races, lost answers, rollbacks and history (ADR-0260
// points 6 to 18 and 25).
@Suite(.timeLimit(.minutes(1))) struct RoamingMachineTests {
    typealias Mac = RoamingTests.Mac

    static let chunk = 1 << 16

    // A Linux machine in `mac`'s library, a chunk for each fill byte: nil is a hole, 0 a chunk of zeros.
    @discardableResult
    static func linux(_ name: String, on mac: Mac, chunks: [UInt8?]) -> VirtualMachineID {
        let configuration = MachineConfiguration(
            name: name, operatingSystem: .linux, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: .randomLocallyAdministered()), account: GuestAccount(user: "me"))
        mac.library.add(
            FakeRoamingBundles.Machine(
                configuration: configuration, disks: ["disk.img": disk(chunks)],
                files: [RoamingFileName.nvram: Data("nvram".utf8)]))
        return configuration.id
    }

    static func disk(_ chunks: [UInt8?]) -> FakeRoamingBundles.Disk {
        var bytes = Data()
        var holes = Set<UInt64>()
        for (position, fill) in chunks.enumerated() {
            if fill == nil {
                holes.insert(UInt64(position * chunk))
            }
            bytes.append(Data(repeating: fill ?? 0, count: chunk))
        }
        return FakeRoamingBundles.Disk(bytes: bytes, holes: holes)
    }

    static func store(_ macs: Mac...) async throws -> FakeS3 {
        let fake = FakeS3()
        _ = try await RoamingTests.made(fake, by: macs[0])
        for mac in macs.dropFirst() {
            try await RoamingTests.joined(mac, fake, approvedBy: macs[0])
        }
        return fake
    }

    static func problem(_ body: () async throws -> some Any) async -> RoamingProblem? {
        do {
            _ = try await body()
            return nil
        } catch ServiceError.roaming(let problem) {
            return problem
        } catch {
            return nil
        }
    }

    static func pointerKey(_ roamingID: String) -> String {
        RoamingTests.key(RoamingObjectKey.pointer(roamingID))
    }

    static func pointer(_ fake: FakeS3, _ roamingID: String) throws -> RoamingPointer {
        let data = try #require(fake.object(at: pointerKey(roamingID)))
        return try SignedRoamingPointer(json: data).accept(in: RoamingTests.chain(fake), roamingID: roamingID)
    }

    static func objects(_ fake: FakeS3, _ folder: String) -> [String] {
        fake.keys.filter { $0.contains("/\(folder)/") }
    }

    // MARK: - Moves

    @Test func aMachineMovesThroughAPark() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1, nil, 0, 2, 1])

        let enabled = try await a.enable("box")
        await a.roaming.historiesEnded()

        #expect(enabled.place == .thisMac && enabled.sequence == 1)
        #expect(Self.objects(fake, "chunks").count == 2)
        #expect(Self.objects(fake, "files").count == 2)
        let aMac = try a.me
        let bMac = try b.me
        #expect(a.library.machine(id)?.configuration.roaming?.mac == aMac)
        #expect(a.awake.states.first == true && !a.awake.prevents)

        let parked = try await a.park("box")

        #expect(parked.place == .parked && parked.sequence == 3)
        let left = try #require(a.library.machine(id))
        #expect(left.keys == nil && left.configuration.roaming?.mac == nil && left.index?.sequence == 2)
        #expect(left.snapshots == [.checkpoint(sequence: 1), .checkpoint(sequence: 2)])
        #expect(try Self.pointer(fake, enabled.roamingID).mac == nil)

        let moved = try await b.moveHere(enabled.roamingID)

        #expect(moved.place == .thisMac && moved.sequence == 4 && moved.machine == "box")
        let arrived = try #require(b.library.machine(id))
        #expect(arrived.disks["disk.img"]?.bytes == left.disks["disk.img"]?.bytes)
        #expect(arrived.files[RoamingFileName.nvram] == Data("nvram".utf8))
        #expect(arrived.snapshots == [.received(sequence: 2)] && arrived.generationIDs == 1)
        #expect(arrived.configuration.roaming?.mac == bMac && arrived.index?.manifest == left.index?.manifest)
        let roster = try RoamingTests.chain(fake).newest
        let kids = roster.macs.map(\.kid) + [try roster.recovery.recipient().kid]
        #expect(Set(arrived.recipients) == Set(kids), "the store's Macs and its recovery recipient")
        #expect(try await a.status().map(\.place) == [.anotherMac])
        #expect(try await b.status().map(\.place) == [.thisMac])
    }

    @Test func aMoveHereFindsTheMachineByTheNameOfItsCheckpoint() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        _ = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1])
        _ = try await a.enable("box")
        _ = try await a.park("box")

        let moved = try await b.moveHere("box")

        #expect(moved.place == .thisMac && moved.machine == "box")
    }

    @Test func twoMacsRacingAMoveHereLeaveOneWithTheMachine() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let c = Mac("Mini")
        let fake = try await Self.store(a, b, c)
        Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.park("box")

        async let first = Self.problem { try await b.moveHere(roamingID) }
        async let second = Self.problem { try await c.moveHere(roamingID) }
        let problems = await [first, second]

        #expect(problems.filter { $0 == nil }.count == 1)
        let loser = try #require(problems.compactMap(\.self).first)
        guard case .onAnotherMac(_, _, let mac, _, _, let sequence) = loser else {
            Issue.record("\(loser)")
            return
        }
        let pointer = try Self.pointer(fake, roamingID)
        #expect(sequence == 4 && pointer.mac == mac)
        let contenders = [try b.me, try c.me]
        #expect(contenders.contains(mac))
    }

    @Test func aForcedMoveTakesTheMachineFromASleepingMacWhichFindsItsCopyAFork() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID

        let refused = await Self.problem { try await b.moveHere(roamingID) }
        guard case .onAnotherMac(_, _, let mac, let name, _, let sequence) = refused else {
            Issue.record("\(String(describing: refused))")
            return
        }
        let aMac = try a.me
        let bMac = try b.me
        #expect(mac == aMac && name == "Studio" && sequence == 1)
        let stale = await Self.problem {
            try await b.moveHere(roamingID, force: RoamingPointer.Force(mac: mac, sequence: 0))
        }
        guard case .onAnotherMac = stale else {
            Issue.record("\(String(describing: stale))")
            return
        }

        let forced = try await b.moveHere(roamingID, force: RoamingPointer.Force(mac: mac, sequence: sequence))

        #expect(forced.place == .thisMac && forced.sequence == 2)
        #expect(try Self.pointer(fake, roamingID).forcedFrom == RoamingPointer.Force(mac: mac, sequence: 1))
        #expect(b.securityEvents == [.forcedMove])
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([3, 2]) }
        let movedAway = await Self.problem { try await a.checkpoint("box") }
        #expect(movedAway == .movedAway(store: "home", machine: "box", to: "Air"))
        #expect(try await a.status().map(\.place) == [.fork])
        #expect(a.library.machine(id)?.configuration.roaming?.mac == aMac)
        #expect(try Self.pointer(fake, roamingID).mac == bMac)
    }

    // A fork's bundle waits parked while it moves back: a store out of reach midway leaves nothing that starts or
    // checkpoints its old disks (ADR-0260 point 8 step 4).
    @Test func aForkMovingBackStaysParkedUntilItsStateArrives() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        _ = try await b.moveHere(roamingID, force: RoamingPointer.Force(mac: try a.me, sequence: 1))
        b.library.change(id) { $0.disks["disk.img"] = Self.disk([3, 2]) }
        _ = try await b.park("box")
        await b.roaming.historiesEnded()
        a.chunks.setAvailable(0)
        fake.failNext(
            Array(repeating: .status(503), count: 4), method: "GET", at: try Self.chunkKey(a, id, fill: 3))

        let unreachable = await Self.problem { try await a.moveHere(roamingID) }

        guard case .storeUnavailable = unreachable else {
            Issue.record("\(String(describing: unreachable))")
            return
        }
        #expect(try Self.pointer(fake, roamingID).mac == (try a.me), "the move goes on when it's asked again")
        let fork = try #require(a.library.machine(id)?.configuration)
        #expect(await Self.problem { try await a.roaming.allowStart(fork) } == .parked(machine: "box"))
        #expect(await Self.problem { try await a.checkpoint("box") } == .parked(machine: "box"))
        #expect(try await a.moveHere(roamingID).place == .thisMac)
        #expect(a.library.machine(id)?.disks["disk.img"]?.bytes == Self.disk([3, 2]).bytes)
    }

    @Test func aForcedMoveTakesTheCheckpointWhosePointerNeverLanded() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([3, 2]) }
        fake.failNext(
            Array(repeating: .lostAnswer(committed: false), count: 4), method: "PUT", at: Self.pointerKey(roamingID))
        let unresolved = await Self.problem { try await a.checkpoint("box") }
        #expect(unresolved == .writeUnresolved(store: "home", machine: "box"))

        _ = try await b.moveHere(roamingID, force: RoamingPointer.Force(mac: try a.me, sequence: 1))

        #expect(b.library.machine(id)?.disks["disk.img"]?.bytes == Self.disk([3, 2]).bytes)
        #expect(b.library.machine(id)?.snapshots == [.received(sequence: 2)])
    }

    // A manifest names the first release of its format, not its build: a patch behind takes it.
    @Test func aCheckpointOfANewerBuildMovesToOneOfItsFormat() async throws {
        let a = Mac("Studio", version: "0.8.2")
        let b = Mac("Air", version: "0.8.0-beta.1")
        _ = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.park("box")

        #expect(try await b.moveHere(roamingID).place == .thisMac)
    }

    @Test func aManifestTooNewIsRefusedBeforeThePointerNamesThisMac() async throws {
        let a = Mac("Studio")
        let b = Mac("Air", version: "0.7.9")
        let fake = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.park("box")

        let refused = await Self.problem { try await b.moveHere(roamingID) }

        #expect(
            refused
                == .manifestTooNew(
                    store: "home", machine: roamingID, oldestReader: RoamingManifest.oldestFormatReader))
        let pointer = try Self.pointer(fake, roamingID)
        #expect(pointer.mac == nil && pointer.sequence == 3)
        #expect(b.library.machines.isEmpty)
    }

    @Test func aMoveThatCantWriteHereParksThePointerAgain() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.park("box")
        b.library.failReceive(afterWrites: 1)

        _ = await Self.problem { try await b.moveHere(roamingID) }

        #expect(try Self.pointer(fake, roamingID).mac == nil)
        #expect(b.record(roamingID)?.moving == nil)
    }

    // Short of room for a prefetch, the move meets the gap only once the pointer names it.
    @Test func aMoveThatMissesAChunkParksThePointerAgain() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.park("box")
        fake.delete(at: try #require(Self.objects(fake, "chunks").first))
        b.chunks.setAvailable(0)

        let refused = await Self.problem { try await b.moveHere(roamingID) }

        guard case .storeDamaged = refused else {
            Issue.record("\(String(describing: refused))")
            return
        }
        #expect(try Self.pointer(fake, roamingID).mac == nil)
    }

    // MARK: - Prefetch

    static func chunkGETs(_ fake: FakeS3, after count: Int) -> Int {
        fake.requests.dropFirst(count).filter { $0.method == "GET" && $0.path.contains("/chunks/") }.count
    }

    @Test func aPrefetchWhileAnotherMacHasTheMachineLeavesItsMoveNoChunkToFetch() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1, nil, 0, 2, 1])
        let roamingID = try await a.enable("box").roamingID

        let prefetched = try await b.prefetch("box")

        #expect(prefetched.place == .anotherMac && prefetched.prefetched != nil)
        #expect(b.chunks.objects(of: roamingID).count == 2, "a hole and a chunk of zeros aren't fetched")
        let pointer = try Self.pointer(fake, roamingID)
        #expect(pointer.mac == (try a.me) && pointer.sequence == 1, "a prefetch writes nothing")

        _ = try await a.park("box")
        let before = fake.requests.count
        let moved = try await b.moveHere(roamingID)

        #expect(moved.place == .thisMac && moved.prefetched == nil)
        #expect(Self.chunkGETs(fake, after: before) == 0)
        #expect(b.library.machine(id)?.disks["disk.img"]?.bytes == a.library.machine(id)?.disks["disk.img"]?.bytes)
        #expect(b.chunks.objects(of: roamingID).isEmpty)
    }

    // Only what differs from the checkpoint this Mac last had, and only the newest checkpoint's.
    @Test func aPrefetchTakesWhatThisMacsCopyLacks() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        _ = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1, 2, 3])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.park("box")
        _ = try await b.moveHere(roamingID)
        _ = try await b.park("box")
        _ = try await a.moveHere(roamingID)
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([4, 2, 3]) }
        try await a.library.noteRun(id)
        _ = try await a.checkpoint("box")

        _ = try await b.prefetch("box")

        #expect(Set(b.chunks.objects(of: roamingID).keys) == [try Self.chunkID(a, id, fill: 4)])

        a.library.change(id) { $0.disks["disk.img"] = Self.disk([5, 2, 3]) }
        try await a.library.noteRun(id)
        _ = try await a.checkpoint("box")
        _ = try await b.prefetch("box")

        #expect(Set(b.chunks.objects(of: roamingID).keys) == [try Self.chunkID(a, id, fill: 5)])
    }

    @Test func aPrefetchedChunkThatDoesntOpenIsReadFromTheStore() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        _ = try await b.prefetch(roamingID)
        b.chunks.replace(try Self.chunkID(a, id, fill: 1), of: roamingID, with: Data("not a chunk".utf8))
        _ = try await a.park("box")
        let before = fake.requests.count

        _ = try await b.moveHere(roamingID)

        #expect(Self.chunkGETs(fake, after: before) == 1)
        #expect(b.library.machine(id)?.disks["disk.img"]?.bytes == a.library.machine(id)?.disks["disk.img"]?.bytes)
    }

    @Test func aMoveThatMissesAChunkRefusesBeforeThePointerNamesThisMac() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        let parked = try await a.park("box")
        fake.delete(at: try #require(Self.objects(fake, "chunks").first))

        let refused = await Self.problem { try await b.moveHere(roamingID) }

        guard case .storeDamaged = refused else {
            Issue.record("\(String(describing: refused))")
            return
        }
        let pointer = try Self.pointer(fake, roamingID)
        #expect(pointer.mac == nil && pointer.sequence == parked.sequence)
    }

    @Test func aPrefetchShortOfRoomIsRefused() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        _ = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1, 2])
        let roamingID = try await a.enable("box").roamingID
        b.chunks.setAvailable(1000)

        let error = await #expect(throws: ServiceError.self) { try await b.prefetch(roamingID) }

        guard case .insufficientSpace(_, let available, _, .prefetch)? = error else {
            Issue.record("\(String(describing: error))")
            return
        }
        #expect(available == 1000 && b.chunks.objects(of: roamingID).isEmpty)
    }

    // MARK: - Lost answers

    @Test func aPointerWriteWhoseAnswerWasLostIsFoundByItsWriteID() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        fake.failNext([.lostAnswerCommittingLater], method: "PUT", at: Self.pointerKey(roamingID))

        let saved = try await a.checkpoint("box")

        #expect(saved.sequence == 2 && a.record(roamingID)?.unresolved == [])
    }

    @Test func anUnresolvedPointerWriteIsSentAgainBeforeTheNext() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        fake.failNext(
            Array(repeating: .lostAnswer(committed: false), count: 4), method: "PUT", at: Self.pointerKey(roamingID))

        let unresolved = await Self.problem { try await a.checkpoint("box") }
        #expect(unresolved == .writeUnresolved(store: "home", machine: "box"))
        #expect(a.record(roamingID)?.unresolved.count == 1 && a.library.openCheckpoints == 0)

        let saved = try await a.checkpoint("box")

        #expect(saved.sequence == 3 && a.record(roamingID)?.unresolved == [])
        #expect(try Self.pointer(fake, roamingID).sequence == 3)
    }

    // A refusal after an attempt whose answer was lost leaves the write unresolved, since the store may have taken it:
    // a start the store can't be asked about waits (ADR-0260 points 6 and 12).
    @Test func aParkRefusedAfterALostAnswerStaysUnresolved() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        let key = Self.pointerKey(roamingID)
        // The park's last checkpoint lands; its own write is the second.
        fake.before("PUT", at: key) {
            fake.before("PUT", at: key) {
                fake.failNext([.lostAnswer(committed: true), .status(403)], method: "PUT", at: key)
            }
        }

        let refused = await Self.problem { try await a.park("box") }

        guard case .storeRefused(_, 403, _, _) = refused else {
            Issue.record("\(String(describing: refused))")
            return
        }

        #expect(a.record(roamingID)?.unresolved.first?.kind == .park)
        fake.failNext(Array(repeating: .status(503), count: 4), method: "GET", at: key)
        let configuration = try #require(a.library.machine(id)?.configuration)
        let start = await Self.problem { try await a.roaming.allowStart(configuration) }
        #expect(start == .writeUnresolved(store: "home", machine: "box"))
    }

    @Test func aDeletedPointerIsStoreDamagedAndEnableMakesItAgainAboveTheHighest() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.checkpoint("box")
        fake.before("PUT", at: Self.pointerKey(roamingID)) { fake.delete(at: Self.pointerKey(roamingID)) }

        let damaged = await Self.problem { try await a.checkpoint("box") }

        guard case .storeDamaged = damaged else {
            Issue.record("\(String(describing: damaged))")
            return
        }
        let again = try await a.enable("box")
        #expect(again.place == .thisMac && again.sequence == 3)
    }

    // A copy of the bundle that a restore brought to another Mac stays parked (ADR-0260 point 6).
    @Test func aCopyOfTheBundleDoesntMakeALostPointerAgain() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        b.library.add(try #require(a.library.machine(id)))
        fake.delete(at: Self.pointerKey(roamingID))

        let refused = await Self.problem { try await b.enable("box") }

        #expect(refused == .parked(machine: "box"))
        #expect(fake.object(at: Self.pointerKey(roamingID)) == nil)
    }

    @Test func anEnableThatStoppedIsDisabledOnItsMac() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1, 2])
        let enabling = Task {
            try await a.roaming.roaming(.enable(machine: "box", store: "home")) { progress in
                if (progress.fraction ?? 0) > 0 {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        _ = await enabling.result
        let roamingID = try #require(a.library.machine(id)?.configuration.roaming?.roamingID)
        #expect(a.library.machine(id)?.configuration.roaming?.mac == nil)
        #expect(fake.object(at: Self.pointerKey(roamingID)) == nil)

        let disabled = try await a.machine(.disable(machine: "box"))

        #expect(disabled.place == .missing)
        #expect(a.library.machine(id)?.configuration.roaming == nil)
        #expect(fake.keys.filter { $0.contains(roamingID) }.isEmpty)
    }

    // MARK: - Rollback

    // A pointer serialized again is the one this Mac kept: no rollback, and the checkpoint goes on (ADR-0260 point 6).
    @Test func aPointerSerializedAgainIsThePointerThisMacKept() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        let key = Self.pointerKey(roamingID)
        fake.put(try RoamingTests.reserialized(#require(fake.object(at: key))), at: key)

        let saved = try await a.checkpoint("box")

        #expect(saved.sequence == 2 && a.securityEvents.isEmpty)
    }

    @Test func theMachinesMacAnswersARolledBackPointerAndHeadsItsObjects() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        let first = try #require(fake.object(at: Self.pointerKey(roamingID)))
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([2]) }
        _ = try await a.checkpoint("box")
        await a.roaming.historiesEnded()
        fake.put(first, at: Self.pointerKey(roamingID))
        let gone = try Self.chunkKey(a, id, fill: 2)
        fake.delete(at: gone)

        let saved = try await a.checkpoint("box")

        #expect(saved.sequence == 4)
        #expect(a.securityEvents == [.pointerRollback, .rollbackAnswered])
        #expect(fake.object(at: gone) != nil)
        let statuses = try await a.status()
        #expect(statuses.map(\.place) == [.thisMac] && statuses.first?.problem == nil)
    }

    // A copy that read the pointer another Mac forced is a fork: its own older pointer put back takes nothing from the
    // machine's Mac (ADR-0260 point 6).
    @Test func aForkDoesntAnswerARollbackToItsOwnOlderPointer() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        let own = try #require(fake.object(at: Self.pointerKey(roamingID)))
        _ = try await b.moveHere(roamingID, force: RoamingPointer.Force(mac: try a.me, sequence: 1))
        let movedAway = RoamingProblem.movedAway(store: "home", machine: "box", to: "Air")
        #expect(await Self.problem { try await a.checkpoint("box") } == movedAway)
        fake.put(own, at: Self.pointerKey(roamingID))

        let refused = await Self.problem { try await a.checkpoint("box") }

        #expect(refused == movedAway)
        #expect(try Self.pointer(fake, roamingID).sequence == 1, "left for the machine's Mac to answer")
        #expect(try await a.status().map(\.place) == [.fork])
    }

    @Test func aMoveRefusesAPointerPutBackBelowACheckpoint() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.park("box")
        let parked = try #require(fake.object(at: Self.pointerKey(roamingID)))
        _ = try await b.moveHere(roamingID)
        _ = try await b.checkpoint("box")
        _ = try await b.park("box")
        fake.put(parked, at: Self.pointerKey(roamingID))

        let refused = await Self.problem { try await a.moveHere(roamingID) }

        guard case .rollbackRefused(_, "box", let held, 3) = refused else {
            Issue.record("\(String(describing: refused))")
            return
        }
        #expect([5, 6].contains(held))
        #expect(a.securityEvents == [.pointerRollback])
    }

    // MARK: - Park

    @Test func aParkInterruptedAtItsCheckpointGoesOn() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([2]) }
        fake.failNext(Array(repeating: .status(503), count: 4), method: "PUT", at: try Self.chunkKey(a, id, fill: 2))

        let stopped = await Self.problem { try await a.park("box") }
        guard case .storeUnavailable = stopped else {
            Issue.record("\(String(describing: stopped))")
            return
        }
        let aMac = try a.me
        #expect(try Self.pointer(fake, roamingID).mac == aMac)
        #expect(a.library.openCheckpoints == 0)

        let parked = try await a.park("box")

        #expect(parked.place == .parked && a.library.machine(id)?.keys == nil)
    }

    @Test func aParkWhosePointerAnswerWasLostEndsAtTheNextAttempt() async throws {
        let a = Mac("Studio")
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        let key = Self.pointerKey(roamingID)
        // The park's checkpoint writes the pointer first; the park's own write lands and its answers are lost.
        fake.before("PUT", at: key) {
            fake.before("PUT", at: key) {
                fake.failNext(
                    [.lostAnswer(committed: true)] + Array(repeating: .lostAnswer(committed: false), count: 3),
                    method: "PUT", at: key)
            }
        }

        let unresolved = await Self.problem { try await a.park("box") }
        #expect(unresolved == .writeUnresolved(store: "home", machine: "box"))
        #expect(try Self.pointer(fake, roamingID).mac == nil)
        #expect(a.library.machine(id)?.keys != nil)

        let parked = try await a.park("box")

        #expect(parked.place == .parked && parked.sequence == 3 && a.library.machine(id)?.keys == nil)
    }

    @Test func aRunningMachineIsntParked() async throws {
        let a = Mac("Studio")
        _ = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1])
        _ = try await a.enable("box")
        a.library.change(id) { $0.isRunning = true }

        await #expect(throws: ServiceError.self) { try await a.park("box") }
    }

    // MARK: - Epochs

    // The roster that removes a Mac records its pointer, which a forced move then takes from it (ADR-0260 point 7).
    @Test func aForcedMoveTakesTheMachineFromARemovedMac() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        _ = Self.linux("box", on: b, chunks: [1])
        let roamingID = try await b.enable("box").roamingID
        await b.roaming.historiesEnded()
        let written = try #require(fake.object(at: Self.pointerKey(roamingID)))
        let bMac = try b.me

        let change = try await a.remove(b)

        let removal = try Roster(json: #require(fake.object(at: RoamingTests.key("rosters/\(change.roster).json"))))
        let machine = try #require(removal.removed?.machines.first { $0.roamingID == roamingID })
        #expect(machine.pointer == .init(sequence: 1, sha256: try SignedRoamingPointer(json: written).sha256))
        #expect(try machine.manifest == Self.pointer(fake, roamingID).manifest)
        #expect(machine.keyProtectors.count == 1)
        let moved = try await a.moveHere(roamingID, force: RoamingPointer.Force(mac: bMac, sequence: 1))
        #expect(moved.place == .thisMac && moved.sequence == 2)
    }

    @Test func aCheckpointAfterARemovalStartsANewEpoch() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        _ = try await a.remove(b)

        _ = try await a.checkpoint("box")

        #expect(fake.object(at: RoamingTests.key(RoamingObjectKey.keyProtector(roamingID, epoch: 2))) != nil)
        #expect(a.library.machine(id)?.keys?.epochs.keys.sorted() == [1, 2])
        #expect(a.library.machine(id)?.index?.epoch == 2)
        let recovery = try RoamingTests.chain(fake).newest.recovery.recipient().kid
        #expect(a.library.machine(id)?.recipients == [try a.device.recipient.kid, recovery])
    }

    // Something at the next epoch's key protector that doesn't verify is replaced, with If-Match (ADR-0260 point 14).
    @Test func aKeyProtectorThatDoesntVerifyGivesWayToTheNextEpochs() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        _ = try await a.remove(b)
        let next = RoamingTests.key(RoamingObjectKey.keyProtector(roamingID, epoch: 2))
        fake.put(Data("{}".utf8), at: next)

        let saved = try await a.checkpoint("box")

        #expect(saved.sequence == 2 && a.library.machine(id)?.index?.epoch == 2)
        let protector = try RoamingKeyProtector(json: #require(fake.object(at: next)))
        #expect(protector.signer == (try a.me))
        let puts = fake.requests.filter { $0.method == "PUT" && $0.path.hasSuffix("/keys/2.json") }
        #expect(puts.last?.headers["if-match"] != nil)
    }

    // A roster that doesn't verify, or a newest one gone, leaves machines to go on under the chain this Mac verified
    // (ADR-0260 point 7).
    @Test func aMachineGoesOnPastARosterThatDoesntVerifyOrWent() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1])
        _ = try await a.enable("box")
        await a.roaming.historiesEnded()
        let newest = try RoamingTests.chain(fake).newest
        let forged = try Roster.sign(
            Roster.Content(
                store: newest.store, number: 3, previous: newest.sha256,
                recovery: RecoveryRecipient(try #require(RecoveryKey(RecoveryKey.makeSecret()))), macs: [], names: [:]),
            by: [P256.Signing.PrivateKey()])
        fake.put(forged.bytes, at: RoamingTests.key("rosters/3.json"))
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([2]) }

        #expect(try await a.checkpoint("box").sequence == 2)

        for number in [3, 2] {
            fake.delete(at: RoamingTests.key("rosters/\(number).json"))
        }
        await a.roaming.historiesEnded()
        #expect(try await a.park("box").sequence == 4)
        #expect(a.securityEvents == [.rosterUnverified, .rosterRollback])
    }

    // Once out of the roster a Mac can't park: it removes itself only with nothing here (ADR-0260 point 7).
    @Test func aMacWithAMachineHereDoesntRemoveItself() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        _ = try await Self.store(a, b)
        Self.linux("box", on: a, chunks: [1])
        _ = try await a.enable("box")

        await #expect(throws: ServiceError.invalidInput("Park box before removing this Mac from home.")) {
            try await a.remove(a)
        }
        _ = try await a.park("box")
        #expect(try await a.remove(a).roster == 3)
    }

    // A parked copy's snapshots are sealed with the epoch they were taken in, which history keeps (ADR-0260 point 10).
    @Test func historyKeepsTheKeyOfAnEpochNoKeptCheckpointUses() async throws {
        let a = Mac("Studio", keptCheckpoints: 2)
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        _ = try await a.remove(b)
        for fill: UInt8 in [2, 3, 4] {
            await a.roaming.historiesEnded()
            a.library.change(id) { $0.disks["disk.img"] = Self.disk([fill]) }
            _ = try await a.checkpoint("box")
        }
        await a.roaming.historiesEnded()

        #expect(Self.objects(fake, "manifests").count == 2)
        #expect(fake.object(at: RoamingTests.key(RoamingObjectKey.keyProtector(roamingID, epoch: 1))) != nil)
    }

    // MARK: - History

    @Test func historyKeepsTheNewestCheckpointsAndWhatTheyName() async throws {
        let a = Mac("Studio", keptCheckpoints: 2)
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1, 5])
        let roamingID = try await a.enable("box").roamingID
        for fill: UInt8 in [2, 3, 4] {
            await a.roaming.historiesEnded()
            a.library.change(id) { $0.disks["disk.img"] = Self.disk([fill, 5]) }
            _ = try await a.checkpoint("box")
        }
        await a.roaming.historiesEnded()

        #expect(Self.objects(fake, "manifests").count == 2)
        #expect(Self.objects(fake, "chunks").count == 3)
        #expect(Self.objects(fake, "files").count == 4)
        #expect(Self.objects(fake, "keys").count == 1)
        #expect(try Self.pointer(fake, roamingID).sequence == 4)
    }

    @Test func historyStopsOnceThePointerIsntThisMacsLastWrite() async throws {
        let a = Mac("Studio", keptCheckpoints: 2)
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([2]) }
        _ = try await a.checkpoint("box")
        await a.roaming.historiesEnded()
        let second = try Self.pointer(fake, roamingID)
        let secondBytes = try #require(fake.object(at: Self.pointerKey(roamingID)))
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([3]) }
        // The history job reads the manifest before the newest, then the pointer, which another write replaced.
        fake.before("GET", at: RoamingTests.key(RoamingObjectKey.manifest(roamingID, second.manifest))) {
            fake.put(secondBytes, at: Self.pointerKey(roamingID))
        }
        let before = fake.requests.count

        _ = try await a.checkpoint("box")
        await a.roaming.historiesEnded()

        #expect(fake.requests.dropFirst(before).filter { $0.method == "DELETE" }.isEmpty)
        #expect(Self.objects(fake, "manifests").count == 3)
    }

    @Test func aMacThatSleptPastItsWindowReadsThePointerAgainAndStops() async throws {
        let a = Mac("Studio", keptCheckpoints: 1)
        let fake = try await Self.store(a)
        let id = Self.linux("box", on: a, chunks: [1, 2, 3])
        let roamingID = try await a.enable("box").roamingID
        await a.roaming.historiesEnded()
        let firstBytes = try #require(fake.object(at: Self.pointerKey(roamingID)))
        let doomed = try #require(Self.objects(fake, "manifests").first)
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([4, 5, 6]) }
        // The first DELETE is answered, then the Mac sleeps past its window while another pointer lands.
        fake.before("DELETE", at: doomed) {
            a.clock.advance(by: .seconds(61))
            fake.put(firstBytes, at: Self.pointerKey(roamingID))
        }
        let before = fake.requests.count

        _ = try await a.checkpoint("box")
        await a.roaming.historiesEnded()

        #expect(fake.requests.dropFirst(before).filter { $0.method == "DELETE" }.count == 1)
        #expect(fake.object(at: doomed) == nil)
        #expect(Self.objects(fake, "chunks").count == 6)
    }

    @Test func aForcedMoveHeadsWhatItFoundExistingOnceTheOtherMacsHistoryCanNoLongerDelete() async throws {
        let a = Mac("Studio")
        let b = Mac("Air")
        let fake = try await Self.store(a, b)
        let id = Self.linux("box", on: a, chunks: [1])
        let roamingID = try await a.enable("box").roamingID
        let one = try Self.chunkKey(a, id, fill: 1)
        a.library.change(id) { $0.disks["disk.img"] = Self.disk([2]) }
        _ = try await a.checkpoint("box")
        await a.roaming.historiesEnded()
        _ = try await b.moveHere(roamingID, force: RoamingPointer.Force(mac: try a.me, sequence: 2))
        b.library.change(id) { $0.disks["disk.img"] = Self.disk([1]) }

        let checkpoint = Task { try await b.checkpoint("box") }
        let sleeping = await b.clock.untilSleepers(1)
        #expect(sleeping)
        // The Mac that lost the machine deletes what its history found unnamed, after the forced move.
        fake.delete(at: one)
        b.clock.advance(by: .seconds(120))
        let saved = try await checkpoint.value

        #expect(saved.sequence == 4)
        #expect(fake.object(at: one) != nil)
    }

    // The key of a chunk of `fill` bytes under the newest epoch of the machine's local keys.
    static func chunkKey(_ mac: Mac, _ id: VirtualMachineID, fill: UInt8) throws -> String {
        let roamingID = try #require(mac.library.machine(id)?.configuration.roaming?.roamingID)
        return RoamingTests.key(RoamingObjectKey.chunk(roamingID, try chunkID(mac, id, fill: fill)))
    }

    static func chunkID(_ mac: Mac, _ id: VirtualMachineID, fill: UInt8) throws -> ChunkID {
        let keys = try #require(mac.library.machine(id)?.keys)
        let newest = try #require(keys.epochs[keys.epochs.keys.max() ?? 1])
        return try #require(MachineKey(newest)).chunkID(of: Data(repeating: fill, count: chunk))
    }
}

extension RoamingTests.Mac {
    var me: String {
        get throws { try device.deviceID.hexText }
    }

    func machine(_ request: RoamingRequest) async throws -> RoamingMachineStatus {
        let reply = try await roaming.roaming(request)
        guard case .machine(let status) = reply else { throw RoamingTests.Unexpected(reply) }
        return status
    }

    func enable(_ machine: String) async throws -> RoamingMachineStatus {
        try await self.machine(.enable(machine: machine, store: "home"))
    }

    func checkpoint(_ machine: String) async throws -> RoamingMachineStatus {
        try await self.machine(.checkpoint(machine: machine))
    }

    func park(_ machine: String) async throws -> RoamingMachineStatus {
        try await self.machine(.park(machine: machine))
    }

    func moveHere(_ machine: String, force: RoamingPointer.Force? = nil) async throws -> RoamingMachineStatus {
        try await self.machine(.moveHere(machine: machine, name: nil, volume: nil, force: force))
    }

    func prefetch(_ machine: String) async throws -> RoamingMachineStatus {
        try await self.machine(.prefetch(machine: machine))
    }

    func status() async throws -> [RoamingMachineStatus] {
        let reply = try await roaming.roaming(.status(machine: nil))
        guard case .machines(let statuses) = reply else { throw RoamingTests.Unexpected(reply) }
        return statuses
    }

    func record(_ roamingID: String) -> RoamingMachineState? {
        records.all.flatMap(\.machines).first { $0.roamingID == roamingID }
    }
}
