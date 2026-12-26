import Foundation

// Why a machine did not do what was asked of it.
public indirect enum MachineFailure: Codable, Hashable, Sendable, Worded {
    case didNotStart(String, FailureReason)
    case didNotStartIn(String, Duration)
    case didNotStop(String)
    case didNotTurnOff(String)
    case stopsAreInstalling(String)
    case notReverted(String, FailureReason)
    case usbStayed(device: String, machine: String, FailureReason)
    case discStayed(String, FailureReason)
    case noDiscController
    case memoryOnlyWhileRunning
    case agentDidNotAnswer(String, Duration)
    case agentClosedConnection
    case noFrame(String, Duration)
    case snapshotJobWithoutSnapshot
    case fromSpecFileOnlyLive
    case nameFromSpecFile
    case emptyPassword
    case keepsNoPassword(GuestOperatingSystem)
    case notRunning(String, VirtualMachineState, detail: FailureReason?)
    case otherBuildDidNotEnd(build: String?, Duration)
    case fileNotEmptied(FailureReason)
    case bookmarkNotMade(String, FailureReason)
    case notSavedBeforeFirstStart(String, version: String, FailureReason)
    case suspendedWithNetwork(String)
    case suspendedWithGPU(String)
    case suspendedBeforeDrivers(String)
    case noBasicDisplay(String, VirtualMachineEngineKind)
    case noAppDrivers(String, VirtualMachineEngineKind)
    case cloneInstallsNoDrivers(String)
    case sizeOfBasicDisplay(String)
    case parkedTPM(String)
    case tpmKeysFromStore(String)
    case alreadyTemporary(String)
    case suspendedBeforeDiscarding(String)
    case notTemporary(String)
    case goesWithItsOwner(String)
    case copyingInWorkspace(String)
    case takingWorkspaceDiff(String)

    public func description(in words: Wording) -> String {
        switch self {
        case .didNotStart(let machine, let reason):
            words("\(machine) did not start: \(words.clause(reason)).")
        case .didNotStartIn(let machine, let limit):
            words("\(machine) did not start within \(words.duration(limit)).")
        case .didNotStop(let machine):
            words("\(machine) did not stop.")
        case .didNotTurnOff(let machine):
            words("\(machine) did not turn off.")
        case .stopsAreInstalling(let machine):
            words("\(machine) is installing macOS; a stop that is not forced cancels the installation.")
        case .notReverted(let machine, let reason):
            words(
                """
                \(machine) was not reverted, because its current state could not be saved first: \
                \(words.clause(reason)).
                """)
        case .usbStayed(let device, let machine, let reason):
            words("\(device) did not leave \(machine): \(words.clause(reason)).")
        case .discStayed(let machine, let reason):
            words("The disc did not leave \(machine): \(words.clause(reason)).")
        case .noDiscController:
            words("it does not say whether its run had a USB controller for discs")
        case .memoryOnlyWhileRunning:
            words("Memory can be saved only while the machine runs, or from its suspension.")
        case .agentDidNotAnswer(let machine, let limit):
            words("\(machine)'s agent did not answer within \(words.duration(limit)).")
        case .agentClosedConnection:
            words("The guest closed the connection.")
        case .noFrame(let machine, let limit):
            words("No frame of \(machine)'s display at its size came within \(words.duration(limit)).")
        case .snapshotJobWithoutSnapshot:
            words("The snapshot's job ended without its snapshot.")
        case .fromSpecFileOnlyLive:
            words(
                """
                A machine from a spec file changes only its clipboard, shares, shortcuts, forwards, its network \
                access, its mute, microphone and camera on the OSMates engine, and whether it keeps the Mac awake.
                """)
        case .nameFromSpecFile:
            words("A machine from a spec file takes its name from the file.")
        case .emptyPassword:
            words("The password is empty.")
        case .keepsNoPassword(let system):
            words(
                """
                OSMates signs in to no \(system.spoken) machine, so it keeps no password for one. Change the account's \
                password in the guest with passwd.
                """)
        case .notRunning(let machine, let state, let detail):
            Explanation(.notRunning(machine: machine, state, detail: detail)).explanation(in: words).problem.description
        case .otherBuildDidNotEnd(let build?, let limit):
            words("its worker of OSMates \(build) did not end it within \(words.duration(limit))")
        case .otherBuildDidNotEnd(nil, let limit):
            words("its worker of another build of OSMates did not end it within \(words.duration(limit))")
        case .fileNotEmptied(let reason):
            words("The file to export into cannot be emptied: \(words.clause(reason)).")
        case .bookmarkNotMade(let folder, let reason):
            words("A bookmark of \(folder) can't be made: \(words.clause(reason)).")
        case .notSavedBeforeFirstStart(let machine, let version, let reason):
            words(
                """
                \(machine) did not start: OSMates \(version) saves a machine before its first start on another \
                version, and could not: \(words.reason(reason))
                """)
        case .suspendedWithNetwork(let machine):
            words(
                """
                \(machine) is suspended with its network, and resumes with it unless its saved memory is discarded \
                first.
                """)
        case .suspendedWithGPU(let machine):
            words(
                """
                \(machine) is suspended with its virtio GPU, and resumes with it unless its saved memory is \
                discarded first.
                """)
        case .suspendedBeforeDrivers(let machine):
            words(
                """
                \(machine) is suspended; its drivers install when it boots, after its saved memory is discarded.
                """)
        case .noBasicDisplay(let machine, .virtualization):
            words("\(machine) runs on Apple Virtualization, which has no basic display to start on.")
        case .noBasicDisplay(let machine, .hypervisor):
            words(
                """
                \(machine) runs on the OSMates engine; only a Windows machine there has a basic display to start on.
                """)
        case .noAppDrivers(let machine, .virtualization):
            words(
                """
                \(machine) runs on Apple Virtualization; only a Windows machine on the OSMates engine gets the app's \
                Windows drivers.
                """)
        case .noAppDrivers(let machine, .hypervisor):
            words(
                """
                \(machine) runs on the OSMates engine; only a Windows machine on the OSMates engine gets the app's \
                Windows drivers.
                """)
        case .cloneInstallsNoDrivers(let machine):
            words("\(machine) is a throwaway clone, which installs no drivers: it is deleted when it stops.")
        case .sizeOfBasicDisplay(let machine):
            words(
                """
                \(machine) runs on its basic display, which keeps the firmware's size; start it again without the \
                basic display to change the size.
                """)
        case .parkedTPM(let machine):
            words("\(machine)'s TPM went when it parked, so its clone can only get a new TPM.")
        case .tpmKeysFromStore(let machine):
            words(
                """
                \(machine) roams: its TPM's keys come from its store, not from a recovery key or a new TPM.
                """)
        case .alreadyTemporary(let machine):
            words("\(machine) is already temporary: it is deleted when it stops.")
        case .suspendedBeforeDiscarding(let machine):
            words(
                """
                \(machine) is suspended. Resume it and shut it down first: a start without saving changes begins from \
                the disk.
                """)
        case .notTemporary(let machine):
            words("\(machine) is not temporary, so it is kept already.")
        case .goesWithItsOwner(let machine):
            words("\(machine) belongs to the agent or program that started it, and is deleted with its work.")
        case .copyingInWorkspace(let machine):
            words("\(machine) is copying in a workspace; cancel that job first.")
        case .takingWorkspaceDiff(let machine):
            words("\(machine) is taking its workspace's diff; cancel that job first.")
        }
    }
}
