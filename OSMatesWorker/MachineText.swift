import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation

// How the machine's window words its states and commands.
enum MachineText {
    static let networkAccess = String(localized: "Network Access")

    // View > Show Apps Only, when the machine keeps its desktop in its window (ADR-0249 point 2).
    static let appsOnlyRefused = String(localized: "The machine’s apps cannot show in windows of their own")

    static func quitTitle(_ question: QuitQuestion, machine: String) -> String {
        switch question {
        case .suspendOrShutDown: String(localized: "Suspend or shut down “\(machine)”?")
        case .shutDown: String(localized: "Shut down “\(machine)”?")
        case .forceStop: ConfirmationWords.forceStop(machine: machine, warning: .powerCut).title
        }
    }

    static func stillOnTitle(machine: String, didNotShutDown: Bool) -> String {
        didNotShutDown
            ? String(localized: "“\(machine)” did not shut down") : String(localized: "“\(machine)” is still on")
    }

    static func stillOnText(_ warning: StopPolicy.ForceStopWarning, because obstacle: ShutDownObstacle?) -> String {
        if obstacle == .screenLocked {
            return String(
                localized:
                    "Windows was locked when it was asked to shut down. Unlock it, then choose Shut Down from the Machine menu again. Quitting finishes once it is off. Cancel stops the wait.\n\nForce Stop: \(ConfirmationWords.forceStopMessage(warning))"
            )
        }
        return String(
            localized:
                "It was asked to shut down, and may be asking about unsaved work. Quitting finishes once it is off. Cancel stops the wait, and it may still shut down.\n\nForce Stop: \(ConfirmationWords.forceStopMessage(warning))"
        )
    }

    private static let asksItsSystem = String(
        localized: "Shut Down asks its system, which may ask about unsaved work first.")

    static func quitText(_ question: QuitQuestion, memory: UInt64, traits: MachineTraits, hasWindow: Bool) -> String {
        let keep =
            hasWindow
            ? String(localized: "To keep it running, close its window instead.")
            : String(localized: "To keep it running, click Cancel: it runs in the background without a window.")
        switch question {
        case .suspendOrShutDown:
            let size = memory.formatted(.byteCount(style: .memory))
            return String(
                localized:
                    "Quitting turns the machine off. Suspend saves its memory, up to \(size), on this Mac, and Start resumes it where it was."
            ) + " " + asksItsSystem + " " + keep
        case .shutDown(let refusal):
            return [cannotSuspend(refusal, traits: traits), asksItsSystem, keep].joined(separator: " ")
        case .forceStop(let refusal):
            let loses = String(
                localized: "It stops at once, as a computer that loses power does. Unsaved work in it is lost.")
            return [cannotSuspend(refusal, traits: traits), loses, keep].joined(separator: " ")
        }
    }

    // Why the machine cannot suspend, in the window's words.
    static func cannotSuspend(_ refusal: SuspendRefusal, traits: MachineTraits) -> String {
        switch (refusal, traits.origin) {
        case (.noPlace, .library(isEphemeral: true)?):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: it is a temporary machine, deleted when it stops."
            )
        case (.noPlace, .installation?):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: it is being installed, and the installation ends with it."
            )
        case (.noPlace, .specFile?):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: its spec file names no place for its memory."
            )
        case (.noPlace, _):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: it has no place for its memory.")
        case (.unsupported(let reason), _): cannotSuspend(because: reason.description(in: .app))
        case (.starting, _):
            String(localized: "Quitting turns the machine off, and it cannot be suspended now: it is still starting.")
        case (.notRunning, _):
            String(localized: "Quitting turns the machine off, and it cannot be suspended now: it is not running.")
        case (.held(.volumeFull), _):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: it is paused because the Mac’s disk is full."
            )
        case (.held(.volumeLow), _):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: it is paused because the Mac’s disk is nearly full."
            )
        case (.held(.tpmStateUnsaved), _):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: it is paused because the TPM cannot save its state."
            )
        case (.held(.hostAsleep), _):
            String(
                localized:
                    "Quitting turns the machine off, and it cannot be suspended now: it is paused because the Mac is asleep."
            )
        case (.held(.person), _):
            String(localized: "Quitting turns the machine off, and it cannot be suspended now: it is paused.")
        case (.shuttingDown, _):
            String(localized: "Quitting turns the machine off, and it cannot be suspended now: it is shutting down.")
        // As a snapshot's refusal words it (ADR-0079 point 13).
        case (.memoryRefused, _), (.saveFailed, _): cannotSuspend(because: refusal.description(in: .app))
        }
    }

    private static func cannotSuspend(because reason: String) -> String {
        String(
            localized: "Quitting turns the machine off, and it cannot be suspended now: \(reason).",
            comment: "A clause without its period, as the machine’s engine words it")
    }

    static func quitFailed(_ way: QuitWay, machine: String) -> String {
        way == .suspend
            ? String(localized: "“\(machine)” could not be suspended")
            : String(localized: "\(machine) could not shut down")
    }

    // I/O > Disc's Insert Disc… or Change Disc…, and Eject “name”, or Eject with no disc in (ADR-0152).
    static func insertDisc(changing: Bool) -> String {
        changing ? String(localized: "Change Disc…") : MachineAction.insertDisc.title
    }

    static func eject(_ disc: String?) -> String {
        disc.map { String(localized: "Eject “\($0)”") } ?? MachineAction.ejectDisc.title
    }

    static func discPanelMessage(machine: String) -> String {
        String(localized: "Choose an ISO or CDR image for the DVD drive of \(machine).")
    }

    static func captureItem(_ item: CaptureState.MenuItem) -> String {
        switch item {
        case .captureKeyboard: String(localized: "Capture Keyboard")
        case .releaseKeyboard: String(localized: "Release Keyboard")
        case .capturePointer: String(localized: "Capture Pointer")
        case .releasePointer: String(localized: "Release Pointer")
        }
    }

    static let keyboardShortcuts = String(localized: "Keyboard Shortcuts")
    static let allowSystemShortcuts = String(localized: "Allow System Shortcuts…")

    static func shortcuts(_ profile: ShortcutProfile) -> String {
        switch profile {
        case .mac: String(localized: "Mac Style")
        case .pc: String(localized: "PC Style")
        }
    }

    static func rightCommand(system: GuestOperatingSystem?) -> String {
        system == .windows
            ? String(localized: "Right ⌘ Is the Windows Key") : String(localized: "Right ⌘ Is the Super Key")
    }

    static let rightCommandHelp = String(localized: "The left ⌘ keeps the Mac Style shortcuts")

    static func shortcutsHelp(_ profile: ShortcutProfile, system: GuestOperatingSystem?) -> String {
        switch (profile, system) {
        case (.mac, _): String(localized: "⌘C is Ctrl+C, ⌘Tab is Alt+Tab")
        case (.pc, .windows): String(localized: "⌘ is the Windows key")
        case (.pc, _): String(localized: "⌘ is the Super key")
        }
    }
}
