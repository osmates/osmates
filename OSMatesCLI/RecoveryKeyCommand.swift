import ArgumentParser
import Foundation
import OSMatesDomain
import OSMatesXPC

// This Mac's own recovery key, of which osmatesd keeps only the public halves (ADR-0260 point 15).
struct RecoveryKeyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "recovery-key",
        abstract: "Make the recovery key that lets another Mac start this Mac's Windows machines.",
        discussion: """
            A Windows machine's TPM keeps its state sealed with a key of the machine's own, which only this Mac and \
            the recovery key open. A machine copied or restored to another Mac starts there once \
            `osmates vm authorize <machine> --recovery-key` is given the key.
            """,
        subcommands: [Create.self, Use.self]
    )

    struct Use: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Seal this Mac's machines that don't roam to a store's recovery key.",
            discussion: """
                For a Mac with no recovery key of its own. The store's newest roster names the key, and every key \
                protector of this Mac's machines that don't roam is sealed again to it. A key that another Mac of \
                the store chose waits for this command, which `osmates status` offers; one you gave this Mac, to \
                make or join the store, it takes by itself.
                """)

        @Option(help: "The store whose recovery key to use.")
        var store: String

        func run() async throws {
            let reply = try await makeService().roaming(.useRecoveryKey(store: store))
            guard case .rosterChanged(let change) = reply else { throw RoamCommand.unexpected(reply) }
            print(
                "This Mac's machines that don't roam use the recovery key that \(change.store)'s roster "
                    + "\(change.roster) names." + RoamCommand.resealed(change.resealing))
        }
    }

    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make this Mac's recovery key and show it once.",
            discussion: """
                Write the key down and keep it off this Mac, where you keep passwords: OSMates keeps no copy of it. \
                Every machine's key protector on this Mac is sealed again to it, and the next machines are sealed \
                to it as they are made.

                A new key replaces the one this Mac had, which then opens no key protector sealed again here. \
                --replace says you mean that.

                With --store, the key is the store's instead: a roster that this Mac and the new key sign names it, \
                and every key protector of the store is sealed again to it. A store always has a key, so --store \
                takes --replace.
                """)

        @Flag(help: "Replace the recovery key this Mac has.")
        var replace = false

        @Option(help: "Replace a store's recovery key instead of this Mac's.")
        var store: String?

        func validate() throws {
            if store != nil, !replace {
                throw ValidationError("A store has a recovery key already. A new one replaces it: add --replace.")
            }
        }

        func run() async throws {
            let service = makeService()
            if let store {
                try await replaceStoreKey(store, service: service)
                return
            }
            if !replace {
                switch try await service.status().recoveryKey?.made {
                case false?: break
                case true?:
                    throw ValidationError(
                        "This Mac has a recovery key. A new one replaces it: run `osmates recovery-key create --replace`."
                    )
                case nil:
                    throw ValidationError(
                        "osmatesd can't tell whether this Mac has a recovery key, as when its keychain is locked. A "
                            + "new one replaces any it has: run `osmates recovery-key create --replace`.")
                }
            }
            let secret = RecoveryKey.makeSecret()
            guard let key = RecoveryKey(secret) else { throw ValidationError("The recovery key could not be made.") }
            // Shown before osmatesd keeps it, so that no key is kept that the person never saw.
            print(
                """
                This Mac's recovery key:

                    \(RecoveryKey.text(of: secret))

                OSMates shows it this once. Keep it off this Mac, where you keep passwords.
                """)
            let resealing: RecoveryKeyResealing
            do {
                resealing = try await service.createRecoveryKey(RecoveryRecipient(key))
            } catch {
                printError(
                    "osmatesd may have kept this key and sealed some machines to it. Keep it until "
                        + "`osmates recovery-key create --replace` makes another.")
                throw error
            }
            print("Key protectors sealed again to it: \(resealing.resealed).")
            if !resealing.notResealed.isEmpty {
                printError(
                    "The key protector of \(resealing.notResealed.joined(separator: ", ")) keeps the recovery key it "
                        + "had: this Mac couldn't open or write it.")
            }
        }

        private func replaceStoreKey(_ store: String, service: XPCVirtualMachineService) async throws {
            let secret = RecoveryKey.makeSecret()
            print(
                """
                \(store)'s new recovery key:

                    \(RecoveryKey.text(of: secret))

                OSMates shows it this once. Keep it off your Macs, where you keep passwords.
                """)
            let reply: RoamingReply
            do {
                reply = try await service.roaming(.replaceRecoveryKey(store: store, recoveryKey: secret))
            } catch {
                printError("The store's roster may name this key. Keep it, and the old one, until you know.")
                throw error
            }
            guard case .rosterChanged(let change) = reply else { throw RoamCommand.unexpected(reply) }
            print(
                "\(change.store)'s roster \(change.roster) names the new key." + RoamCommand.resealed(change.resealing))
        }
    }
}
