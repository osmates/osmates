import Foundation
import OSMatesApplication
import OSMatesDomain

// The names the Tab key offers for an argument that takes one, from an osmatesd that runs already (ADR-0287).
public enum NameCompletion: Hashable, Sendable {
    case machines
    case templates
    case machinesAndTemplates
    // Of the machine the command line names first after this many subcommands.
    case snapshots(afterSubcommands: Int)

    public enum Shell: Sendable {
        case bash, zsh, fish
    }

    // Nothing on any failure: a message would land in the middle of the line the person types.
    public func candidates(
        completing index: Int, of words: [String], in shell: Shell?, from service: some VirtualMachineService,
        isServing: () -> Bool, within limit: Duration = .seconds(1)
    ) async -> [String] {
        // A message to an osmatesd that doesn't run would start it.
        guard isServing() else { return [] }
        let machine = machine(completing: index, of: words)
        let offered = try? await withDeadline(limit) { try await offers(of: machine, from: service) }
        return (offered ?? []).compactMap { $0.candidate(in: shell) }
    }

    private func offers(of machine: String?, from service: some VirtualMachineService) async throws -> [Offer] {
        switch self {
        case .machines: try await Self.hostNames(from: service) { !$0 }
        case .templates: try await Self.hostNames(from: service) { $0 }
        case .machinesAndTemplates: try await Self.hostNames(from: service) { _ in true }
        case .snapshots:
            if let machine {
                try await service.snapshots(of: machine, includingReclaimableBytes: false).map { snapshot in
                    Offer.isWord(snapshot.record.name)
                        ? Offer(word: snapshot.record.name)
                        : Offer(word: snapshot.id.uuidString, label: snapshot.record.name)
                }
            } else {
                []
            }
        }
    }

    private static func hostNames(
        from service: some VirtualMachineService, where isOffered: (_ isTemplate: Bool) -> Bool
    ) async throws -> [Offer] {
        try await service.library(includingSpace: false).machines
            .filter { isOffered($0.configuration?.isTemplate == true) }
            .map { Offer(word: $0.configuration?.hostName ?? $0.status.name) }
    }

    private func machine(completing index: Int, of words: [String]) -> String? {
        guard case .snapshots(let subcommands) = self else { return nil }
        return words.enumerated().dropFirst(1 + subcommands)
            .first { $0.offset != index && !$0.element.isEmpty && !$0.element.hasPrefix("-") }
            .map { Self.unquoted($0.element) }
    }

    // A word as the shell gives it, which still has its quotes and backslashes.
    static func unquoted(_ word: String) -> String {
        var (text, quote, isEscaped) = ("", Character?.none, false)
        for character in word {
            if isEscaped {
                text.append(character)
                isEscaped = false
            } else if character == "\\", quote != "'" {
                isEscaped = true
            } else if character == quote {
                quote = nil
            } else if quote == nil, character == "'" || character == "\"" {
                quote = character
            } else {
                text.append(character)
            }
        }
        return text
    }

    private struct Offer {
        var word: String
        var label: String?

        // bash's `compgen -W` runs a command substitution in a candidate, and an agent can name a snapshot.
        static func isWord(_ text: String) -> Bool {
            !text.isEmpty && !text.hasPrefix("-") && text.unicodeScalars.allSatisfy { isPlain($0, besides: "._-") }
        }

        private static func isPlain(_ scalar: Unicode.Scalar, besides others: String) -> Bool {
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9": true
            default: others.unicodeScalars.contains(scalar)
            }
        }

        func candidate(in shell: Shell?) -> String? {
            guard Self.isWord(word) else { return nil }
            var shown = String.UnicodeScalarView()
            shown.append(contentsOf: (label ?? "").unicodeScalars.filter { Self.isPlain($0, besides: " .,:_-()") })
            switch shell {
            case .zsh where !shown.isEmpty: return "\(word):\(String(shown))"
            case .fish where !shown.isEmpty: return "\(word)\t\(String(shown))"
            default: return word
            }
        }
    }
}
