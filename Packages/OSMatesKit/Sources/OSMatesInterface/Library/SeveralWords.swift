import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What the library says of several machines: how many an action takes, how far it is and what did not work (ADR-0284).
public enum SeveralWords {
    public static func selected(_ count: Int) -> String {
        String(localized: "\(count) Machines Selected", bundle: .module)
    }

    // `count` machines take it; none leaves the action's own title, off.
    public static func title(of action: MachineAction, machines count: Int) -> String {
        guard count > 0 else { return action.title }
        return switch action {
        case .start: String(localized: "Start \(count) Machines", bundle: .module)
        case .suspend: String(localized: "Suspend \(count) Machines", bundle: .module)
        case .shutDown: String(localized: "Shut Down \(count) Machines", bundle: .module)
        case .takeSnapshot: String(localized: "Take \(count) Snapshots", bundle: .module)
        case .delete: String(localized: "Delete \(count) Machines…", bundle: .module)
        default: action.title
        }
    }

    public static func help(of action: MachineAction) -> String {
        switch action {
        case .start: String(localized: "Start or resume the selected machines, one after another", bundle: .module)
        case .suspend:
            String(localized: "Save the memory of the selected machines and turn them off", bundle: .module)
        case .shutDown: String(localized: "Ask the system of each selected machine to shut down", bundle: .module)
        case .takeSnapshot: String(localized: "Save the selected machines as they are now", bundle: .module)
        case .delete: String(localized: "Delete the selected machines and their snapshots", bundle: .module)
        default: action.help
        }
    }

    public static func progress(_ progress: TogetherProgress) -> String {
        let (number, total) = (progress.number, progress.total)
        return switch progress.action {
        case .start: String(localized: "Starting \(number) of \(total)…", bundle: .module)
        case .suspend: String(localized: "Suspending \(number) of \(total)…", bundle: .module)
        case .shutDown: String(localized: "Shutting down \(number) of \(total)…", bundle: .module)
        case .takeSnapshot: String(localized: "Taking snapshot \(number) of \(total)…", bundle: .module)
        case .delete: String(localized: "Deleting \(number) of \(total)…", bundle: .module)
        default: String(localized: "Changing the tags of \(number) of \(total)…", bundle: .module)
        }
    }

    // "2 running, 1 stopped", the most first.
    public static func states(of entries: [LibraryEntry]) -> String {
        var counts: [(title: String, count: Int)] = []
        for entry in entries {
            let title = LibraryWords.status(of: entry)
            if let index = counts.firstIndex(where: { $0.title == title }) {
                counts[index].count += 1
            } else {
                counts.append((title, 1))
            }
        }
        return counts.sorted { $0.count > $1.count }
            .map { state in
                String(
                    localized: "\(state.count) \(state.title)", bundle: .module,
                    comment: "How many machines are in a state, as 2 Running")
            }
            .joined(separator: ", ")
    }

    // Why Delete is off for the selection.
    public static func deleteRefusal(_ entries: [LibraryEntry]) -> String? {
        guard SeveralMachines(entries).targets(of: .delete).isEmpty else { return nil }
        if entries.contains(where: { $0.configuration?.roaming != nil }) {
            return String(localized: "A machine that roams is deleted on its own.", bundle: .module)
        }
        return String(localized: "Every selected machine has to be off first.", bundle: .module)
    }

    public static func title(of failure: TogetherFailure) -> String {
        let (failed, total) = (failure.machines.count, failure.total)
        return switch failure.action {
        case .start: String(localized: "\(failed) of \(total) machines didn’t start", bundle: .module)
        case .suspend: String(localized: "\(failed) of \(total) machines didn’t suspend", bundle: .module)
        case .shutDown: String(localized: "\(failed) of \(total) machines weren’t shut down", bundle: .module)
        case .takeSnapshot: String(localized: "\(failed) of \(total) snapshots weren’t taken", bundle: .module)
        case .delete: String(localized: "\(failed) of \(total) machines weren’t deleted", bundle: .module)
        default: String(localized: "The tags of \(failed) of \(total) machines didn’t change", bundle: .module)
        }
    }

    // An alert has no scroll view: the first machines with their reasons, then how many more.
    public static func message(of failure: TogetherFailure) -> String {
        let shown = failure.machines.prefix(Self.mostReasons).map { machine in
            "\(machine.name): \(Explanation(machine.error).explanation(in: .app).problem.description)"
        }
        let more = failure.machines.count - shown.count
        let rest = more > 0 ? [String(localized: "And \(more) more.", bundle: .module)] : []
        return (shown + rest).joined(separator: "\n\n")
    }

    static let mostReasons = 5
}

extension ConfirmationWords {
    // Every machine by name: what goes is what the person reads, not a count (ADR-0284).
    public static func delete(machines: [String]) -> ConfirmationWords {
        let names = machines.map { "“\($0)”" }.formatted(.list(type: .and))
        return ConfirmationWords(
            title: String(localized: "Delete \(machines.count) machines?", bundle: .module),
            message: String(
                localized:
                    "\(names) are deleted with their disks, snapshots and saved passwords. You can’t undo this.",
                bundle: .module),
            action: String(localized: "Delete \(machines.count) Machines", bundle: .module))
    }

    public static func duplicate(machine: String, _ question: DuplicateQuestion) -> ConfirmationWords {
        ConfirmationWords(
            title: String(localized: "Duplicate “\(machine)”?", bundle: .module),
            message: message(of: question, machine: machine),
            action: question.needsTPM
                ? String(localized: "Copy the TPM", bundle: .module) : String(localized: "Duplicate", bundle: .module),
            alternative: question.needsTPM ? String(localized: "New TPM", bundle: .module) : nil)
    }

    private static func message(of question: DuplicateQuestion, machine: String) -> String {
        let leftOut: String? =
            switch question.leftOut {
            case .openWork:
                String(
                    localized:
                        "The copy has what’s on the disk now and starts from off. Unsaved work stays in “\(machine)”.",
                    bundle: .module)
            case .savedMemory:
                String(
                    localized:
                        "The copy has what’s on the disk and starts from off. The saved memory stays with “\(machine)”.",
                    bundle: .module)
            case nil: nil
            }
        let tpm =
            question.needsTPM
            ? String(
                localized: """
                    With a copy of the TPM, Windows Hello and BitLocker go on working, and both machines hold the \
                    same keys. With a new one, BitLocker asks for its recovery key and Windows Hello is set up again.
                    """, bundle: .module) : nil
        let license =
            question.needsTPM ? String(localized: "The copy needs a Windows license of its own.", bundle: .module) : nil
        return [leftOut, tpm, license].compactMap(\.self).joined(separator: "\n\n")
    }
}
