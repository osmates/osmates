import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesXPC

// The person's stores and the Macs that share them (ADR-0260 point 22).
struct RoamCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "roam",
        abstract: "Keep machines in an S3-compatible store that several of your Macs share.",
        subcommands: [
            StoreCommand.self, DevicesCommand.self, Join.self, Enable.self, Checkpoint.self, Park.self, Prefetch.self,
            MoveHere.self, Status.self, Disable.self, CheckpointAtShutdown.self,
        ]
    )

    struct StoreCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "store", abstract: "Add, test and remove this Mac's stores, and replace its access keys.",
            subcommands: [Add.self, Test.self, Credential.self, Remove.self])
    }
}

extension RoamCommand.StoreCommand {
    struct Add: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a store, and make it when its prefix holds none.",
            discussion: """
                The secret access key is read from standard input, or typed at the terminal without echo. The store \
                is tested first: it must refuse a second create of one object and must not be public.

                A new store needs a recovery key, which signs its first roster and opens every key protector in it. \
                OSMates makes one and shows it once, or takes the one --recovery-key reads. A store that is there \
                already is added for `osmates roam join`, which --recovery-key runs at once.
                """)

        @Argument(help: "The store's name on this Mac.")
        var name: String

        @Option(help: "The provider's S3 endpoint, as https://s3.eu-west-3.amazonaws.com.")
        var endpoint: String

        @Option(help: "The bucket's region.")
        var region: String

        @Option(help: "The bucket.")
        var bucket: String

        @Option(help: "The folder in the bucket that holds the store.")
        var prefix = ""

        @Flag(help: "Put the bucket in the path, as the provider's docs ask.")
        var pathStyle = false

        @Option(help: "This Mac's access key ID.")
        var accessKeyID: String

        @Flag(help: "Type a recovery key you have, after the secret, at the terminal.")
        var recoveryKey = false

        func validate() throws {
            guard RoamingStoreName.isValid(name) else {
                throw ValidationError(
                    "A store's name is 1 to \(RoamingStoreName.longest) letters, digits, -, _ and ., not starting with "
                        + "- or .")
            }
            guard let url = URL(string: endpoint), url.scheme != nil, url.host() != nil else {
                throw ValidationError("--endpoint is a URL, as https://s3.eu-west-3.amazonaws.com.")
            }
            if recoveryKey, isatty(STDIN_FILENO) == 0 {
                throw ValidationError("--recovery-key is typed at a terminal: standard input carries the secret.")
            }
        }

        func run() async throws {
            guard let url = URL(string: endpoint) else { throw ValidationError("--endpoint is not a URL.") }
            let location: RoamingStoreLocation
            do {
                location = try RoamingStoreLocation(
                    endpoint: url, region: region, bucket: bucket, prefix: prefix, pathStyle: pathStyle)
            } catch {
                throw ValidationError(
                    "--prefix takes letters, digits, -, _, . and / between names, at most "
                        + "\(RoamingStoreLocation.longestPrefix) bytes.")
            }
            let addition = RoamingStoreAddition(name: name, location: location, accessKeyID: accessKeyID)
            var typed = try SecretInput.read(prompt: "Secret access key: ")
            defer { typed.resetBytes(in: typed.indices) }
            let secret = String(decoding: typed, as: UTF8.self)
            let key = try recoveryKey ? RoamCommand.readRecoveryKey() : nil
            let service = makeService()
            switch try await service.roaming(.addStore(addition, secret: secret, recoveryKey: key)) {
            case .storeAdded(.created(let store)):
                print(RoamCommand.created(store))
            case .storeAdded(.existing(let store)):
                print("\(store.name) is there already, with the fingerprint \(store.fingerprint?.short ?? "?").")
                if let key {
                    try await RoamCommand.join(store.name, recoveryKey: key, service: service)
                } else {
                    print("Ask to join it with `osmates roam join \(store.name)`.")
                }
            case .storeAdded(.needsRecoveryKey):
                let made = RecoveryKey.makeSecret()
                // Shown before osmatesd uses it, so that no store is made with a key the person never saw.
                print(
                    """
                    The store's recovery key:

                        \(RecoveryKey.text(of: made))

                    OSMates shows it this once. Keep it off your Macs, where you keep passwords: it lets a Mac \
                    join the store with no other Mac, and opens every machine in it.
                    """)
                let reply: RoamingReply
                do {
                    reply = try await service.roaming(.addStore(addition, secret: secret, recoveryKey: made))
                } catch {
                    printError("The store may have been made with this key. Keep it until you know.")
                    throw error
                }
                switch reply {
                case .storeAdded(.created(let store)):
                    print(RoamCommand.created(store))
                case .storeAdded(.existing(let store)):
                    print(
                        "Another Mac made \(store.name) meanwhile, with a recovery key of its own: this one opens "
                            + "nothing. Ask to join it with `osmates roam join \(store.name)`.")
                default:
                    throw RoamCommand.unexpected(reply)
                }
            case let reply:
                throw RoamCommand.unexpected(reply)
            }
        }
    }

    struct Test: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Test that a store refuses a second create of one object, and isn't public.")

        @Argument(help: "The store.")
        var name: String

        func run() async throws {
            let reply = try await makeService().roaming(.testStore(name))
            guard case .store(let store) = reply else { throw RoamCommand.unexpected(reply) }
            print("\(store.name) passed: \(RoamCommand.describe(store.tier)).")
        }
    }

    struct Credential: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Replace this Mac's access key to a store.",
            discussion: """
                The secret access key is read from standard input, or typed at the terminal without echo. The new key \
                must pass the store's test and open the store this Mac has. Delete the old one at the provider.
                """)

        @Argument(help: "The store.")
        var name: String

        @Option(help: "This Mac's new access key ID.")
        var accessKeyID: String

        func run() async throws {
            var typed = try SecretInput.read(prompt: "Secret access key: ")
            defer { typed.resetBytes(in: typed.indices) }
            let request = RoamingRequest.replaceCredential(
                store: name, accessKeyID: accessKeyID, secret: String(decoding: typed, as: UTF8.self))
            let reply = try await makeService().roaming(request)
            guard case .store(let store) = reply else { throw RoamCommand.unexpected(reply) }
            print("\(store.name) takes the new access key: \(RoamCommand.describe(store.tier)).")
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Forget a store and this Mac's access key to it.",
            discussion: """
                The store and its objects stay at the provider, and this Mac stays in its roster until a Mac of the \
                store runs `osmates roam devices remove`. A machine that roams through it from this Mac is parked or \
                disabled first, or with `osmates roam disable --local` when the store is out of reach.
                """)

        @Argument(help: "The store.")
        var name: String

        func run() async throws {
            _ = try await makeService().roaming(.removeStore(name))
            print("This Mac forgot \(name).")
        }
    }
}

extension RoamCommand {
    struct Join: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Ask to join a store, or join it with its recovery key.",
            discussion: """
                Without --recovery-key, this Mac leaves its request in the store, and a Mac of the store approves it \
                with `osmates roam devices approve` once both show the same fingerprints. The recovery key, read from \
                standard input or typed at the terminal, joins at once.

                After a roster was replaced, only --recovery-key joins again: it takes the store's rosters when their \
                newest names the key and they let back in no Mac that this Mac removed, by its device ID or its keys.
                """)

        @Argument(help: "The store, as `osmates roam store add` named it.")
        var store: String

        @Flag(help: "Join with the store's recovery key.")
        var recoveryKey = false

        func run() async throws {
            let service = makeService()
            if recoveryKey {
                try await RoamCommand.join(store, recoveryKey: RoamCommand.readRecoveryKey(), service: service)
                return
            }
            let reply = try await service.roaming(.join(store: store, recoveryKey: nil))
            switch reply {
            case .join(.requested(let store, let thisMac, let fingerprint)):
                print(
                    """
                    This Mac asked to join \(store). On a Mac of the store, run:

                        osmates roam devices approve \(thisMac.device)

                    and approve only if it shows this Mac \(thisMac.fingerprint.short) and the store \
                    \(fingerprint.short).
                    """)
            case .join(.joined(let change)):
                print(RoamCommand.joined(change))
            default:
                throw RoamCommand.unexpected(reply)
            }
        }
    }

    static func join(_ store: String, recoveryKey: Data, service: XPCVirtualMachineService) async throws {
        let reply = try await service.roaming(.join(store: store, recoveryKey: recoveryKey))
        guard case .join(.joined(let change)) = reply else { throw unexpected(reply) }
        print(joined(change))
    }

    static func readRecoveryKey() throws -> Data {
        var typed = try SecretInput.read(prompt: "Recovery key: ")
        defer { typed.resetBytes(in: typed.indices) }
        guard let secret = RecoveryKey.secret(fromText: String(decoding: typed, as: UTF8.self)) else {
            throw ValidationError(
                "That is not a recovery key: it is 56 letters and digits in groups of four, as OSMates showed it.")
        }
        return secret
    }

    static func created(_ store: RoamingStoreSummary) -> String {
        """
        Made \(store.name), \(describe(store.tier)), with this Mac in its roster.
        Its fingerprint: \(store.fingerprint?.short ?? "?"). Another Mac checks it before it joins.
        """
    }

    static func joined(_ change: RoamingRosterChange) -> String {
        "This Mac joined \(change.store) in roster \(change.roster)." + resealed(change.resealing)
    }

    static func resealed(_ resealing: RecoveryKeyResealing) -> String {
        var text = resealing.resealed == 0 ? "" : " Key protectors sealed again: \(resealing.resealed)."
        if !resealing.notResealed.isEmpty {
            text +=
                " Not sealed again, as this Mac couldn't open or write them: "
                + resealing.notResealed.joined(separator: ", ") + "."
        }
        return text
    }

    // A provider that doesn't document conditional writes has the probe alone for them (ADR-0260 point 4).
    static func describe(_ tier: RoamingTier) -> String {
        switch (tier.kind, tier.provider) {
        case (.documented, let provider?): "\(provider.title), which documents conditional writes"
        case (_, let provider?): "\(provider.title), which doesn't document conditional writes"
        case (_, nil): "a store whose provider doesn't document conditional writes"
        }
    }

    static func unexpected(_ reply: RoamingReply) -> ServiceError {
        .invalidInput("osmatesd answered a roaming request with \(reply).")
    }
}

extension RoamCommand {
    struct DevicesCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "devices",
            abstract: "List each store's Macs and the requests to join it.",
            discussion: """
                Each Mac shows its device ID and a fingerprint of its keys. The store's fingerprint is that of its \
                first roster, the same on every Mac of the store.
                """,
            subcommands: [List.self, Approve.self, Remove.self], defaultSubcommand: List.self)
    }
}

extension RoamCommand.DevicesCommand {
    struct List: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(abstract: "List each store's Macs and the requests to join it.")

        @Option(help: "Only this store.")
        var store: String?

        @OptionGroup var output: OutputOptions<[RoamingDevices]>

        func run() async throws {
            let reply = try await makeService().roaming(.devices(store: store))
            guard case .devices(let stores) = reply else { throw RoamCommand.unexpected(reply) }
            if output.json {
                try output.printJSON(stores)
                return
            }
            print(stores.map(Self.describe).joined(separator: "\n\n"))
        }

        static func describe(_ devices: RoamingDevices) -> String {
            var lines = ["\(devices.store): fingerprint \(devices.fingerprint.short), roster \(devices.roster)"]
            if let problem = devices.problem {
                lines.append("  " + problem.description)
            }
            func line(_ mac: RoamingDevice) -> String {
                let name = mac.name ?? "(name sealed to the store's Macs)"
                let this = mac.device == devices.thisMac ? ", this Mac" : ""
                return "    \(mac.device)  \(mac.fingerprint.short)  \(name)\(this)"
            }
            lines.append("  Macs:")
            lines += devices.macs.map(line)
            if !devices.requests.isEmpty {
                lines.append("  Asking to join:")
                lines += devices.requests.map(line)
            }
            return lines.joined(separator: "\n")
        }
    }

    struct Approve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add a Mac that asked to join to the store's roster.",
            discussion: """
                It shows the Mac's name and fingerprint and the store's, which the Mac that asked shows too, and asks \
                first. With --fingerprint it asks nothing. Either way the Mac is approved only while its request \
                shows the fingerprint confirmed.
                """)

        @Argument(help: "The Mac's device ID, as `osmates roam devices` lists it.")
        var device: String

        @Option(help: "The store, when this Mac has more than one.")
        var store: String?

        @Option(help: "The fingerprint the Mac that asked shows, its 16 digits at least, to approve without asking.")
        var fingerprint: String?

        func run() async throws {
            let service = makeService()
            let confirmed: String
            if let fingerprint {
                confirmed = fingerprint
            } else {
                let request = try await RoamCommand.find(device, in: store, service: service, requests: true)
                try RoamCommand.ask(
                    """
                    \(request.mac.name ?? "A Mac whose name this Mac can't open") asks to join \(request.store.store).
                      Its fingerprint:    \(request.mac.fingerprint.short)
                      The store's:        \(request.store.fingerprint.short)
                    Approve it only if the Mac that asked shows the same two. Approve?
                    """, otherwise: "--fingerprint")
                confirmed = request.mac.fingerprint.hex
            }
            let reply = try await service.roaming(.approve(device: device, store: store, fingerprint: confirmed))
            guard case .rosterChanged(let change) = reply else { throw RoamCommand.unexpected(reply) }
            print("Approved: \(change.store) is in roster \(change.roster)." + RoamCommand.resealed(change.resealing))
        }
    }

    struct Remove: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take a Mac out of the store's roster.",
            discussion: """
                Delete the Mac's access key at the provider first: the roster stops a removed Mac's signatures, but \
                not its requests to the store. This Mac removes itself with its own key, so its key goes after, and \
                then `osmates roam store remove`. Without --yes, it asks first.
                """)

        @Argument(help: "The Mac's device ID, as `osmates roam devices` lists it.")
        var device: String

        @Option(help: "The store, when this Mac has more than one.")
        var store: String?

        @Flag(help: "Do not ask first.")
        var yes = false

        func run() async throws {
            let service = makeService()
            if !yes {
                let found = try await RoamCommand.find(device, in: store, service: service, requests: false)
                let name = found.store.store
                // This Mac removes itself with a write of its own key, so that key goes after.
                try RoamCommand.ask(
                    found.mac.device == found.store.thisMac
                        ? """
                        This Mac leaves \(name) and changes nothing in it after, and its copies of the store's \
                        machines stay parked. Then delete its access key at the provider, and run \
                        `osmates roam store remove \(name)`. Remove this Mac?
                        """
                        : """
                        Delete the access key of \(found.mac.name ?? "that Mac") at the provider first: with it, a \
                        removed Mac still reads and deletes \(name)'s objects.
                        Did you delete it, and remove the Mac?
                        """)
            }
            let reply = try await service.roaming(.removeDevice(device: device, store: store))
            guard case .rosterChanged(let change) = reply else { throw RoamCommand.unexpected(reply) }
            print("Removed: \(change.store) is in roster \(change.roster).")
        }
    }
}

extension RoamCommand {
    static func find(_ device: String, in store: String?, service: XPCVirtualMachineService, requests: Bool)
        async throws -> (store: RoamingDevices, mac: RoamingDevice)
    {
        let reply = try await service.roaming(.devices(store: store))
        guard case .devices(let stores) = reply else { throw unexpected(reply) }
        for listed in stores {
            if let mac = (requests ? listed.requests : listed.macs).first(where: { $0.device == device }) {
                return (listed, mac)
            }
        }
        throw ValidationError(
            requests
                ? "No Mac with the ID \(device) asks to join. `osmates roam devices` lists the requests."
                : "No Mac with the ID \(device) is in the roster. `osmates roam devices` lists them.")
    }

    // On standard error, which leaves standard output to --json; a no fails the command.
    static func ask(_ question: String, otherwise flag: String = "--yes") throws {
        guard isatty(STDIN_FILENO) != 0 else { throw ValidationError("Pass \(flag) without a terminal to ask on.") }
        FileHandle.standardError.write(Data((question + " [y/N] ").utf8))
        guard readLine()?.lowercased().hasPrefix("y") == true else {
            printError("Nothing changed.")
            throw ExitCode.failure
        }
    }
}

// A machine's moves through its store, each a job of osmatesd (ADR-0260 points 8 to 11 and 22).
extension RoamCommand {
    struct Enable: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Send a machine's first checkpoint to a store, with this Mac as the machine's Mac.",
            discussion: """
                After it, the machine starts only on the Mac that has it, which a park and a move here change. A \
                machine whose pointer the store lost has it made again here, one above the newest sequence this Mac \
                kept. A stopped enable goes on from what the store has when you run it again.
                """)

        @Argument(help: "The machine.", completion: .names(.machines))
        var machine: String

        @Argument(help: "The store, as `osmates roam store add` named it.")
        var store: String

        @OptionGroup var output: OutputOptions<RoamingMachineStatus>

        func run() async throws {
            try await RoamCommand.runJob(.enable(machine: machine, store: store), output: output)
        }
    }

    struct Checkpoint: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Send what changed in a roaming machine since its last checkpoint.",
            discussion: """
                A running machine's disks are taken as a clone of it takes them. A stopped checkpoint goes on from \
                what the store has when you run it again.
                """)

        @Argument(help: "The machine.", completion: .names(.machines))
        var machine: String

        @OptionGroup var output: OutputOptions<RoamingMachineStatus>

        func run() async throws {
            try await RoamCommand.runJob(.checkpoint(machine: machine), output: output)
        }
    }

    struct Park: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Send a last checkpoint of a shut-down machine and leave it to any Mac of its store.",
            discussion: """
                The machine's TPM state and key protector leave this Mac; its disks stay, which a move back here \
                takes as its seed. Until then this Mac refuses to start, change or snapshot it.
                """)

        @Argument(help: "The machine.", completion: .names(.machines))
        var machine: String

        @OptionGroup var output: OutputOptions<RoamingMachineStatus>

        func run() async throws {
            try await RoamCommand.runJob(.park(machine: machine), output: output)
        }
    }

    struct Prefetch: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Fetch ahead what this Mac's copy of a machine lacks, also while another Mac has it.",
            discussion: """
                Only the store is read: the machine stays where it is. The chunks stay sealed in osmatesd's caches \
                until a move here takes them, and a newer checkpoint's prefetch replaces them. `osmates roam \
                move-here` prefetches too, before it takes the machine.
                """)

        @Argument(help: "The machine's roamingID, or its name here or in the store.")
        var machine: String

        @OptionGroup var output: OutputOptions<RoamingMachineStatus>

        func run() async throws {
            try await RoamCommand.runJob(.prefetch(machine: machine), output: output)
        }
    }

    struct MoveHere: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "move-here",
            abstract: "Move a parked machine to this Mac, or take it from a Mac that is away with --force.",
            discussion: """
                Only what this Mac's copy lacks comes from the store. A stopped move goes on when you run it again. \
                --force takes the machine from its Mac as of its last checkpoint: what that Mac did since is lost to \
                this copy, and a copy running there goes on until that Mac reads the pointer. Without --yes, it asks \
                first.
                """)

        @Argument(help: "The machine's roamingID, or its name here or in the store.")
        var machine: String

        @Argument(help: "The name of a machine this Mac's library doesn't have yet.")
        var name: String?

        @Option(help: "The volume of a machine this Mac's library doesn't have yet.")
        var volume: String?

        @Flag(help: "Take the machine from its Mac.")
        var force = false

        @Flag(help: "Do not ask first.")
        var yes = false

        @OptionGroup var output: OutputOptions<RoamingMachineStatus>

        func validate() throws {
            if let name {
                try MachineNameArguments.check(name: name, hostName: nil)
            }
        }

        func run() async throws {
            var forced: RoamingPointer.Force?
            if force {
                let reply = try await makeService().roaming(.status(machine: machine))
                guard case .machines(let found) = reply, let status = found.first else {
                    throw ValidationError("No store of this Mac holds a machine named \(machine).")
                }
                guard found.count == 1 else {
                    throw ValidationError("\(machine) names more than one machine: give its roamingID.")
                }
                guard let force = status.forced, let question = status.forcedQuestion(of: status.machine ?? machine)
                else {
                    if let problem = status.problem { throw CommandLineFailure.explained(problem) }
                    throw ValidationError("No other Mac has \(machine): move it here without --force.")
                }
                forced = force
                if !yes {
                    try RoamCommand.ask(question)
                }
            }
            try await RoamCommand.runJob(
                .moveHere(machine: machine, name: name, volume: volume, force: forced), output: output)
        }
    }

    struct Status: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List this Mac's roaming machines and the machines of its stores.")

        @Argument(help: "Only this machine, by name or roamingID.")
        var machine: String?

        @OptionGroup var output: OutputOptions<[RoamingMachineStatus]>

        func run() async throws {
            let reply = try await makeService().roaming(.status(machine: machine))
            guard case .machines(let machines) = reply else { throw RoamCommand.unexpected(reply) }
            if output.json {
                try output.printJSON(machines)
                return
            }
            guard !machines.isEmpty else {
                print("No machine roams through this Mac's stores.")
                return
            }
            for status in machines {
                print(status.line)
                if let problem = status.problem {
                    print("  " + problem.description)
                }
            }
        }
    }

    struct Disable: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take a machine out of its store; it stays on this Mac as a machine that doesn't roam.",
            discussion: """
                Run it on the machine's Mac. The machine's pointer and objects leave the store. With its pointer gone \
                it refuses, until `osmates roam enable` makes the pointer again.

                --local touches nothing in the store, for one this Mac can't reach or whose access key stopped \
                working. The store keeps the machine's checkpoints and pointer. Another Mac of the store can still \
                move it, by force, or plainly when a park of it here may have landed, and then two copies run: this \
                one, and that Mac's from the last checkpoint. Without --yes, it asks first.
                """)

        @Argument(help: "The machine.", completion: .names(.machines))
        var machine: String

        @Flag(help: "Stop roaming on this Mac alone, without the store.")
        var local = false

        @Flag(help: "Do not ask first.")
        var yes = false

        @OptionGroup var output: OutputOptions<RoamingMachineStatus>

        func validate() throws {
            if yes, !local {
                throw ValidationError("--yes goes with --local.")
            }
        }

        func run() async throws {
            if local, !yes {
                try RoamCommand.ask(
                    """
                    The store keeps \(machine)'s checkpoints and pointer. Another Mac of the store can still move \
                    \(machine), by force, or plainly when a park of it here may have landed, and then two copies run: \
                    this one, and that Mac's from the last checkpoint. Stop roaming \(machine) on this Mac alone?
                    """)
            }
            try await RoamCommand.runJob(.disable(machine: machine, local: local), output: output) { status in
                guard local else { return "\(machine) no longer roams." }
                return """
                    \(machine) no longer roams on this Mac. \(status.store) still holds its checkpoints and pointer, \
                    under machines/\(status.roamingID)/: delete them at the provider once no Mac needs them.
                    """
            }
        }
    }

    struct CheckpointAtShutdown: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "checkpoint-at-shutdown",
            abstract: "Turn the checkpoint at each shutdown of a roaming machine's guest on or off.",
            discussion: "It is on until you turn it off. A forced turn-off, a crash and a suspend take none.")

        enum Setting: String, ExpressibleByArgument, CaseIterable {
            case on, off
        }

        @Argument(help: "on or off.")
        var setting: Setting

        func run() async throws {
            _ = try await makeService().roaming(.setCheckpointAtShutdown(setting == .on))
            print("Checkpoint at shutdown: \(setting.rawValue).")
        }
    }

    static func runJob(
        _ request: RoamingRequest, output: OutputOptions<RoamingMachineStatus>,
        line: (RoamingMachineStatus) -> String = \.line
    ) async throws {
        let service = makeService()
        let interrupt = JobInterrupt(service)
        defer { interrupt.end() }
        let job = try await service.startJob(.roam(request))
        let status = try await follow(job, in: service, quiet: output.json, interrupt: interrupt)
        guard case .roamed(let result) = try result(of: status) else { return }
        if output.json {
            try output.printJSON(result)
            return
        }
        print(line(result))
    }
}
