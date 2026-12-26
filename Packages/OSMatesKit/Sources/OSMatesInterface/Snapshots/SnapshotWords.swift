import Foundation
import OSMatesDomain
import OSMatesPresentation

// What the Snapshots view says of a snapshot, and its alerts (ADR-0079, ADR-0155 point 10).
public enum SnapshotWords {
    public static func title(of key: SnapshotSort.Key) -> String {
        switch key {
        case .name: String(localized: "Name", bundle: .module)
        case .created: String(localized: "Created", bundle: .module)
        case .contents: String(localized: "Contents", bundle: .module)
        case .origin: String(localized: "Origin", bundle: .module)
        case .size: String(localized: "Size", bundle: .module)
        case .kept: String(localized: "Keep", bundle: .module)
        }
    }

    // When it was taken, what it has besides the disk, and by what where the person didn't take it.
    public static func line(_ record: SnapshotRecord, locale: Locale = .autoupdatingCurrent) -> String {
        [
            created(record.createdAt, locale: locale),
            record.includesMemory
                ? String(localized: "with memory", bundle: .module)
                : record.isCrashConsistent ? String(localized: "as after a power cut", bundle: .module) : nil,
            occasion(record.origin),
        ]
        .compactMap(\.self).joined(separator: ", ")
    }

    // A snapshot without a screen: a roaming machine's checkpoint shows which way it went (ADR-0260 point 23).
    static func symbolName(of origin: SnapshotOrigin) -> String {
        switch origin {
        case .checkpoint: "arrow.up.circle"
        case .received: "arrow.down.circle"
        default: "power"
        }
    }

    private static func occasion(_ origin: SnapshotOrigin) -> String? {
        switch origin {
        case .manual: nil
        case .beforeRevert: String(localized: "before a revert", bundle: .module)
        case .beforeGuestRevert: String(localized: "before a program in the machine reverted it", bundle: .module)
        case .agentSession(let mark): String(localized: "before \(mark.clientName)’s session", bundle: .module)
        case .agent(let client): String(localized: "by \(client)", bundle: .module)
        case .schedule(.hourly): String(localized: "hourly", bundle: .module)
        case .schedule(.daily): String(localized: "daily", bundle: .module)
        case .schedule(.never): String(localized: "scheduled", bundle: .module)
        case .beforeUpdate: String(localized: "before an OSMates update", bundle: .module)
        case .beforeDrivers: String(localized: "before new Windows drivers", bundle: .module)
        case .guest: String(localized: "by a program in the machine", bundle: .module)
        case .codeSession: String(localized: "before a coding session", bundle: .module)
        case .beforeMacOSUpdate: String(localized: "before a macOS update", bundle: .module)
        case .beforeFirmwareUpdate: String(localized: "before a firmware update", bundle: .module)
        case .checkpoint: String(localized: "a checkpoint sent", bundle: .module)
        case .received: String(localized: "a checkpoint received", bundle: .module)
        }
    }

    public static func contents(_ record: SnapshotRecord) -> String {
        contents(includesMemory: record.includesMemory, isCrashConsistent: record.isCrashConsistent)
    }

    public static func contents(includesMemory: Bool, isCrashConsistent: Bool = false) -> String {
        if includesMemory {
            return String(localized: "Memory and disk", bundle: .module)
        }
        return isCrashConsistent
            ? String(localized: "Disk, as after a power cut", bundle: .module)
            : String(localized: "Disk", bundle: .module)
    }

    // Taken without the guest agent writing out what the machine held (`Snapshot.swift`), which its row reads too.
    public static var caveat: String {
        String(
            localized:
                "The guest agent did not write the machine’s cached data out first, so it holds only what was on the disk, as after a power cut.",
            bundle: .module)
    }

    // Why it was taken, in a sentence, for the inspector and the Origin column's help tag.
    public static func originDetail(_ origin: SnapshotOrigin) -> String {
        switch origin {
        case .manual:
            return String(localized: "Taken by you", bundle: .module)
        case .agentSession(let mark):
            let start = Formats.time(mark.startedAt)
            guard let end = mark.endedAt else {
                return String(localized: "Before \(mark.clientName)’s session, since \(start)", bundle: .module)
            }
            return String(
                localized: "Before \(mark.clientName)’s session, \(start) to \(Formats.time(end))", bundle: .module)
        case .agent(let client):
            return String(localized: "Taken by \(client)", bundle: .module)
        case .beforeRevert(let target, nil):
            return String(localized: "Saved before reverting to “\(target)”", bundle: .module)
        case .beforeRevert(_, let client?):
            return String(localized: "Saved before undoing \(client)’s session", bundle: .module)
        case .schedule(.hourly):
            return String(localized: "Hourly snapshot", bundle: .module)
        case .schedule(.daily):
            return String(localized: "Daily snapshot", bundle: .module)
        case .schedule(.never):
            return String(localized: "Scheduled snapshot", bundle: .module)
        case .beforeUpdate(_, let to):
            return String(localized: "Saved before OSMates \(to.version) first started it", bundle: .module)
        case .beforeDrivers(let set, _):
            return String(localized: "Saved before OSMates installed Windows drivers \(set)", bundle: .module)
        case .guest(let account):
            return String(localized: "Asked for by \(GuestText.quoted(account)) in the machine", bundle: .module)
        case .beforeGuestRevert(let target):
            return String(
                localized: "Saved before a program in the machine reverted to \(GuestText.quoted(target))",
                bundle: .module)
        case .codeSession(let agent, let date):
            return String(localized: "Taken as you opened \(agent.title) at \(Formats.time(date))", bundle: .module)
        case .beforeMacOSUpdate(let mark):
            return macOSUpdateDetail(mark)
        case .beforeFirmwareUpdate(_, let to):
            return String(localized: "Saved before OSMates updated the firmware to EDK2 \(to)", bundle: .module)
        case .checkpoint(let sequence):
            return String(localized: "Checkpoint \(sequence), sent to the machine’s store", bundle: .module)
        case .received(let sequence):
            return String(localized: "Checkpoint \(sequence), received from the machine’s store", bundle: .module)
        }
    }

    // Versions are checked numbers, never the guest's words (ADR-0133).
    private static func macOSUpdateDetail(_ mark: MacOSUpdateMark) -> String {
        switch (mark.requested, mark.to ?? mark.upgrade) {
        case (true, let version?):
            String(localized: "Saved before Update macOS installed \(version.description)", bundle: .module)
        case (true, nil):
            String(localized: "Saved before Update macOS installed an update", bundle: .module)
        case (false, let version?):
            String(localized: "Saved while Software Update offered macOS \(version.description)", bundle: .module)
        case (false, nil):
            String(localized: "Saved while Software Update offered a macOS update", bundle: .module)
        }
    }

    public static func created(_ date: Date, locale: Locale = .autoupdatingCurrent) -> String {
        Formats.moment(date, locale: locale)
    }

    // What its files take, blocks shared with the machine's disk included (ADR-0124); nil when unread.
    public static func size(_ details: SnapshotDetails) -> String? {
        details.space.map { Formats.fileSize($0.allocated) }
    }

    public static var sizeHelp: String {
        String(
            localized:
                "What the snapshot’s files take on this Mac, blocks they share with the machine’s disk included.",
            bundle: .module)
    }

    public static func saving(includesMemory: Bool) -> String {
        includesMemory
            ? String(localized: "Saving the memory and disk…", bundle: .module)
            : String(localized: "Saving the disk…", bundle: .module)
    }

    public static var newSnapshot: String { String(localized: "New Snapshot", bundle: .module) }

    // VoiceOver reads a row as one line; a crash-consistent snapshot's caveat is its value.
    public static func label(_ details: SnapshotDetails) -> String {
        let record = details.record
        return [
            record.shownName, line(record), record.isKept ? String(localized: "Kept", bundle: .module) : nil,
            size(details),
        ]
        .compactMap(\.self).joined(separator: ", ")
    }

    public static func value(_ details: SnapshotDetails) -> String? {
        details.record.isCrashConsistent ? caveat : nil
    }

    // What going back to it does, which depends on what it saved and whether the machine runs.
    public static func revertNote(_ afterwards: SnapshotsModel.RevertPlan.Afterwards) -> String {
        switch afterwards {
        case .resumes:
            String(
                localized: "Reverting to it returns the machine to this moment, with its apps open.", bundle: .module)
        case .restarts:
            String(localized: "Reverting to it restarts the machine from the snapshot’s disk.", bundle: .module)
        case .staysStopped:
            String(
                localized: "Reverting to it puts back the snapshot’s disk, and the machine stays off.",
                bundle: .module)
        }
    }

    // MARK: - Alerts

    public static func revert(_ plan: SnapshotsModel.RevertPlan) -> ConfirmationWords {
        let machine = plan.machine
        var lines = [
            String(
                localized: "What “\(machine)” wrote since \(Formats.precise(plan.target.createdAt)) is lost.",
                bundle: .module)
        ]
        if plan.afterwards != .staysStopped {
            lines.append(
                String(
                    localized:
                        "If it’s running, it’s turned off without shutting down, and writes to shared folders it hadn’t finished are lost.",
                    bundle: .module))
        }
        switch plan.afterwards {
        case .resumes: lines.append(String(localized: "The machine resumes where it was then.", bundle: .module))
        case .restarts:
            lines.append(String(localized: "The machine restarts from the snapshot’s disk.", bundle: .module))
        case .staysStopped: break
        }
        if let change = plan.hardware {
            let hardware = String(
                localized: "\(change.to.cpuCount) processors and \(Formats.size(change.to.memorySize))",
                bundle: .module)
            if let name = change.to.processor?.name, name != change.from.processor?.name {
                lines.append(
                    String(
                        localized: "“\(machine)” goes back to \(hardware), and the processor name “\(name)”.",
                        bundle: .module))
            } else {
                lines.append(String(localized: "“\(machine)” goes back to \(hardware).", bundle: .module))
            }
        }
        lines.append(ConfirmationWords.savedFirst(plan.savedFirst))
        return ConfirmationWords(
            title: String(localized: "Revert “\(machine)” to “\(plan.target.name)”?", bundle: .module),
            message: lines.joined(separator: " "), action: String(localized: "Revert", bundle: .module))
    }

    public static func selected(_ count: Int) -> String {
        String(localized: "\(count) Snapshots Selected", bundle: .module)
    }

    public static func deleteTitle(_ count: Int) -> String {
        String(localized: "Delete \(count) Snapshots…", bundle: .module)
    }

    public static func freed(by snapshots: [SnapshotDetails]) -> String? {
        SnapshotsModel.reclaimableBytes(of: snapshots).map {
            String(localized: "Deleting them frees at least \(Formats.fileSize($0)).", bundle: .module)
        }
    }

    // An alert has no scroll view, so it names the first ones.
    static let mostNames = 5

    // One's own words, or every one's name.
    public static func delete(_ snapshots: [SnapshotDetails]) -> ConfirmationWords {
        if snapshots.count == 1 { return delete(snapshots[0]) }
        var names = snapshots.prefix(mostNames).map { "“\($0.record.shownName)”" }
        if snapshots.count > mostNames {
            names.append(String(localized: "\(snapshots.count - mostNames) more", bundle: .module))
        }
        let message = [
            String(localized: "\(names.formatted(.list(type: .and))) are deleted.", bundle: .module),
            freed(by: snapshots), String(localized: "You can’t undo this action.", bundle: .module),
        ]
        return ConfirmationWords(
            title: String(localized: "Delete \(snapshots.count) snapshots?", bundle: .module),
            message: message.compactMap(\.self).joined(separator: " "),
            action: String(localized: "Delete \(snapshots.count) Snapshots", bundle: .module))
    }

    static func delete(_ details: SnapshotDetails) -> ConfirmationWords {
        let message =
            if let bytes = details.reclaimableBytes {
                String(
                    localized: "This frees about \(Formats.fileSize(bytes)). You can’t undo this action.",
                    bundle: .module)
            } else {
                String(localized: "You can’t undo this action.", bundle: .module)
            }
        return ConfirmationWords(
            title: String(localized: "Delete “\(details.record.shownName)”?", bundle: .module), message: message,
            action: String(localized: "Delete", bundle: .module))
    }

    public static func failureTitle(_ failure: SnapshotsModel.Failure, machine: String) -> String {
        if let deletion = failure.together, deletion.total > 1 {
            let left = deletion.refused.count + deletion.waiting.count
            // Only the list could not be read again.
            guard left > 0 else { return String(localized: "The snapshots could not be read", bundle: .module) }
            return String(localized: "\(left) of \(deletion.total) snapshots weren’t deleted", bundle: .module)
        }
        return failureTitle(failure.action, machine: machine)
    }

    public static func failureMessage(_ failure: SnapshotsModel.Failure) -> String {
        guard let deletion = failure.together, deletion.total > 1, deletion.waiting.isEmpty, !deletion.refused.isEmpty
        else { return Explanation(failure.error).shown.description }
        var lines = deletion.refused.prefix(mostNames).map { refusal in
            "\(refusal.name): \(Explanation(refusal.error).explanation(in: .app).problem.description)"
        }
        if deletion.refused.count > mostNames {
            lines.append(
                String(localized: "And \(deletion.refused.count - mostNames) more snapshots.", bundle: .module))
        }
        return lines.joined(separator: "\n\n")
    }

    static func failureTitle(_ action: SnapshotsModel.Action, machine: String) -> String {
        switch action {
        case .preview: String(localized: "The snapshot’s screen could not be shown", bundle: .module)
        case .take: String(localized: "The snapshot of “\(machine)” was not taken", bundle: .module)
        case .revert: String(localized: "“\(machine)” was not reverted", bundle: .module)
        case .delete: String(localized: "The snapshot was not deleted", bundle: .module)
        case .rename: String(localized: "The snapshot was not renamed", bundle: .module)
        case .keep: String(localized: "The snapshot did not change", bundle: .module)
        case .compact: String(localized: "The disk of “\(machine)” was not compacted", bundle: .module)
        }
    }
}
