import Foundation

// Codable because it crosses process boundaries. Each case is worded once, in `explanation` (ADR-0104).
public enum ServiceError: Error, Codable, Hashable, Sendable {
    case invalidSpecification(FailureReason)
    case alreadyRunning(String)
    case unknownMachine(VirtualMachineID)
    case workerNotReady(String)
    case machineStopping(String)
    // The guest is held, for the reason given, and answers nothing until it resumes.
    case machinePaused(String, FailureReason, reason: PauseReason? = nil)
    // Resume lifts only the person's pause; the host holds the guest for the reason given (ADR-0048).
    case notPausedByPerson(String, PauseReason)
    case notPaused(String)
    // Its memory is saved in its bundle: a start resumes it, a stop that discards the memory turns it off (ADR-0064).
    case machineSuspended(String)
    // A start in macOS Recovery that the machine doesn't take now, and why (ADR-0237).
    case recoveryRefused(machine: String, RecoveryRefusal)
    // Why the machine cannot save its memory and turn off now (ADR-0064).
    case cannotSuspend(String, reason: FailureReason)
    // Its suspension's record cannot be read, so it does not resume; a stop that discards the memory ends it.
    case suspensionUnreadable(String, reason: FailureReason)
    // The machine's name once osmatesd knows it, which its action needs (ADR-0104).
    case networkUnavailable(machine: String?, HostNetworkProblem)
    // The worker of a machine's last run said it ends, and has not yet (ADR-0078).
    case previousWorkerRunning(String, worker: Int32)
    case launchFailed(FailureReason)
    // What a set-up in the guest said is a guest piece (ADR-0136).
    case installationFailed(FailureReason)
    case displayUnavailable(String)
    case invalidInput(FailureReason)
    case controlFailed(FailureReason)
    case unknownImage(String)
    case noSuchMachine(String)
    // Another machine has the name or host name, in either form (ADR-0235 point 4).
    case machineExists(String)
    // A name or a host name with a problem of its shape, for the field it is in (ADR-0235).
    case invalidMachineName(MachineRequestProblem)
    // A reference that names more than one run from a spec file, each listed with its identifier (ADR-0235 point 7).
    case ambiguousMachine(reference: String, matches: [MachineMatch])
    case machineRunning(String)
    // The machine exists and is stopped, where the request needs it running.
    case machineNotRunning(String)
    case imageUnavailable(FailureReason)
    case storageFailed(FailureReason)
    case noSuchSnapshot(String)
    case snapshotFailed(FailureReason)
    // The machine's memory is not saved, for the reason given, before anything is (ADR-0079).
    case memoryNotSaved(String, reason: FailureReason)
    case invalidGuestRequest(String)
    case guestAgentUnavailable(FailureReason)
    case guestRequestFailed(String)
    // The agent works on all it can at once, or another connection is writing an update.
    case guestAgentBusy(String)
    case noSuchGuestProcess(String)
    // The program no longer reads its input, or never had any.
    case guestInputClosed
    // Output before `available` was read and given up already.
    case guestOutputDiscarded(available: UInt64)
    // The guest has no graphical session, or its system lacks the feature.
    case guestFeatureUnavailable(FailureReason)
    // Nobody is signed in at the guest's screen, or `atScreen` is and not the account the request named. `reason` is
    // what the agent said; `loginScreen` is a Linux greeter, as against the moments before the autologin. The agent's
    // channel knows no machine, which osmatesd names with its system (ADR-0104, ADR-0146).
    case guestNotSignedIn(
        machine: String?, atScreen: String?, reason: String? = nil, system: GuestOperatingSystem? = nil,
        loginScreen: Bool = false)
    // The lock screen keeps the user's windows from the agent, and on Windows the clipboard too.
    case guestScreenLocked(machine: String?, user: String, system: GuestOperatingSystem? = nil)
    // A User Account Control prompt shows on the secure desktop, which no program of the user's can read (ADR-0058).
    case guestPromptShows(machine: String?, user: String)
    // Text for Windows' login or lock screen waited `seconds` for a text box, which `focus` says did not get the
    // keyboard; nothing was typed (ADR-0145).
    case loginScreenKeptKeys(machine: String, focus: LoginFocus, seconds: Int)
    // macOS has not allowed OSMates Agent to use accessibility features, which only a person in the guest does, in the
    // pane its version shows; nil while the version is not known (ADR-0081).
    case guestAccessibilityNotAllowed(MacAccessibilityPane?)
    // The ref names no element the guest holds now, and why (ADR-0058).
    case staleElement(ref: String, reason: String)
    // A read id the worker no longer keeps, or that the asking session did not get (ADR-0142).
    case noSuchElementRead(String)
    case noSuchJob(String)
    // A followed job someone cancelled, or the command's own Control-C (ADR-0031).
    case jobCancelled(JobID)
    case noSuchRecording(String)
    // The Keychain has no password for the machine's account.
    case noPassword(machine: String)
    // The guest's clipboard is no longer the one a read began on.
    case clipboardChanged
    // A part the clipboard does not carry, such as one over its limits, and why.
    case clipboardLeftOut(FailureReason)
    // What came from the Mac, or what a password manager marked, is not read to agents and the CLI.
    case clipboardWithheld(String)
    case clipboardNotOnThisGuest(FailureReason)
    // macOS machines have no keyboard shortcut style (ADR-0054).
    case shortcutsNotOnThisGuest(FailureReason)
    // Linux machines on Virtualization.framework and a spec file's macOS machine (ADR-0144).
    case soundNotOnThisMachine(FailureReason)
    // The worker cannot record the display: no display, or no hardware HEVC encoder (ADR-0101 point 13).
    case videoRefused(FailureReason)
    // A share the machine cannot have, and why (ADR-0043).
    case invalidShare(FailureReason)
    // The worker could not open a share's folder.
    case shareUnavailable(FailureReason)
    // Before a creation downloads or copies anything (ADR-0047), a compaction copies a disk's data (ADR-0053), or a
    // library machine starts, is cloned or has a snapshot taken (ADR-0073).
    case insufficientSpace(needed: UInt64, available: UInt64, volume: String, purpose: SpacePurpose)
    // A creation holds the name: in progress, or interrupted and waiting for Resume or Delete.
    case creationExists(String, interrupted: Bool)
    // A creation whose handed file was cut off, or whose unpacked disk image left the cache, needs the file again.
    case installationFileNeeded(file: String, creation: String, kind: InstallationFileKind?)
    case mediaUnreadable(String)
    // A disk image by URL without a checksum, with the checksum file found beside it; one refused with what it is and
    // the fix; a handed file that changed while it was read (ADR-0090).
    case imageChecksumRequired(offered: URL?)
    case unsupportedImage(DiskImageProblem)
    case imageChanged(String)
    // A Linux machine, or one whose agent comes from its OSMATES disc (`imported`), whose agent never answered, with
    // how to install it (ADR-0090, ADR-0117, ADR-0147, ADR-0204).
    case guestAgentNeverAnswered(machine: String, system: GuestOperatingSystem, imported: Bool)
    // A machine whose disk a job compacts, that is being reverted, or whose delete waits for its worker, takes no
    // start, clone, snapshot, revert, compaction or delete until that ends (ADR-0053).
    case diskBeingCompacted(String, job: JobID)
    // A running Windows machine whose disk, in `extents` pieces, may stall it through the step (ADR-0053).
    case fragmentedDiskWhileRunning(machine: String, extents: Int, step: FragmentedDiskStep)
    case machineBeingReverted(String)
    case machineBeingDeleted(String)
    case compactingRunningMachine(String)
    // A disk grows only, only while its machine is stopped, only as a disk the guest can fill, and nothing else of the
    // machine runs meanwhile (ADR-0088).
    case diskNotGrowable(String, DiskGrowthError)
    case diskGrowsWhileStopped(String)
    case diskBeingGrown(String, job: JobID)
    case diskLayoutNotGrowable(String, reason: FailureReason)
    case diskGrowthNeedsClones(String, volume: String)
    // The worker of an installation whose creation is no longer live ends on this refusal (ADR-0063).
    case installationEnded(FailureReason)
    // ssh cannot reach the machine yet, and what to do about it (ADR-0056).
    case sshUnavailable(FailureReason)
    // The guest reports host keys other than those pinned at the machine's first connection.
    case sshHostKeyChanged(String)
    // The keys pinned for the machine cannot be read; new ones replace them (ADR-0104).
    case sshHostKeysUnreadable(machine: String, reason: String)
    // A machine's processors or memory outside what it may have on this Mac, with the range.
    case settingOutOfRange(FailureReason)
    // Hardware and the network change only while the machine is stopped.
    case settingNeedsStoppedMachine(String)
    // Several snapshots have the name; their identifiers tell them apart.
    case ambiguousSnapshot(String, [UUID])
    case snapshotNameInUse(String)
    // The session snapshot the person confirmed is no longer the latest, which is named (ADR-0077 point 10).
    case sessionSnapshotChanged(machine: String, latest: String)
    // Nothing was sent into an agent that does not answer, or its answer did not come; a follower asks again
    // (ADR-0071).
    case guestAgentSilent(GuestSilence)
    // A follower gave up on an agent that did not answer; the program may still run, unfollowed.
    case guestAgentStalled(machine: String, program: String, pid: UInt32?, silence: GuestSilence, capped: Bool)
    // The guest agent no longer holds the program, and why.
    case guestProcessLost(String)
    // macOS draws nothing of the machine's window, and why.
    case displayNotDrawn(FailureReason)
    // Pointer input named a frame of an epoch the display has left, or the display is between two sizes; with the size
    // it shows now. The worker leaves the machine to osmatesd (ADR-0108).
    case frameOutdated(machine: String?, frame: FrameID, width: Int, height: Int, isResizing: Bool)
    // osmatesd stopped waiting for a worker, whose log the process identifier finds.
    case workerNotAnswering(machine: String, call: String, after: Duration, worker: Int32?, isInput: Bool)
    // osmatesd did not send input to a worker that has owed an earlier input an answer this long.
    case inputNotSent(machine: String, earlierUnansweredFor: Duration, worker: Int32?)
    // An agent's session may not do it, and why; each text says what to do next (ADR-0077).
    case notPermitted(PermissionDenial)
    // The person is asked on the Mac; the same call again finds the same question.
    case approvalPending(ApprovalTicket)
    case approvalRefused(String, until: Date)
    case controlHeld(by: String, until: Date)
    // The person took the machine from the agent; `interruptedInput` for the call whose input it stopped (ADR-0085).
    case controlPausedByPerson(machine: String, since: Date, interruptedInput: Bool)
    // The lease ended: `interruptedInput` while the call's input ran, else as the call's lease started.
    case controlEnded(machine: String, interruptedInput: Bool)
    // The machine's run, or its saved one, records the Mac's microphone on Virtualization.framework (ADR-0144).
    case controlRefusedForMicrophone(machine: String)
    case notThisSessionsProcess(String)
    case notThisSessionsJob(String)
    // A forward the machine cannot have, and why; a Mac port that cannot be bound, and by what (ADR-0084).
    case invalidForward(FailureReason)
    case forwardUnavailable(FailureReason)
    // The agent could not open a tunnel, and why; the agent no longer holds a tunnel, in its words.
    case guestConnectFailed(GuestConnectFailure, String)
    case noSuchGuestTunnel(String)
    // A workspace that cannot go in or come out, and why (ADR-0082).
    case workspaceRefused(FailureReason)
    case noWorkspace(String)
    // Neither Xcode nor the Command Line Tools give the Mac a git.
    case gitUnavailable
    // osmatesd's bundle was replaced: it launches nothing until the update is finished, for what holds it
    // (ADR-0093 point 5).
    case updatePending(UpdateHolders)
    // The other process is of another build and read nothing but the bootstrap (ADR-0093 point 3).
    case otherBuild(ServiceIdentity)
    // The client could not reach osmatesd at all, and why (ADR-0130).
    case serviceUnreachable(String)
    // A process other than the machine's worker of this osmatesd holds its bundle (ADR-0093 point 14).
    case machineInUse(String, holder: WorkerLock)
    // An agent's request that the audit trail cannot record, and why (ADR-0098 point 7).
    case auditUnavailable(String)
    // Remote's helper cannot serve, and why (ADR-0150).
    case remoteUnavailable(FailureReason)
    // An unknown, revoked or expired token; the helper answers 401 (ADR-0150 point 7).
    case remoteTokenRefused
    // A device that is not paired, or asks what a paired device may not, and why.
    case deviceNotAllowed(String)
    // A view of a machine from a paired device can't open, or shows no live picture, and why (ADR-0174).
    case remoteViewUnavailable(machine: String, reason: RemoteViewReason)
    // Virtualization.framework runs at most two macOS machines; `running` are osmatesd's own (ADR-0104).
    case macOSMachineLimit(machine: String, running: [String], othersHoldSlots: Bool, canWait: Bool)
    // A Pro feature the Mac's edition leaves out, with what it runs and why (ADR-0164).
    case editionRequired(EditionFeature, Entitlement)
    // A handed file that cannot install its system, found after its copy, which the creation discards (ADR-0104), or
    // before anything was recorded, without a creation (ADR-0115).
    case installationMediaRefused(creation: String?, file: String, WindowsMediaProblem)
    case androidImageRefused(creation: String?, AndroidImageProblem)
    // The update holds an older Android than the machine runs, or its image is the one the machine has.
    case androidUpdateRefused(machine: String, AndroidUpdateProblem)
    // Nothing of the text was typed; with the machine whose password it was (ADR-0115, ADR-0125).
    case notTypeable(TypingRefusal, signingInTo: String? = nil)
    case restoreImageRefused(creation: String, file: String, RestoreImageProblem)
    // A write filled the volume, as a copy or a download does (ADR-0104).
    case volumeFilled(volume: String, purpose: SpacePurpose, creation: String?, file: InstallationFileKind?)
    // Saved memory that did not load, with the builds it was saved on and runs on now (ADR-0104).
    case suspensionNotRestored(
        machine: String, engine: VirtualMachineEngineKind, savedOn: String?, runningOn: String?, reason: FailureReason)
    // This Mac does not run the macOS machine's hardware model, with the Mac's macOS at its installation and now
    // (ADR-0132).
    case hardwareModelUnsupported(machine: String, installedOn: String?, runningOn: String?)
    // Rosetta for Linux only on a Linux machine of Virtualization.framework, and saved memory that holds its share on a
    // Mac that does not have it now (ADR-0134).
    case rosettaNotOnThisMachine(FailureReason)
    case rosettaNeededBySavedMemory(machine: String, availability: RosettaAvailability)
    // A Linux machine asked with Secure Boot on, whose image's loader is not signed with a key of the framework's
    // defaults, at the loader's location; its creation is discarded and the image stays in the cache (ADR-0167).
    case secureBootNeedsSignedLoader(loader: String?)
    // Another app's machine that cannot come in (ADR-0117).
    case importRefused(ImportProblem)
    // A disk that is not exported (ADR-0147 point 8).
    case exportRefused(DiskExportProblem)
    // An egress rule that does not parse, a log by an identifier with none, and an allowlist for a spec-file machine
    // that runs on the direct path, which only its spec file can give it (ADR-0086).
    case invalidEgressRule(rule: String, reason: String)
    case noEgressLog(machine: String)
    case egressAllowlistNeedsSpec(machine: String)
    // A request's own problem that osmatesd found, with its field (ADR-0130 point 6).
    case machineRequestRefused(MachineRequestProblem)
    // The name is another network's: other library machines' with another kind, or one that runs with another spec
    // (ADR-0148).
    case networkNameTaken(NetworkSpec, machines: [String])
    // A machine's fixed address on its network, refused with why (ADR-0148 point 8, amended).
    case fixedAddressRefused(FixedAddressRefusal)
    // The guest kept the disc past its 10 seconds, whose action is the same change forced; a disc's image refused, by
    // its name; a disc that cannot change now; a drive the machine lacks, or one of OSMates' own (ADR-0152).
    case discHeldByGuest(machine: String, disc: String, system: GuestOperatingSystem?, change: DiscChange)
    case discUnavailable(disc: String, reason: DiscRefusal)
    case discNotNow(machine: String, DiscNotNow)
    case noDiscDrive(machine: String, drive: Int, required: Bool)
    // Its disk has no boot loader, so the firmware boots only its disc: its drive is empty, with `disc` the ISO a
    // machine installed by hand was made from, or the disc there did not open for `reason` (ADR-0204).
    case nothingToStartFrom(machine: String, disc: String?, reason: DiscRefusal?)
    // A USB device the machine does not take, and why; one the engine refused as it went in; one that is not given to
    // OSMates, with those that are; one whose ID several given devices share; a machine that takes none now
    // (ADR-0191).
    case usbDeviceRefused(machine: String, device: String, reason: USBRefusal, remembered: Bool)
    case usbDeviceNotAttached(machine: String, device: String, reason: USBAttachFailure)
    case noSuchUSBDevice(device: String, given: [String])
    case usbDeviceNotRemembered(machine: String, device: String, remembered: [String])
    case ambiguousUSBDevice(device: String, serials: [String])
    case usbNotNow(machine: String, USBAvailability)
    // An agent sandbox takes no clipboard, drag and drop, share or open network, from anyone (ADR-0082 point 12).
    case agentSandbox(machine: String, refused: SandboxRefusal)
    // What the organization turned off or narrowed through its MDM, by its managed key (ADR-0195).
    case managedByOrganization(ManagedRefusal)
    // A library machine whose volume is not attached or whose library can't be read; a machine that cannot go to a
    // volume; one a move holds (ADR-0159).
    case machineOffline(machine: String, volume: String, refusal: VolumeRefusal)
    case volumeRefused(VolumeProblem)
    case machineBeingMoved(String, job: JobID)
    // A folder the image cache can't go to, or a move of it that can't run now (ADR-0068).
    case imageCacheRefused(ImageCacheProblem)
    // A credential by its name, a name taken, one refused with why, one not granted to the machine named, and the
    // Keychain's refusal (ADR-0160).
    case noSuchCredential(String)
    case credentialExists(String)
    case invalidCredential(FailureReason)
    case credentialNotGranted(credential: String, machine: String)
    case credentialKeychainFailed(String)
    // A grant takes a filtered run: Allowed Destinations Only on Virtualization.framework, and a policy that allows each
    // of the credential's hosts; a Virtualization.framework machine with grants, active or ended, doesn't go Open until
    // they are revoked (ADR-0086, ADR-0160).
    case credentialNeedsAllowlist(machine: String)
    case credentialHostNotAllowed(host: String, machine: String)
    case openAccessWithCredentials(machine: String, credentials: [String])
    // The authority stays in a guest's trust while the machine has grants, and a guest may have no way to trust it, in
    // its words (ADR-0160 point 7).
    case credentialsStillGranted(machine: String)
    case credentialTrustUnavailable(machine: String, reason: String)
    // A template never starts or changes; a machine that cannot become one now, and one that is not one (ADR-0161).
    case machineIsTemplate(String)
    case templateRefused(String, reason: TemplateRefusal)
    case notATemplate(String)
    // A request that names no machine where none of the templates for agents has been made (ADR-0162).
    case noAgentTemplate
    // A container image without a template, which only a job makes, and a request that names a machine as well
    // (ADR-0303).
    case noContainerTemplate(String)
    case sourceAndContainerImage
    // Why Update macOS… installed nothing, or why softwareupdate failed after the snapshot (ADR-0133).
    case macOSUpdate(machine: String, MacOSUpdateProblem)
    // Why a firmware update changed nothing, or what it left after a step in Windows (ADR-0172).
    case firmwareUpdate(machine: String, FirmwareUpdateProblem)
    // A clone that can't keep its source's machine identifier, and a macOS machine that can't start while `running`,
    // which has the same identifier, runs (ADR-0176).
    case identifierNotKept(String, reason: IdentifierRefusal)
    case machineIdentifierInUse(machine: String, running: String)
    // A Windows machine's TPM state is sealed with its machine key: this Mac can't open the key, the sealed state went
    // missing and is never made anew, or a clone doesn't say what its TPM gets (ADR-0260 points 16 and 17). A recovery
    // key that `vm authorize` was given doesn't open the machine's key protector.
    case tpmKeyUnavailable(machine: String)
    case tpmStateMissing(machine: String)
    case tpmChoiceRequired(machine: String, clone: String)
    case recoveryKeyRefused(machine: String)
    // A push of a template to an OCI registry, or a pull of one, that the registry or the image refused (ADR-0186).
    case imageTransfer(ImageTransferProblem)
    // A roaming store, or this Mac's place among its Macs and the keys they share (ADR-0260 point 26).
    case roaming(RoamingProblem)
    // A build without the official app's private package, which has no account (ADR-0164).
    case accountUnavailable
    case accountSignInFailed(AccountSignInProblem)
    // What this Mac had from the account holds until it runs out.
    case accountUnreachable
    // The login keychain is locked or would have to ask, as over SSH with nobody logged in at the Mac.
    case accountKeychainUnavailable
    // The Macs, by name, that hold all the account's places.
    case accountMacLimit([String])
    // A Mac whose activation file holds keeps its place until the file runs out.
    case accountMacHeldOffline(name: String, until: Date)
    case accountSignInRequired
    case accountFileRefused(AccountFileProblem)
}

public struct PermissionDenial: Codable, Hashable, Sendable {
    public enum Reason: Codable, Hashable, Sendable {
        // The session's profile leaves it out, whatever the person grants.
        case profile(AgentProfile)
        // Starting a spec file, passwords, settings, shares, answering questions and the like.
        case personOnly
        // The person set the machine to View Only for the client.
        case viewOnly
        // No process above `osmates agent` names the client, so no session holds its grants and lease (ADR-0143).
        case unidentifiedClient
        // The session's process exited; a command still running acts on nothing.
        case sessionEnded
    }

    public var operation: String
    public var reason: Reason

    public init(operation: String, reason: Reason) {
        self.operation = operation
        self.reason = reason
    }
}

public enum SpacePurpose: String, Codable, Hashable, Sendable {
    case creation
    // The disk's data is written again before the old image goes.
    case compaction
    // A save of the machine's memory, which writes up to all of it (ADR-0064).
    case memory
    // The room a Virtualization.framework machine keeps, without purgeable space, so that it does not pause at once,
    // and which every write of a machine takes anew after a clone or a snapshot (ADR-0073).
    case start
    case clone
    case snapshot
    // A disk's growth, as a new disk needs its whole size, and what the host writes for it (ADR-0088).
    case diskGrowth
    // A disk written into a file of the person's, on that file's volume (ADR-0147 point 9).
    case export
    // A copy of a machine's bundle on another volume, where its clones take their own room (ADR-0159).
    case move
    // The chunks a prefetch keeps in osmatesd's caches for a roaming machine's move here (ADR-0260 point 8).
    case prefetch

    // Of the space free now, which leaves out what macOS may purge.
    var isFree: Bool {
        switch self {
        case .start, .clone, .snapshot: true
        case .creation, .compaction, .memory, .diskGrowth, .export, .move, .prefetch: false
        }
    }
}

extension ServiceError {
    public static let displayChangedSize = ServiceError.controlFailed(
        "The display changed size while its elements were read; read them again.")

    // A tree without screen positions takes the size the display shows, which a machine without one cannot give.
    public static let elementsWithoutAScreen = ServiceError.controlFailed(
        "The guest's desktop gives its elements no screen positions, and the machine has no display to place them on.")

    public static let egressChangedMeanwhile = ServiceError.controlFailed(
        "The machine's network access changed while the change was on its way; make the change again.")
}

// What the guest said stays a guest piece of the explanation, so each surface marks it its way (ADR-0102).
extension ServiceError: HostTextConvertible {
    public var text: HostText {
        explanation.text
    }

    // An error OSMates made says so in its text; any other's words are of unknown origin and marked whole.
    public static func text(of error: any Error) -> HostText {
        switch error {
        case let convertible as any HostTextConvertible: convertible.text
        case is CancellationError: HostText(host: "The request was cancelled.")
        default: HostText(guest: String(describing: error))
        }
    }
}

extension ServiceError: CustomStringConvertible {
    public var description: String {
        explanation(worded: .english).description
    }

    // The audit trail records it, and the explanation gives it as its code (ADR-0130).
    public var caseName: String {
        encodedCase.rawValue
    }

    // The machine osmatesd answers for, and its system from osmatesd's record, where the agent's channel could name
    // neither (ADR-0104, ADR-0146).
    public func naming(_ machine: String, system: GuestOperatingSystem? = nil) -> ServiceError {
        switch self {
        case .guestNotSignedIn(nil, let user, let reason, let known, let loginScreen):
            .guestNotSignedIn(
                machine: machine, atScreen: user, reason: reason, system: known ?? system, loginScreen: loginScreen)
        case .guestScreenLocked(nil, let user, let known):
            .guestScreenLocked(machine: machine, user: user, system: known ?? system)
        case .guestPromptShows(nil, let user): .guestPromptShows(machine: machine, user: user)
        case .networkUnavailable(nil, let problem): .networkUnavailable(machine: machine, problem)
        case .frameOutdated(nil, let frame, let width, let height, let isResizing):
            .frameOutdated(machine: machine, frame: frame, width: width, height: height, isResizing: isResizing)
        default: self
        }
    }

    public var explanation: Explanation {
        explanation(in: .english)
    }

    public func explanation(in words: Wording) -> Explanation {
        var explanation = explanation(worded: words)
        explanation.code = caseName
        explanation.cause = .service(self)
        return explanation
    }

    private static func openAccess(_ machine: String, credentials: [String], in words: Wording) -> Explanation {
        guard credentials.count == 1 else {
            return words.explanation(
                problem: """
                    \(machine) has credentials granted (\(words.list(credentials))). With Open network access on Apple \
                    Virtualization, its connections wouldn't pass through OSMates and the credentials would stop working.
                    """,
                suggestion: "Revoke them in the machine's Settings > Agents first, then set Open.", kind: .wrongInput)
        }
        return words.explanation(
            problem: """
                \(machine) has a credential granted (\(words.list(credentials))). With Open network access on Apple \
                Virtualization, its connections wouldn't pass through OSMates and the credential would stop working.
                """,
            suggestion: "Revoke it in the machine's Settings > Agents first, then set Open.", kind: .wrongInput)
    }

    private static func loginScreenKeptKeys(
        _ machine: String, focus: LoginFocus, seconds: Int, in words: Wording
    ) -> Explanation {
        let bound = words.duration(.seconds(seconds))
        guard focus == .otherControl else {
            return words.explanation(
                problem: """
                    Nothing was typed: Windows' login screen on \(machine) did not give a text box the keyboard within \
                    \(bound).
                    """,
                suggestion: "Try again.", kind: .temporary)
        }
        return words.explanation(
            problem: """
                Nothing was typed: another control of Windows' login screen on \(machine) kept the keyboard for \
                \(bound), as the message that a password is incorrect does.
                """,
            suggestion: "Dismiss it at the machine's window or with keys, then type again.", kind: .temporary)
    }

    private static func fragmentedDiskWhileRunning(
        _ machine: String, extents: Int, step: FragmentedDiskStep, in words: Wording
    ) -> Explanation {
        let pieces = words.grouped(extents)
        let problem: String.LocalizationValue =
            switch step {
            case .snapshot:
                """
                A snapshot of \(machine) while Windows runs can stall it: its disk image is in \(pieces) pieces on the \
                Mac. After about 40 seconds Windows reports read errors, and it can stop with a blue screen.
                """
            case .clone:
                """
                A clone of \(machine) while Windows runs can stall it: its disk image is in \(pieces) pieces on the \
                Mac. After about 40 seconds Windows reports read errors, and it can stop with a blue screen.
                """
            case .deleteSnapshot:
                """
                Deleting a snapshot of \(machine) while Windows runs can stall it: its disk image is in \(pieces) \
                pieces on the Mac. After about 40 seconds Windows reports read errors, and it can stop with a blue \
                screen.
                """
            }
        return words.explanation(
            problem: problem, suggestion: "Shut it down and compact its disk first, or go ahead anyway.",
            actions: [.compactDisk(machine: machine), .goAheadWhileRunning(machine: machine, step)], kind: .temporary)
    }

    private static func insufficientSpace(
        needed: UInt64, available: UInt64, on volume: String, for purpose: SpacePurpose, in words: Wording
    ) -> Explanation {
        let free = words.fileSize(available)
        let use = words.fileSize(needed)
        let problem: String.LocalizationValue =
            switch purpose {
            case .creation:
                "\(volume) has \(free) free, and creating the machine takes about \(use)."
            case .compaction:
                "\(volume) has \(free) free, and compacting the disk needs about \(use) while it works."
            case .memory:
                "\(volume) has \(free) free, and saving the machine's memory needs up to \(use)."
            case .start:
                """
                \(volume) has \(free) free, not counting purgeable space, and starting the machine needs \(use) so \
                that it does not pause for room.
                """
            case .clone:
                """
                \(volume) has \(free) free, not counting purgeable space, and cloning the machine needs \(use), \
                since both machines' writes take new room after it.
                """
            case .snapshot:
                """
                \(volume) has \(free) free, not counting purgeable space, and a snapshot needs \(use), since the \
                machine's writes take new room after it.
                """
            case .diskGrowth:
                "\(volume) has \(free) free, and growing the machine's disk needs \(use)."
            case .export:
                "\(volume) has \(free) free, and exporting its disk needs \(use)."
            case .move:
                "\(volume) has \(free) free, and moving the machine there needs about \(use)."
            case .prefetch:
                "\(volume) has \(free) free, and prefetching the machine needs up to \(use)."
            }
        return words.explanation(
            problem: problem,
            suggestion: "Free \(words.fileSize(needed - min(needed, available))) on \(volume), then try again.")
    }

    private static func filled(
        _ volume: String, _ purpose: SpacePurpose, file: InstallationFileKind?
    ) -> String.LocalizationValue {
        switch purpose {
        case .creation where file == .machine: "\(volume) filled up while OSMates converted the machine's disk."
        case .creation where file == nil: "\(volume) filled up while OSMates downloaded the image."
        case .creation: "\(volume) filled up while OSMates copied the installation file."
        case .compaction: "\(volume) filled up while the disk was compacted."
        case .memory: "\(volume) filled up while the machine's memory was saved."
        case .start: "\(volume) filled up while the machine started."
        case .clone: "\(volume) filled up while the machine was cloned."
        case .snapshot: "\(volume) filled up while the snapshot was taken."
        case .diskGrowth: "\(volume) filled up while the machine's disk grew."
        case .export: "\(volume) filled up while its disk was exported."
        case .move: "\(volume) filled up while OSMates copied the machine there."
        case .prefetch: "\(volume) filled up while OSMates prefetched the machine."
        }
    }

    private static func stalled(
        machine: String, program: String, pid: UInt32?, silence: GuestSilence, capped: Bool, in words: Wording
    ) -> Explanation {
        let program =
            if let pid {
                words("\(program) may still run in the guest as PID \(String(pid)); OSMates no longer follows it.")
            } else {
                words("\(program) may have started in the guest; OSMates no longer follows it.")
            }
        guard !capped else {
            return words.said(
                """
                The guest agent of \(machine) has not answered for an hour, while the guest kept writing to its disks. \
                \(program)
                """)
        }
        return words.said(
            """
            The guest agent of \(machine) has not answered for \(words.duration(silence.agentSilentFor)), and the guest \
            has written nothing to its disks for \(words.duration(silence.quietFor)). \(program)
            """)
    }

    // The Mac's local time, as an agent's log has it.
    public static func clock(_ date: Date) -> String {
        date.formatted(
            Date.VerbatimFormatStyle(
                format:
                    "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\(second: .twoDigits)",
                timeZone: .current, calendar: Calendar(identifier: .gregorian)))
    }

    private static func workerLog(_ worker: Int32) -> String {
        "log show --last 10m --predicate 'processIdentifier == \(worker)'"
    }

    private static func nobodySignedIn(
        at machine: String?, agentSaid reason: String?, in words: Wording
    ) -> String.LocalizationValue {
        switch (machine, reason) {
        case (let machine?, nil): "Nobody is signed in at \(machine)'s screen."
        case (nil, nil): "Nobody is signed in at the guest's screen."
        case (let machine?, let reason?):
            """
            Nobody is signed in at \(machine)'s screen (the guest agent said \(words.guest(reason.clause))).
            """
        case (nil, let reason?):
            "Nobody is signed in at the guest's screen (the guest agent said \(words.guest(reason.clause)))."
        }
    }

    private static func frameOutdated(
        _ machine: String?, frame: String, size: String, isResizing: Bool
    ) -> String.LocalizationValue {
        switch (machine, isResizing) {
        case (let machine?, true):
            """
            \(machine)'s display is changing size, so points read from frame \(frame) may land elsewhere.
            """
        case (nil, true):
            "The machine's display is changing size, so points read from frame \(frame) may land elsewhere."
        case (let machine?, false):
            """
            \(machine)'s display is not as it was at frame \(frame): it has shown another size since, or the machine \
            started again. It shows \(size) now.
            """
        case (nil, false):
            """
            The machine's display is not as it was at frame \(frame): it has shown another size since, or the machine \
            started again. It shows \(size) now.
            """
        }
    }

    private static func workerNotAnswering(
        _ machine: String, call: String, after: Duration, worker: Int32?, isInput: Bool, in words: Wording
    ) -> Explanation {
        let time = words.duration(after)
        let problem: String.LocalizationValue =
            switch (worker.map(workerLog), isInput) {
            case (let log?, true):
                """
                The worker of \(machine) did not answer \(call) within \(time), and may still deliver it; its log: \(log).
                """
            case (let log?, false):
                "The worker of \(machine) did not answer \(call) within \(time); its log: \(log)."
            case (nil, true):
                "The worker of \(machine) did not answer \(call) within \(time), and may still deliver it."
            case (nil, false):
                "The worker of \(machine) did not answer \(call) within \(time)."
            }
        return words.said(problem)
    }

    // A network library machines name is theirs, with its record's settings when it has fixed addresses.
    private static func nameTaken(_ network: NetworkSpec, machines: [String], in words: Wording) -> Explanation {
        guard network.isPlain || !machines.isEmpty else {
            return words.explanation(
                problem: "“\(network.name)” runs with settings of its own, from a machine started from a spec file.",
                suggestion: "Give this network another name, or stop the machine that runs it.", kind: .wrongInput)
        }
        let kind = network.mode.label(in: words)
        let users = words.list(machines)
        let problem: String.LocalizationValue =
            switch machines.count {
            case 0: "“\(network.name)” is a \(kind) network that runs now."
            case 1: "“\(network.name)” is a \(kind) network, which \(users) uses."
            default: "“\(network.name)” is a \(kind) network, which \(users) use."
            }
        return words.explanation(
            problem: problem, suggestion: "Choose it as a \(kind) network, or give this network another name.",
            kind: .wrongInput)
    }

    private static func usbNotNow(_ machine: String, _ availability: USBAvailability, in words: Wording) -> Explanation
    {
        let problem: String.LocalizationValue =
            "\(machine) takes no USB device now. \(availability.sentence(in: words))"
        return switch availability {
        case .notRunning:
            words.explanation(
                problem: problem, actions: [.start(machine: machine, withoutNetwork: false, queue: false)],
                kind: .wrongInput)
        case .notNow, .ready:
            words.explanation(problem: problem, kind: .temporary)
        case .refused(let refusal):
            words.explanation(
                problem: problem, actions: refusal.waitsForRestart ? [.shutDown(machine: machine)] : [],
                kind: .wrongInput)
        case .unavailable, .needsMacOS:
            words.explanation(problem: problem)
        }
    }

    private static func nothingToStartFrom(
        _ machine: String, disc: String?, reason: DiscRefusal?, in words: Wording
    ) -> Explanation {
        let insert: [RecoveryAction] = [.insertDisc(machine: machine)]
        guard let disc, let reason else {
            let suggestion: String.LocalizationValue =
                if let disc {
                    "Insert \(disc), which it was made from, or another ISO to install from, then start it."
                } else {
                    "Insert the ISO to install from, then start it."
                }
            return words.explanation(
                problem: """
                    \(machine) has nothing to start from: its disk has no boot loader and its disc drive is empty.
                    """,
                suggestion: suggestion, actions: insert, kind: .wrongInput)
        }
        return words.explanation(
            problem: """
                \(machine) has nothing to start from: its disk has no boot loader, and the disc in its drive did not \
                open. \(reason.sentence(name: disc, in: words))
                """,
            suggestion: reason == .missing
                ? "Put it back, or insert another ISO to install from, then start it."
                : "Or insert another ISO to install from, then start it.",
            actions: insert, kind: reason.isTemporary ? .temporary : .wrongInput)
    }

    private static func discNotNow(_ machine: String, _ reason: DiscNotNow, in words: Wording) -> Explanation {
        switch reason {
        case .suspended:
            words.explanation(
                problem: "\(machine) is suspended, and its saved memory holds its disc drive as it was.",
                suggestion: "Start it, or start it from its disk, which discards its saved memory, to change its disc.",
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false), .startFromDisk(machine: machine),
                ],
                kind: .temporary)
        case .paused: words.waits("\(machine) is paused.", "Resume it, then change its disc.")
        case .starting: words.waits("\(machine) is starting.", "Wait until it runs, then change its disc.")
        case .stopping: words.waits("\(machine) is stopping.", "Wait until it is shut down, then change its disc.")
        case .creating: words.waits("\(machine) is being created, with its installation's discs.", "Wait for it.")
        case .fromSpecFile:
            words.explanation(
                problem: """
                    \(machine) runs from a spec file, which keeps no disc for its next start: its disc changes only \
                    while it runs.
                    """,
                suggestion: "Put the disc in its spec file's discDrives, or start it and insert the disc.",
                kind: .wrongInput)
        case .atStart:
            words.explanation(
                problem: """
                    \(machine) takes a disc at its start: a Linux machine without a display that started without \
                    one has no USB controller for it.
                    """,
                suggestion: "Shut it down, insert the disc, then start it.", actions: [.shutDown(machine: machine)],
                kind: .temporary)
        case .changing: words.waits("Another change of \(machine)'s disc is under way.", "Wait for it, then try again.")
        }
    }

    private static func templateRefused(_ machine: String, _ reason: TemplateRefusal, in words: Wording) -> Explanation
    {
        switch reason {
        case .running:
            words.explanation(
                problem: "\(machine) runs, and only a shut-down machine becomes a template.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: machine)])
        case .suspended:
            words.explanation(
                problem: "\(machine) is suspended, and a template keeps no saved memory.",
                suggestion: "Resume it and shut it down, or discard its saved memory, first.")
        case .temporary:
            words.explanation(
                problem: "\(machine) is temporary: it is deleted once it stops.",
                suggestion: "Make a template from a machine that stays.", kind: .wrongInput)
        case .owned:
            words.explanation(
                problem: "\(machine) belongs to a program on this Mac, and stops when that program exits.",
                suggestion: "Make a template from a machine no program owns.", kind: .wrongInput)
        case .roams:
            words.explanation(
                problem: "\(machine) moves between Macs, and a template stays on one.",
                suggestion: "Clone it into a machine that stays on this Mac, and make the template from that.",
                kind: .wrongInput)
        }
    }

    private static func recoveryRefused(_ machine: String, _ reason: RecoveryRefusal, in words: Wording) -> Explanation
    {
        switch reason {
        case .notMacOS(let system):
            words.explanation(
                problem: "\(machine) runs \(system.spoken), and only a macOS machine starts in macOS Recovery.",
                kind: .wrongInput)
        case .running:
            words.explanation(
                problem: "\(machine) runs, and only a shut-down machine starts in macOS Recovery.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: machine)])
        case .suspended:
            words.explanation(
                problem: """
                    \(machine) is suspended, with its memory saved, and only a shut-down machine starts in macOS \
                    Recovery.
                    """,
                suggestion: "Start it in macOS Recovery from its disk, which discards the saved memory.",
                actions: [.startFromDisk(machine: machine, inRecovery: true)])
        case .waitsForAgent:
            words.explanation(
                problem: """
                    \(machine)'s guest agent doesn't run in macOS Recovery, so a start there waits only until the \
                    machine runs.
                    """,
                kind: .wrongInput)
        }
    }

    // The guest's words in it stay guest pieces (ADR-0133).
    private static func explain(_ problem: MacOSUpdateProblem, of machine: String, in words: Wording) -> Explanation {
        switch problem {
        case .notMacOS, .temporary, .noSuchUpdate, .upgrade, .notASystemUpdate, .noAccount:
            words.explanation(stating: problem.text(machine: machine, in: words), kind: .wrongInput)
        case .noAgent:
            words.explanation(
                stating: problem.text(machine: machine, in: words),
                suggestion: "Wait for the machine to finish starting.",
                kind: .temporary)
        case .updating:
            words.explanation(
                stating: problem.text(machine: machine, in: words), suggestion: "Wait for that update to end.",
                kind: .temporary)
        case .versionUnknown, .listingFailed:
            words.explanation(
                stating: problem.text(machine: machine, in: words), suggestion: "Try again in a few minutes.",
                kind: .temporary)
        case .notSaved:
            words.explanation(
                stating: problem.text(machine: machine, in: words),
                suggestion: "Try again once the machine can be saved.")
        case .installFailed:
            words.explanation(stating: problem.text(machine: machine, in: words))
        }
    }

    // The guest's words in it stay guest pieces; each says what changed and the person's way on (ADR-0172).
    private static func explain(_ problem: FirmwareUpdateProblem, of machine: String, in words: Wording) -> Explanation
    {
        let text = problem.text(machine: machine, in: words)
        switch problem {
        case .notWindowsOnTheEngine, .temporary, .codeSize, .storeLayout:
            return words.explanation(stating: text, kind: .wrongInput)
        case .running:
            return words.explanation(stating: text, actions: [.shutDown(machine: machine)], kind: .wrongInput)
        case .updating:
            return words.explanation(stating: text, suggestion: "Wait for that update to end.", kind: .temporary)
        case .notSaved:
            return words.explanation(stating: text, suggestion: "Try again once the machine can be saved.")
        case .agentSilent:
            return words.explanation(
                stating: text,
                suggestion: """
                    If BitLocker protects C:, start the machine, suspend BitLocker in Windows (Control Panel, \
                    BitLocker Drive Encryption, Suspend protection) and shut Windows down before an update without \
                    asking Windows, or Windows asks for its 48-digit recovery key at the next start.
                    """,
                actions: [
                    .updateFirmwareWithoutAgent(machine: machine),
                    .start(machine: machine, withoutNetwork: false, queue: false),
                ])
        case .stopCode:
            return words.explanation(
                stating: text,
                suggestion: "Start the machine and let Windows recover from its stop code, then update again.",
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false),
                    .updateFirmwareWithoutAgent(machine: machine),
                ])
        case .preBootScreen:
            return words.explanation(
                stating: text,
                suggestion: """
                    Start the machine and unlock the drive, suspend BitLocker in Windows (Control Panel, BitLocker \
                    Drive Encryption, Suspend protection), shut Windows down, then update without asking Windows.
                    """,
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false),
                    .updateFirmwareWithoutAgent(machine: machine),
                ])
        case .notSuspended:
            return words.explanation(
                stating: text,
                suggestion: "Suspend BitLocker in Windows and shut it down, then update without asking Windows.",
                actions: [
                    .start(machine: machine, withoutNetwork: false, queue: false),
                    .updateFirmwareWithoutAgent(machine: machine),
                ])
        case .didNotBoot(let snapshot, _):
            return words.explanation(
                stating: text,
                suggestion: """
                    Revert to that snapshot, which has the old firmware. A recovery key saved to a Microsoft \
                    account is at aka.ms/myrecoverykey.
                    """,
                actions: [
                    .revert(machine: machine, snapshot: snapshot),
                    .start(machine: machine, withoutNetwork: false, queue: false),
                ])
        case .notResumed:
            return words.explanation(
                stating: text,
                suggestion: """
                    Start the machine and resume BitLocker in Windows (Control Panel, BitLocker Drive Encryption, \
                    Resume protection).
                    """,
                actions: [.start(machine: machine, withoutNetwork: false, queue: false)])
        case .notFinished(let snapshot, let updated, let suspended, _):
            let start = RecoveryAction.start(machine: machine, withoutNetwork: false, queue: false)
            return words.explanation(
                stating: text,
                suggestion: suspended
                    ? """
                    Start the machine: Windows resumes BitLocker at that start by itself. If it still says \
                    protection is suspended, resume it in Windows (Control Panel, BitLocker Drive Encryption, \
                    Resume protection).
                    """ : nil,
                actions: (suspended || updated ? [start] : [])
                    + (updated ? [.revert(machine: machine, snapshot: snapshot)] : []))
        }
    }

    // Problem and suggestion apart; neither names an OSMates command, flag, tool or argument (ADR-0104 point 2). A
    // reason that may be the guest agent's, or wraps an error of unknown origin, is a guest piece whoever wrote it
    // (ADR-0102).
    private func explanation(worded words: Wording) -> Explanation {
        switch self {
        case .invalidSpecification(let reason):
            words.said("The virtual machine specification is invalid: \(words.reason(reason))")
        case .alreadyRunning(let name):
            words.said("\(name) is already running.")
        case .unknownMachine(let id):
            words.said("There is no virtual machine \(id.description).")
        case .workerNotReady(let name):
            words.waits("\(name) is still starting.", "Try again in a moment.")
        case .machineStopping(let name):
            words.said("\(name) is stopping.")
        case .machinePaused(let name, let detail, let reason):
            words.waits(
                "\(name) is paused: \(reason?.description(in: words) ?? words.clause(detail)).",
                Self.whilePaused(reason))
        case .notPausedByPerson(let name, let reason):
            words.said("\(name) cannot resume while \(reason.description(in: words)).")
        case .notPaused(let name):
            words.said("\(name) is not paused.")
        case .networkUnavailable(let machine, let problem):
            problem.explanation(machine: machine, in: words)
        case .previousWorkerRunning(let name, let worker):
            words.waits(
                "The worker of \(name)'s last run (process \(worker)) has not ended yet.", "Try again in a moment.")
        case .launchFailed(let reason):
            words.said("The worker could not be launched: \(words.reason(reason))")
        case .installationFailed(let reason):
            words.said("The installation failed: \(words.reason(reason))")
        case .displayUnavailable(let name):
            words.said("\(name) has no display.")
        case .invalidInput(let reason):
            words.said("The input is invalid: \(words.reason(reason))")
        case .controlFailed(let reason):
            words.said("The worker could not carry out the request: \(words.reason(reason, unknownOrigin: true))")
        case .unknownImage(let image):
            words.explanation(
                problem: "There is no image named \"\(image)\".",
                suggestion: "Give one of OSMates' images, the path of an arm64 disk image, or its https URL.",
                actions: [.listImages])
        case .noSuchMachine(let name):
            words.said("There is no machine with the name, host name or identifier \"\(name)\".")
        case .machineExists(let name):
            words.explanation(
                problem: "Another machine is named \"\(name)\".", suggestion: "Choose a different name.",
                kind: .wrongInput)
        case .invalidMachineName(let problem):
            Explanation(problem: problem.description(in: words), kind: .wrongInput)
        case .ambiguousMachine(let reference, let matches):
            words.explanation(
                problem: """
                    "\(reference)" names \(matches.count) machines: \
                    \(words.list(matches.map { $0.described(in: words) })).
                    """,
                suggestion: "Name one by its identifier.", kind: .wrongInput)
        case .machineRunning(let name):
            words.explanation(problem: "\(name) is running.", suggestion: "Stop it first.")
        case .machineNotRunning(let name):
            words.explanation(
                problem: "\(name) is not running.", suggestion: "Start it first.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false)])
        case .imageUnavailable(let reason):
            words.said("The image is unavailable: \(words.reason(reason))")
        case .storageFailed(let reason):
            words.said("The machine's files could not be changed: \(words.reason(reason))")
        case .noSuchSnapshot(let name):
            words.said("There is no snapshot named \"\(name)\".")
        case .snapshotFailed(let reason):
            words.said("The snapshot could not be taken: \(words.reason(reason))")
        case .memoryNotSaved(let name, let reason):
            words.explanation(
                problem: "\(name)'s memory cannot be saved: \(words.clause(reason)).",
                suggestion: "A snapshot without memory can be taken.", actions: [.snapshotWithoutMemory(machine: name)])
        case .invalidGuestRequest(let reason):
            words.said("The request to the guest is invalid: \(reason)")
        case .guestAgentUnavailable(let reason):
            words.said("The guest agent is unavailable: \(words.reason(reason, unknownOrigin: true))")
        case .guestRequestFailed(let reason):
            words.said("The guest could not carry out the request: \(words.guest(reason))")
        case .guestAgentBusy(let reason):
            words.waits("The guest agent is busy: \(words.guest(reason))")
        case .noSuchGuestProcess(let process):
            words.said(
                """
                The guest has no process \(words.guest(process)); it ended and was released, or the guest \
                restarted.
                """)
        case .guestInputClosed:
            words.said("The program no longer reads its input.")
        case .guestOutputDiscarded(let available):
            words.said("That output was already read and discarded; it is available from offset \(available).")
        case .guestFeatureUnavailable(let reason):
            words.said("The guest cannot do that: \(words.guest(words.reason(reason)))")
        // `vm sign-in` refuses a Linux guest, whose desktop signs in by itself at its start (ADR-0136): a login screen
        // stays until someone signs in or a restart, and is Debian's lock screen too. Nobody yet is most often the
        // seconds before the autologin.
        case .guestNotSignedIn(let machine, nil, let reason, .linux, true):
            words.explanation(
                problem: Self.nobodySignedIn(at: machine, agentSaid: reason, in: words),
                suggestion: """
                    Sign in at the machine's window, or restart it: its desktop signs in by itself when it starts.
                    """)
        case .guestNotSignedIn(let machine, nil, let reason, .linux, false):
            words.explanation(
                problem: Self.nobodySignedIn(at: machine, agentSaid: reason, in: words),
                suggestion: """
                    Try again in a few seconds: its desktop signs in by itself once the machine has started. \
                    Restart the machine if nobody signs in.
                    """,
                kind: .temporary)
        case .guestNotSignedIn(let machine, nil, let reason, _, _):
            words.explanation(
                problem: Self.nobodySignedIn(at: machine, agentSaid: reason, in: words), suggestion: "Sign in first.",
                actions: machine.map { [.signIn(machine: $0, locked: false)] } ?? [])
        case .guestNotSignedIn(let machine, let user?, _, _, _):
            words.explanation(
                problem: machine.map {
                    """
                    Another account than the one the program names is signed in at \($0)'s screen: \(words.guest(user)).
                    """
                } ?? """
                    Another account than the one the program names is signed in at the guest's screen: \
                    \(words.guest(user)).
                    """,
                suggestion: "Name the account signed in, or sign in as the program's at the machine's window.")
        case .guestScreenLocked(let machine, let user, let system):
            words.explanation(
                problem: machine.map {
                    """
                    \($0)'s screen is locked with \(words.guest(user)) signed in, and the guest refuses the request until \
                    it is unlocked.
                    """
                } ?? """
                    The guest's screen is locked with \(words.guest(user)) signed in, and the guest refuses the request \
                    until it is unlocked.
                    """,
                suggestion: system == .linux ? "Unlock it at the machine's window." : "Sign in to unlock it.",
                actions: system == .linux ? [] : machine.map { [.signIn(machine: $0, locked: true)] } ?? [])
        case .guestPromptShows(let machine, let user):
            words.explanation(
                problem: machine.map {
                    """
                    A User Account Control prompt shows at \($0)'s screen, which no program of the signed-in account, \
                    \(words.guest(user)), can read.
                    """
                } ?? """
                    A User Account Control prompt shows at the guest's screen, which no program of the signed-in \
                    account, \(words.guest(user)), can read.
                    """,
                suggestion: "Answer it at the machine's window, or with keys.")
        case .loginScreenKeptKeys(let machine, let focus, let seconds):
            Self.loginScreenKeptKeys(machine, focus: focus, seconds: seconds, in: words)
        case .guestAccessibilityNotAllowed(let pane):
            words.explanation(
                problem: "macOS in this machine has not allowed OSMates Agent to use accessibility features.",
                suggestion: """
                    A person at the machine's window allows it once: in macOS's request if it shows, otherwise in \
                    \(MacAccessibilityPane.path(of: pane)), by turning on OSMates Agent. Clones of the machine keep \
                    it.
                    """)
        case .staleElement(let ref, let reason):
            words.explanation(
                problem: """
                    Element \(ref) is no longer in the guest's accessibility tree: \(words.guest(reason.clause)).
                    """,
                suggestion: "Read the elements again.")
        case .noSuchElementRead(let read):
            words.explanation(
                problem: """
                    Element read \(read) cannot be compared with: a machine keeps its last \
                    \(AccessibilityReadLimits.kept) element reads, each for the session that made it, until 10 \
                    minutes pass without an element request, its display changes size or its guest agent connects \
                    again.
                    """,
                suggestion: "Read the elements again without naming an earlier read.")
        case .noSuchJob(let job):
            words.said("There is no job \(job); jobs are kept for an hour after they end, and until osmatesd restarts.")
        case .jobCancelled(let job):
            words.said("Job \(job.description) was cancelled.")
        case .noSuchRecording(let recording):
            words.said("There is no recording \(recording); each is kept 14 days.")
        case .noPassword(let machine):
            words.explanation(
                problem: "OSMates has no password for \(machine).",
                suggestion: "Give OSMates the password of the machine's account.",
                actions: [.setPassword(machine: machine)])
        case .clipboardChanged:
            words.explanation(problem: "The guest's clipboard changed while it was read.", suggestion: "Read it again.")
        case .clipboardLeftOut(let reason):
            Explanation(problem: reason.text(in: words))
        case .clipboardWithheld(let reason):
            words.said("The guest's clipboard holds \(reason), which OSMates does not read to agents or the CLI.")
        case .clipboardNotOnThisGuest(let reason):
            Explanation(problem: reason.text(in: words))
        case .shortcutsNotOnThisGuest(let reason):
            Explanation(problem: reason.text(in: words))
        case .soundNotOnThisMachine(let reason):
            Explanation(problem: reason.text(in: words))
        case .videoRefused(let reason):
            words.said("The machine's display cannot be recorded as a video: \(words.reason(reason))")
        case .invalidShare(let reason):
            Explanation(problem: reason.text(in: words))
        case .shareUnavailable(let reason):
            words.said("The share is unavailable: \(words.reason(reason))")
        case .insufficientSpace(let needed, let available, let volume, let purpose):
            Self.insufficientSpace(needed: needed, available: available, on: volume, for: purpose, in: words)
        case .creationExists(let name, interrupted: true):
            words.explanation(
                problem: "\(name) was being created when it stopped.", suggestion: "Resume it, or delete it.",
                actions: [.resumeCreation(name: name, file: nil), .delete(name: name)])
        case .creationExists(let name, interrupted: false):
            words.explanation(problem: "\(name) is being created.", suggestion: "Wait for it, or stop creating it.")
        case .installationFileNeeded(let file, let creation, let kind):
            words.explanation(
                problem:
                    """
                    osmatesd needs \(file) again: it stopped while it read the file, or the image cache lost \
                    what it unpacked.
                    """,
                suggestion: "Hand the file over again to resume.",
                actions: [.resumeCreation(name: creation, file: kind ?? .iso)])
        case .imageChecksumRequired(let offered):
            words.explanation(
                stating: HostText(
                    host: MachineRequestProblem(.image, .checksumRequired(offered: offered)).description(in: words)),
                kind: .wrongInput)
        case .unsupportedImage(let problem):
            words.explanation(
                problem: "The disk image cannot make a machine. \(problem.description(in: words))", kind: .wrongInput)
        case .imageChanged(let name):
            words.explanation(
                problem: "\(name) changed while OSMates read it.",
                suggestion: "Hand it over again once nothing writes to it.", kind: .wrongInput)
        case .guestAgentNeverAnswered(let machine, let system, let imported):
            words.said(
                "\(machine): \(imported ? AgentDisc.neverAnsweredHint(for: system, in: words) : CloudInitSeed.neverAnsweredHint(in: words))"
            )
        case .importRefused(let problem):
            problem.explanation(in: words)
        case .exportRefused(let problem):
            problem.explanation(in: words)
        case .invalidEgressRule(let rule, let reason):
            words.explanation(
                problem: "\(rule) is not an egress rule: \(reason.clause).",
                suggestion: "Write it as [tcp |udp ]destination[:ports], as example.com or tcp host:8080.",
                kind: .wrongInput)
        case .noEgressLog(let machine):
            words.explanation(
                problem: """
                    \(machine) has no egress log: OSMates keeps one only while a machine's network access is \
                    limited.
                    """,
                kind: .wrongInput)
        case .egressAllowlistNeedsSpec(let machine):
            words.explanation(
                problem: """
                    \(machine) runs from a spec file outside OSMates' filter, and an allowlist takes a restart that \
                    only its spec file can give it.
                    """,
                suggestion:
                    "Put egress in its spec file and start \(machine) again to limit it to allowed destinations.",
                kind: .wrongInput)
        case .machineRequestRefused(let problem):
            Explanation(problem: problem.description(in: words), kind: .wrongInput)
        case .networkNameTaken(let network, let machines):
            Self.nameTaken(network, machines: machines, in: words)
        case .fixedAddressRefused(let refusal):
            refusal.explanation(in: words)
        case .fragmentedDiskWhileRunning(let machine, let extents, let step):
            Self.fragmentedDiskWhileRunning(machine, extents: extents, step: step, in: words)
        case .discHeldByGuest(let machine, let disc, let system, let change):
            words.explanation(
                problem: """
                    \(machine)'s guest holds \(disc) in drive \(change.drive) and did not let it go within \
                    \(words.duration(DiscDrive.guestWait)).
                    """,
                suggestion: system == .windows
                    ? """
                    Eject it in Windows, or close what reads it, then try again; or take it out anyway, as a program \
                    reading it then loses it.
                    """
                    : """
                    Unmount it in the guest, then try again; or take it out anyway, as a program reading it then loses \
                    it.
                    """,
                actions: [.changeDiscAnyway(machine: machine, change.forced)], kind: .temporary)
        case .discUnavailable(let disc, let reason):
            Explanation(
                problem: reason.sentence(name: disc, in: words), kind: reason.isTemporary ? .temporary : .wrongInput)
        case .discNotNow(let machine, let reason):
            Self.discNotNow(machine, reason, in: words)
        case .noDiscDrive(let machine, let drive, let required):
            words.explanation(
                problem: required
                    ? "Drive \(drive) of \(machine) holds OSMates' own disc, which stays in."
                    : "\(machine) has no disc drive \(drive).",
                kind: .wrongInput)
        case .nothingToStartFrom(let machine, let disc, let reason):
            Self.nothingToStartFrom(machine, disc: disc, reason: reason, in: words)
        case .usbDeviceRefused(let machine, let device, let reason, let remembered):
            words.explanation(
                problem: "\(machine) does not take \(device): \(reason.reason(in: words).clause).",
                suggestion: remembered
                    ? """
                    It remembers \(device) now: shut it down and start it again, and the device goes in once it \
                    runs.
                    """ : nil,
                actions: remembered ? [.shutDown(machine: machine)] : [], kind: .wrongInput)
        case .usbDeviceNotAttached(let machine, let device, let reason):
            words.explanation(
                problem: "\(device) did not go into \(machine): \(reason.reason(in: words).clause).",
                kind: reason == .inUse || reason == .notReady ? .temporary : .failed)
        case .noSuchUSBDevice(let device, let given):
            words.explanation(
                problem: given.isEmpty
                    ? "No USB device is given to OSMates, so \(device) is not there."
                    : """
                    \(device) is not among the USB devices given to OSMates: \(given.joined(separator: ", ")).
                    """,
                suggestion: USBDeviceListing.accessories, kind: .wrongInput)
        case .usbDeviceNotRemembered(let machine, let device, let remembered):
            words.explanation(
                problem: remembered.isEmpty
                    ? "\(machine) has no USB device \(device), and remembers none."
                    : """
                    \(machine) has no USB device \(device) attached or remembered; it remembers \
                    \(remembered.joined(separator: ", ")).
                    """,
                kind: .wrongInput)
        case .ambiguousUSBDevice(let device, let serials):
            words.explanation(
                problem: "\(serials.count) devices given to OSMates are \(device).",
                suggestion: """
                    Name one by its serial: \
                    \(words.list(serials.map { $0.isEmpty ? words("none") : $0 })).
                    """,
                kind: .wrongInput)
        case .usbNotNow(let machine, let availability):
            Self.usbNotNow(machine, availability, in: words)
        case .machineOffline(let machine, let volume, .unreadable):
            words.explanation(
                problem: "\(machine) is on \(volume), whose OSMates Machines folder can't be read.",
                suggestion: VolumeRefusal.unreadable.suggestion, kind: .temporary)
        case .machineOffline(let machine, let volume, _):
            words.explanation(
                problem: "\(machine) is on \(volume), which isn't attached.",
                suggestion: "Attach \(volume) to use \(machine).", kind: .temporary)
        case .volumeRefused(let problem):
            problem.explanation(in: words)
        case .machineBeingMoved(let name, let job):
            words.waits("\(name) is moving to another volume (job \(job.description)).", "Wait for it, or cancel it.")
        case .imageCacheRefused(let problem):
            problem.explanation(in: words)
        case .machineIsTemplate(let name):
            words.explanation(
                problem: """
                    \(name) is a template, which never starts or changes: the machines made from it share its disk.
                    """,
                suggestion: "Make a machine from it and use that, or turn \(name) back into a machine first.",
                kind: .wrongInput)
        case .templateRefused(let name, let reason):
            Self.templateRefused(name, reason, in: words)
        case .notATemplate(let name):
            words.explanation(problem: "\(name) is not a template.", kind: .wrongInput)
        case .imageTransfer(let problem):
            problem.explanation(in: words)
        case .roaming(let problem):
            problem.explanation(in: words)
        case .macOSUpdate(let machine, let problem):
            Self.explain(problem, of: machine, in: words)
        case .firmwareUpdate(let machine, let problem):
            Self.explain(problem, of: machine, in: words)
        case .identifierNotKept(let name, .notMacOS):
            words.explanation(
                problem: "\(name) isn't a macOS machine: only a macOS clone keeps its source's machine identifier.",
                suggestion: "Clone it with a new identifier.", kind: .wrongInput)
        case .identifierNotKept(let name, .notMadeYet):
            words.explanation(
                problem: "\(name) has no machine identifier yet: its first start makes one.",
                suggestion: "Start \(name) once and shut it down, then clone it.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false)], kind: .wrongInput)
        case .tpmKeyUnavailable(let name):
            words.explanation(
                problem: """
                    \(name)'s TPM keeps its state sealed with a key this Mac can't open, as when the machine came \
                    from another Mac or a backup.
                    """,
                suggestion: """
                    Add this Mac with the recovery key that covers \(name), or give it a new TPM: BitLocker then \
                    asks for its own recovery key, and Windows Hello and passkeys are set up again.
                    """,
                actions: [.authorize(machine: name, .recoveryKey), .authorize(machine: name, .newTPM)],
                kind: .failed)
        case .tpmStateMissing(let name):
            words.explanation(
                problem: """
                    \(name)'s TPM state is missing. Its state is sealed, so it never starts with a new TPM unasked.
                    """,
                suggestion: """
                    Revert \(name) to a snapshot, or give it a new TPM, which loses the keys Windows kept in it, \
                    such as BitLocker's and Windows Hello's.
                    """,
                actions: [.authorize(machine: name, .newTPM)], kind: .failed)
        case .tpmChoiceRequired(let name, let clone):
            words.explanation(
                problem: "\(name) has a TPM: say whether its clone gets a copy of it or a new one.",
                suggestion: """
                    A copy has the same TPM state, so the clone's guest sees the same TPM, and the clone holds \
                    every secret of \(name)'s TPM. A new TPM asks for BitLocker's recovery key where BitLocker is \
                    on, and Windows Hello is set up again.
                    """,
                actions: [
                    .cloneWithTPM(machine: name, clone: clone, .copy),
                    .cloneWithTPM(machine: name, clone: clone, .replace),
                ], kind: .wrongInput)
        case .recoveryKeyRefused(let name):
            words.explanation(
                problem: "That recovery key doesn't open \(name)'s key protector.",
                suggestion: "Check the key you typed, or use the one that covered \(name) on the Mac it came from.",
                kind: .wrongInput)
        case .machineIdentifierInUse(let name, let running):
            words.explanation(
                problem: """
                    \(name) can't start while \(running) runs: they have the same machine identifier, and a second \
                    copy running at once would get a new identity.
                    """,
                suggestion: "Shut down \(running), then start \(name).", actions: [.shutDown(machine: running)],
                kind: .temporary)
        case .noAgentTemplate:
            words.explanation(
                problem: "There is no template for agents yet, which a machine is cloned from when no source is named.",
                suggestion: """
                    Name a machine to clone, or ask the person to make it: their first run that names no machine \
                    makes it, in about a minute.
                    """,
                kind: .wrongInput)
        case .noContainerTemplate(let image):
            words.explanation(
                problem: "OSMates has no template of \(image) yet.",
                suggestion: "Run a program on the image first, which makes it.", kind: .wrongInput)
        case .sourceAndContainerImage:
            words.explanation(
                problem: "Name a machine to clone or a container image, not both.", suggestion: nil, kind: .wrongInput)
        case .agentSandbox(let machine, let refused):
            words.explanation(
                stating: HostText(host: refused.sentence(of: machine, in: words)),
                suggestion: """
                    Clone the machine it came from without the agent-sandbox preset for a machine that can.
                    """,
                kind: .wrongInput)
        case .managedByOrganization(let refusal):
            words.explanation(
                stating: HostText(host: refusal.description(in: words)),
                suggestion: "Ask your organization's administrator, who sets it in a configuration profile.")
        case .noSuchCredential(let name):
            words.explanation(problem: "There is no credential named \"\(name)\".", kind: .wrongInput)
        case .credentialExists(let name):
            words.explanation(
                problem: "A credential named \"\(name)\" already exists.",
                suggestion: "Choose another name, or change that credential.", kind: .wrongInput)
        case .invalidCredential(let reason):
            Explanation(problem: reason.text(in: words), kind: .wrongInput)
        case .credentialNotGranted(let credential, let machine):
            words.explanation(problem: "Credential \"\(credential)\" is not granted to \(machine).", kind: .wrongInput)
        case .credentialKeychainFailed(let reason):
            words.said("The Keychain refused the credential: \(reason)")
        case .credentialNeedsAllowlist(let machine):
            words.explanation(
                problem: """
                    \(machine) has Open network access on Apple Virtualization, where its connections don't pass \
                    through OSMates, so no credential works there.
                    """,
                suggestion:
                    """
                    Set its network access to Allowed Destinations Only, allowing the credential's hosts, then \
                    grant the credential again.
                    """,
                kind: .wrongInput)
        case .credentialHostNotAllowed(let host, let machine):
            words.explanation(
                problem: "\(machine)'s network access doesn't allow \(host), where the credential goes.",
                suggestion: "Allow \(host) in its network access, then try again.", kind: .wrongInput)
        case .openAccessWithCredentials(let machine, let credentials):
            Self.openAccess(machine, credentials: credentials, in: words)
        case .credentialsStillGranted(let machine):
            words.explanation(
                problem: "\(machine) still has credentials granted, which need the authority in its trust.",
                suggestion: "Revoke them first, then remove the authority.", kind: .wrongInput)
        case .credentialTrustUnavailable(let machine, let reason):
            words.said("\(machine) can't trust OSMates' credential authority: \(words.guest(reason))")
        case .mediaUnreadable(let reason):
            words.said("The installation file cannot be read: \(reason)")
        case .diskBeingCompacted(let name, let job):
            words.waits("\(name)'s disk is being compacted (job \(job.description)).", "Wait for it, or cancel it.")
        case .machineBeingReverted(let name):
            words.waits("\(name) is being reverted to a snapshot.", "Wait for it.")
        case .machineBeingDeleted(let name):
            words.said("\(name) is being deleted.")
        case .compactingRunningMachine(let name):
            words.explanation(
                problem: "\(name) runs, and a disk is compacted only while its machine is stopped.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: name)])
        case .diskNotGrowable(let name, let error):
            Explanation(problem: error.description(of: name, in: words))
        case .diskGrowsWhileStopped(let name):
            words.explanation(
                problem: "\(name) runs, and a disk grows only while its machine is stopped.",
                suggestion: "Shut it down first.", actions: [.shutDown(machine: name)])
        case .diskBeingGrown(let name, let job):
            words.waits("\(name)'s disk is growing (job \(job.description)).", "Wait for it, or cancel it.")
        case .diskLayoutNotGrowable(let name, let reason):
            words.said("\(name)'s disk cannot grow: \(words.clause(reason)).")
        case .diskGrowthNeedsClones(let name, let volume):
            words.said("\(name)'s disk grows only on a volume that can clone files, and \(volume) cannot.")
        case .installationEnded(let reason):
            words.said("osmatesd does not take the installation back: \(words.clause(reason)).")
        case .sshUnavailable(let reason):
            Explanation(problem: reason.text(in: words))
        case .guestAgentSilent(let silence):
            Explanation(problem: silence.text(in: words), kind: .temporary)
        case .guestAgentStalled(let machine, let program, let pid, let silence, let capped):
            Self.stalled(
                machine: machine, program: program, pid: pid, silence: silence, capped: capped, in: words)
        // OSMates words it from what it saw of the guest, and the program's name is the caller's, but the case does not
        // say whose words its reason holds.
        case .guestProcessLost(let reason):
            Explanation(problem: HostText(guest: reason))
        case .displayNotDrawn(let reason):
            Explanation(problem: reason.text(in: words))
        case .frameOutdated(let machine, let frame, let width, let height, let isResizing):
            words.explanation(
                problem: Self.frameOutdated(
                    machine, frame: String(describing: frame), size: "\(width) x \(height)", isResizing: isResizing),
                suggestion: "Take a new screenshot and read the coordinates from it.",
                actions: machine.map { [.captureScreen(machine: $0)] } ?? [], kind: .wrongInput)
        case .workerNotAnswering(let machine, let call, let after, let worker, let isInput):
            Self.workerNotAnswering(machine, call: call, after: after, worker: worker, isInput: isInput, in: words)
        case .inputNotSent(let machine, let unanswered, let worker):
            words.said(
                worker.map {
                    """
                    The worker of \(machine) has not answered an earlier input for \(words.duration(unanswered)), so \
                    this input was not sent; its log: \(Self.workerLog($0)).
                    """
                } ?? """
                    The worker of \(machine) has not answered an earlier input for \(words.duration(unanswered)), so \
                    this input was not sent.
                    """)
        case .invalidForward(let reason):
            Explanation(problem: reason.text(in: words))
        case .forwardUnavailable(.forwarding(let problem)):
            Explanation(problem: HostText(host: problem.description(in: words) + "."))
        case .forwardUnavailable(let reason):
            Explanation(problem: reason.text(in: words, unknownOrigin: true))
        case .guestConnectFailed(let failure, let reason):
            words.said("The guest agent could not connect (\(failure.rawValue)): \(words.guest(reason))")
        case .noSuchGuestTunnel(let reason):
            words.said(
                """
                The guest agent no longer holds the tunnel and says \(words.guest(reason.clause)): it or the \
                guest restarted, or its memory was restored.
                """)
        case .sshHostKeyChanged(let name):
            words.explanation(
                problem: "The host key of \(name) is not the one pinned at its first connection, so ssh refuses it.",
                suggestion: """
                    If the guest's keys were made again, as by a revert to a snapshot from before they were, accept \
                    its new key.
                    """,
                actions: [.renewHostKey(machine: name)])
        case .sshHostKeysUnreadable(let name, let reason):
            words.explanation(
                problem: "The host keys pinned for \(name) cannot be read, so ssh is refused: \(reason.clause).",
                suggestion: "Accept the keys its guest reports now as its new host key.",
                actions: [.renewHostKey(machine: name)])
        case .settingOutOfRange(let reason):
            Explanation(problem: reason.text(in: words))
        case .settingNeedsStoppedMachine(let name):
            words.explanation(
                problem:
                    """
                    \(name)'s processors, memory, processor name, network, Rosetta, 3D acceleration and Secure \
                    Boot change only while it is shut down.
                    """,
                suggestion: "Shut it down first.", actions: [.shutDown(machine: name)])
        case .ambiguousSnapshot(let name, let ids):
            words.said(
                """
                \(ids.count) snapshots are named "\(name)"; name one by its identifier: \
                \(ids.map(\.uuidString).joined(separator: ", ")).
                """)
        case .snapshotNameInUse(let name):
            words.said("A snapshot of this machine is named \"\(name)\" already.")
        case .sessionSnapshotChanged(let machine, let latest):
            words.explanation(
                problem: """
                    Nothing was undone: \(machine)'s latest agent session snapshot is now “\(latest)”, not the one \
                    you confirmed.
                    """,
                suggestion: "Undo the session again to go back to “\(latest)”.", kind: .wrongInput)
        case .workspaceRefused(let reason):
            Explanation(problem: reason.text(in: words, unknownOrigin: true))
        case .noWorkspace(let name):
            words.explanation(
                problem: "\(name) has no workspace.", suggestion: "Copy one in first.",
                actions: [.pushWorkspace(machine: name)])
        case .gitUnavailable:
            words.explanation(
                problem: "The folder is a git work tree, and this Mac has no git.",
                suggestion: "Install the Command Line Tools with xcode-select --install, or Xcode.")
        case .machineSuspended(let name):
            words.explanation(
                problem: "\(name) is suspended, with its memory saved.",
                suggestion: "A start resumes it; a start from its disk discards the saved memory.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false), .startFromDisk(machine: name)])
        case .recoveryRefused(let name, let reason):
            Self.recoveryRefused(name, reason, in: words)
        case .cannotSuspend(let name, let reason):
            words.said("\(name) cannot be suspended: \(words.clause(reason)).")
        case .suspensionUnreadable(let name, let reason):
            words.explanation(
                problem: "\(name) is suspended, but its saved memory cannot be resumed: \(words.clause(reason)).",
                suggestion: "Start it from its disk, which discards the saved memory.",
                actions: [.startFromDisk(machine: name)])
        case .suspensionNotRestored(let name, let engine, let savedOn?, let runningOn?, let reason)
        where savedOn != runningOn:
            words.explanation(
                problem: engine == .virtualization
                    ? """
                    \(name) stays suspended: its saved memory did not load (\(words.clause(reason))). It was saved on \
                    macOS \(savedOn), and this Mac now runs \(runningOn); Apple Virtualization does not load memory \
                    saved before some updates.
                    """
                    : """
                    \(name) stays suspended: its saved memory did not load (\(words.clause(reason))). It was saved on \
                    macOS \(savedOn), and this Mac now runs \(runningOn); memory saved before some macOS updates may \
                    not load.
                    """,
                suggestion: "Start it from its disk, which discards the saved memory.",
                actions: [.startFromDisk(machine: name)])
        case .suspensionNotRestored(let name, _, _, _, let reason):
            words.explanation(
                problem: "\(name) stays suspended: its saved memory did not load (\(words.clause(reason))).",
                suggestion: "Start it again, or start it from its disk, which discards the saved memory.",
                actions: [.start(machine: name, withoutNetwork: false, queue: false), .startFromDisk(machine: name)])
        case .hardwareModelUnsupported(let name, let installedOn, let runningOn):
            Self.unsupportedModel(name, installedOn: installedOn, runningOn: runningOn, in: words)
        case .rosettaNotOnThisMachine(let reason):
            Explanation(problem: reason.text(in: words))
        case .secureBootNeedsSignedLoader(let loader):
            words.explanation(
                stating: HostText(host: SecureBootError.unsignedLoader(loader).description(in: words)),
                suggestion: """
                    Make the machine with Secure Boot off. The image stays in the cache, so the next try starts at once.
                    """,
                kind: .wrongInput)
        case .rosettaNeededBySavedMemory(let name, let availability):
            words.explanation(
                problem: availability.reason(in: words).map {
                    "\(name)'s saved memory has Rosetta, which this Mac doesn't have now: \($0)."
                } ?? "\(name)'s saved memory has Rosetta, which isn't available on this Mac now.",
                suggestion: "Start it from its disk.", actions: [.startFromDisk(machine: name)])
        case .updatePending(let holders):
            words.waits(holders.sentence(in: words), "Open OSMates to finish the update.")
        case .otherBuild(let identity):
            words.waits(
                "Another build of OSMates runs the service: \(identity.build.description) at \(identity.application).")
        case .serviceUnreachable(let reason):
            words.explanation(
                problem: "osmatesd cannot be reached: \(words.guest(reason.clause)).",
                suggestion: "Open OSMates if it is not open, then try again.")
        case .machineInUse(let name, let holder):
            words.explanation(
                problem: holder.build.map {
                    "\(name) runs in a worker of OSMates \($0) (process \(String(holder.pid)))."
                } ?? "\(name) runs in a worker of OSMates of another build (process \(String(holder.pid))).",
                suggestion: "Suspend it or quit its window, then start it.")
        case .auditUnavailable(let reason):
            words.said(
                """
                osmatesd cannot record this in its audit trail (\(reason.clause)), so agents' requests are \
                refused until it can.
                """)
        case .remoteUnavailable(let reason):
            words.said("Remote is unavailable: \(words.clause(reason)).")
        case .remoteTokenRefused:
            words.explanation(
                problem: "The client's token isn't one made on this Mac, or it was revoked or has expired.",
                suggestion: "Make a token in Settings > Remote and give it to the client.")
        case .deviceNotAllowed(let reason):
            words.explanation(
                problem: "The other Mac isn't allowed: \(words.guest(reason.clause)).",
                suggestion: "Pair the two Macs again from Settings > Remote on the Mac that has the machines.")
        case .remoteViewUnavailable(let machine, let reason):
            Self.remoteView(machine, reason, in: words)
        case .macOSMachineLimit(let machine, let running, let othersHoldSlots, let canWait):
            Self.macOSLimit(machine, running: running, othersHoldSlots: othersHoldSlots, canWait: canWait, in: words)
        case .editionRequired(let feature, let entitlement):
            words.explanation(
                stating: HostText(host: feature.needs(entitlement, in: words)),
                suggestion: Self.toGetPro(entitlement, for: feature.edition, in: words),
                actions: Self.editionActions(entitlement))
        case .accountUnavailable:
            words.explanation(
                problem: "This copy of OSMates has no account sign-in.",
                suggestion: "The official app from osmates.com signs in.", actions: [.openPage(.plans)])
        case .accountSignInFailed(let problem):
            Self.signInFailed(problem, in: words)
        case .accountUnreachable:
            words.waits(
                """
                OSMates couldn't reach the account service. This Mac keeps what the account last said until it \
                runs out.
                """,
                "Check the Mac's internet connection, then try again.")
        case .accountKeychainUnavailable:
            words.waits(
                "The login keychain is locked, or won't give OSMates this Mac's sign-in without asking.",
                "Log in at the Mac once, or use an activation file, which needs no keychain.")
        case .accountMacLimit(let holders):
            words.explanation(
                problem: Self.macsInUse(holders, in: words),
                suggestion: "Remove one of them from the account, then try again.",
                actions: [.accountSettings])
        case .accountMacHeldOffline(let name, let until):
            words.explanation(
                problem: """
                    \(words.guest(name)) can't be removed from the account until \(words.day(until)), when its \
                    activation file runs out.
                    """,
                suggestion: "Remove it after that day.")
        case .accountSignInRequired:
            words.explanation(
                problem: "This Mac isn't signed in to an account.", suggestion: "Sign in, then try again.",
                actions: [.accountSettings])
        case .accountFileRefused(let problem):
            Self.fileRefused(problem, in: words)
        case .installationMediaRefused(let creation, let file, let problem):
            problem.explanation(file: file, creation: creation, in: words)
        case .androidImageRefused(let creation, let problem):
            problem.explanation(creation: creation, in: words)
        case .androidUpdateRefused(let machine, let problem):
            problem.explanation(machine: machine, in: words)
        case .notTypeable(let refusal, nil):
            Self.notTyped(refusal, in: words)
        // OSMates cannot type the password there, and macOS gives no way to change the login window's layout from
        // outside (ADR-0125).
        case .notTypeable(let refusal, _?) where refusal.isMacOS:
            words.explanation(
                stating: Self.notTyped(refusal, in: words).problem, suggestion: "Sign in at the machine's window.",
                kind: .wrongInput)
        case .notTypeable(.unknownLayout(let installed), _?):
            words.explanation(
                stating: Self.notTyped(.unknownLayout(installed: installed), in: words).problem,
                suggestion:
                    "Sign in to Windows yourself, or switch its keyboard back to the one it was installed with.",
                kind: .wrongInput)
        // US key positions, on either system.
        case .notTypeable(.password(layout: nil), let machine?):
            words.explanation(
                stating: Self.notTyped(.password(layout: nil), in: words).problem,
                suggestion: "Change the machine's password to one a US keyboard types, then give OSMates the new one.",
                actions: [.setPassword(machine: machine)], kind: .wrongInput)
        case .notTypeable(let refusal, let machine?):
            words.explanation(
                stating: Self.notTyped(refusal, in: words).problem,
                suggestion: "Change the password in Windows to one its keyboard types, then give OSMates the new one.",
                actions: [.setPassword(machine: machine)], kind: .wrongInput)
        case .restoreImageRefused(let creation, let file, let problem):
            problem.explanation(file: file, creation: creation, in: words)
        case .volumeFilled(let volume, let purpose, let creation, let file):
            words.explanation(
                problem: Self.filled(volume, purpose, file: file),
                suggestion: "Free space on \(volume), then try again.",
                actions: creation.map { [.resumeCreation(name: $0, file: file)] } ?? [])
        case .notPermitted(let denial):
            AgentSessionWords.notPermitted(denial)
        case .approvalPending(let ticket):
            AgentSessionWords.approvalPending(ticket)
        case .approvalRefused(let summary, let until):
            AgentSessionWords.approvalRefused(summary, until: until)
        case .controlHeld(let holder, let until):
            AgentSessionWords.controlHeld(by: holder, until: until)
        case .controlPausedByPerson(let machine, let since, let interrupted):
            AgentSessionWords.controlPausedByPerson(machine, since: since, interruptedInput: interrupted)
        case .controlEnded(let machine, let interrupted):
            AgentSessionWords.controlEnded(machine, interruptedInput: interrupted)
        case .controlRefusedForMicrophone(let machine):
            AgentSessionWords.controlRefusedForMicrophone(machine)
        case .notThisSessionsProcess(let process):
            AgentSessionWords.notThisSessionsProcess(process)
        case .notThisSessionsJob(let job):
            AgentSessionWords.notThisSessionsJob(job)
        }
    }

    private static func whilePaused(_ reason: PauseReason?) -> String.LocalizationValue {
        switch reason {
        case .volumeFull?, .volumeLow?:
            "It continues by itself once the volume has room; try again then."
        case .tpmStateUnsaved?:
            "It continues by itself once its TPM can save its state; try again then."
        case .person?:
            "Resume it, then try again."
        case .hostAsleep?:
            "It continues by itself once the Mac is awake; try again then."
        case nil:
            "Try again once it continues."
        }
    }

    private static func notTyped(_ refusal: TypingRefusal, in words: Wording) -> Explanation {
        switch refusal {
        case .character(let character, let layout):
            return words.explanation(
                problem: layout.map {
                    """
                    Nothing was typed: \(Self.shown(character)) cannot be typed on the guest's keyboard layout \
                    (\($0.id)) with one key.
                    """
                }
                    ?? "Nothing was typed: \(Self.shown(character)) cannot be typed on a US keyboard layout with one key.",
                suggestion: refusal.isMacOS
                    ? "Paste the text, or switch the machine's Input menu to a Latin layout such as ABC."
                    : "Paste the text instead.",
                kind: .wrongInput)
        case .password(let layout):
            return words.explanation(
                problem: layout.map {
                    """
                    Nothing was typed: the password has a character that cannot be typed on the guest's keyboard \
                    layout (\($0.id)) with one key.
                    """
                } ?? """
                    Nothing was typed: the password has a character that cannot be typed on a US keyboard layout with \
                    one key.
                    """,
                suggestion: "Change the password to one the keyboard types.", kind: .wrongInput)
        case .unknownLayout(.macOS(let installed)):
            return words.explanation(
                problem: """
                    Nothing was typed: the guest agent did not say which keyboard layout macOS uses, and its set-up \
                    chose \(installed).
                    """,
                suggestion: "Paste the text, or try again once the agent answers.", kind: .wrongInput)
        case .unknownLayout(.windows(let installed)):
            let name = WindowsKeyboards.keyboard(installed)?.name ?? installed
            return words.explanation(
                problem: """
                    Nothing was typed: the guest cannot tell its keyboard layout, and Windows was installed with \
                    the \(name) keyboard (\(installed)).
                    """,
                suggestion: "Paste the text instead.", kind: .wrongInput)
        case .unknownLayout(.linux(let installed)):
            return words.explanation(
                problem: """
                    Nothing was typed: the guest agent did not say which keyboard layout Linux uses, and its \
                    cloud-init was given \(installed); OSMates types only on the US layout there.
                    """,
                suggestion: "Paste the text, or try again once the agent answers.", kind: .wrongInput)
        case .linuxLayout(let layout):
            return words.explanation(
                problem: """
                    Nothing was typed: Linux in the guest uses the keyboard layout \(words.guest(layout)), and \
                    OSMates types only on the US layout there.
                    """,
                suggestion: "Paste the text, or set the guest's layout to us with localectl.", kind: .wrongInput)
        case .tooLong(let duration, let layout):
            let taken = words.duration(duration)
            let most = words.duration(InputAction.maximumTypingDuration)
            return words.explanation(
                problem: layout.map {
                    """
                    Nothing was typed: typing this takes \(taken) on the guest's keyboard layout (\($0.id)), more than \
                    the \(most) a request may type.
                    """
                } ?? "Nothing was typed: typing this takes \(taken), more than the \(most) a request may type.",
                suggestion: "Type it in parts, or paste it.", kind: .wrongInput)
        case .inputMethod(let source):
            return words.explanation(
                problem: """
                    Nothing was typed: macOS in the guest types through the input method \(words.guest(source)), \
                    which turns keys into other text.
                    """,
                suggestion: "Paste the text, or choose a keyboard layout in the machine's Input menu.",
                kind: .wrongInput)
        case .layoutNotOnThisMac(let layout):
            return words.explanation(
                problem: """
                    Nothing was typed: this Mac lacks \(words.guest(layout)), the keyboard layout macOS in the \
                    guest uses, so OSMates cannot tell its keys.
                    """,
                suggestion: "Paste the text, or switch the machine's Input menu to a layout from Apple.",
                kind: .wrongInput)
        case .loginWindow(let installed):
            return words.explanation(
                problem: """
                    Nothing was typed: the machine shows its login window, whose keyboard OSMates cannot read, and \
                    its set-up chose \(installed).
                    """,
                suggestion: "Sign in at the machine's window.", kind: .wrongInput)
        }
    }

    // A character as a person reads it, and its code point when it does not show.
    private static func shown(_ character: String) -> String {
        guard let scalar = character.unicodeScalars.first else { return "\"\"" }
        let code = String(format: "U+%04X", scalar.value)
        return scalar.properties.isWhitespace || scalar.properties.generalCategory == .format
            ? code : "\"\(character)\" (\(code))"
    }

    // OSMates waits only behind its own machines: nothing tells when another app's stop.
    private static func macOSLimit(
        _ machine: String, running: [String], othersHoldSlots: Bool, canWait: Bool, in words: Wording
    ) -> Explanation {
        let others = words.list(running)
        guard othersHoldSlots else {
            return words.explanation(
                problem: running.isEmpty
                    ? "\(machine) cannot start: Apple Virtualization runs at most two macOS machines at once."
                    : """
                    \(machine) cannot start while \(others) run: Apple Virtualization runs at most two macOS machines at \
                    once.
                    """,
                suggestion: "Shut one of them down, or wait for one to stop.",
                actions: canWait && !running.isEmpty
                    ? [.start(machine: machine, withoutNetwork: false, queue: true)] : [],
                kind: .temporary)
        }
        return words.explanation(
            problem: running.isEmpty
                ? """
                \(machine) cannot start: Apple Virtualization runs at most two macOS machines at once, and another app, \
                or OSMates in another user's session, runs macOS machines.
                """
                : """
                \(machine) cannot start: Apple Virtualization runs at most two macOS machines at once, and another app, \
                or OSMates in another user's session, runs macOS machines, besides \(others).
                """,
            suggestion: "Stop that app's macOS machines, then start \(machine) again.", kind: .temporary)
    }

    // A refusal for the edition offers the plans and the Mac's account, nothing else; the account first when the Mac
    // had Pro or Team (ADR-0164).
    public static func editionActions(_ entitlement: Entitlement) -> [RecoveryAction] {
        entitlement.lapse == nil ? [.openPage(.plans), .accountSettings] : [.accountSettings, .openPage(.plans)]
    }

    // What turns the feature on, without a word about price; the settings stay meanwhile (ADR-0164 point 9).
    static func toGetPro(
        _ entitlement: Entitlement, for edition: Edition = .pro, in words: Wording = .english
    ) -> String.LocalizationValue {
        switch (entitlement.lapse, entitlement.basis) {
        case (.ended?, _): "Its settings stay, and renewing \(edition.title) turns it on again."
        case (.unconfirmed?, _), (.unreadable?, _):
            "Its settings stay, and it works again once OSMates confirms the Mac's account."
        case (.releaseAfterUpdates?, _):
            """
            Its settings stay. A release from before that date turns it on, and a renewal gives Pro to releases dated \
            from the day you pay.
            """
        case (.releaseBetweenUpdates?, _), (.releaseBeforeListedUpdates?, _):
            """
            Its settings stay. Renewing doesn't change this release, and a later one dated within the current year of \
            updates turns it on.
            """
        // The account has Pro or Team and gives this Mac none of it, so the step is the account's, never a plan.
        case (.macLimit(let holders)?, _) where holders.isEmpty:
            "Its settings stay, and it works again once one of the account's Macs is removed."
        case (.macLimit(let holders)?, _):
            """
            Its settings stay, and it works again once one of the account's Macs is removed: \
            \(words.alternatives(holders)).
            """
        case (.removedFromAccount?, _): "Its settings stay, and it works again once this Mac signs in again."
        case (.accountLocked?, _): "Its settings stay, and it works again once the account is unlocked."
        case (nil, .builtFromSource): "OSMates \(edition.title) comes with the app from osmates.com."
        case (nil, _): edition == .team ? "OSMates Team adds it." : "OSMates Pro and Team add it."
        }
    }

    // Each Mac reports its own name to the account service.
    private static func macsInUse(_ holders: [String], in words: Wording) -> String.LocalizationValue {
        let named = words.list(holders.map { words.guest($0) })
        return switch holders.count {
        case 0: "The account's Macs are all in use."
        case 1: "The account's Mac is in use: \(named)."
        default: "The account's \(holders.count) Macs are in use: \(named)."
        }
    }

    private static func signInFailed(_ problem: AccountSignInProblem, in words: Wording) -> Explanation {
        let again: String.LocalizationValue = "Sign in again."
        return switch problem {
        case .denied:
            words.explanation(
                problem: "The sign-in was refused on the account's page.",
                suggestion: "Sign in again if you started it.")
        case .expired: words.explanation(problem: "The sign-in wasn't finished within 10 minutes.", suggestion: again)
        case .cancelled: words.explanation(problem: "The sign-in was cancelled.")
        case .notOpen:
            words.explanation(
                problem: "That sign-in isn't open any more: it ended, or osmatesd started again since.",
                suggestion: again)
        case .callbackRefused:
            words.explanation(
                problem: "The browser's answer isn't the one to the sign-in this Mac started, so OSMates ignored it.",
                suggestion: "Sign in again from this Mac.")
        case .refused(let code):
            words.explanation(problem: "The account service refused the sign-in (\(code)).", suggestion: again)
        case .unreachable:
            words.waits(
                "The sign-in couldn't reach the account service.",
                "Check the Mac's internet connection, then sign in again.")
        }
    }

    private static func fileRefused(_ problem: AccountFileProblem, in words: Wording) -> Explanation {
        let make: String.LocalizationValue = """
            Make one for this Mac's machine ID on your TablePro Account, in Devices > Create offline file.
            """
        return switch problem {
        case .otherMac:
            words.explanation(
                problem: "The activation file was made for another Mac.", suggestion: make,
                actions: [.accountSettings], kind: .wrongInput)
        case .expired(let date):
            words.explanation(
                problem: "The activation file expired on \(words.day(date)).",
                suggestion: make, actions: [.accountSettings], kind: .wrongInput)
        case .damaged:
            words.explanation(
                problem: "The activation file is damaged: its signature or its form doesn't check out.",
                suggestion: "Download it again from your TablePro Account.", kind: .wrongInput)
        case .notOSMates:
            words.explanation(
                problem: "The file isn't an OSMates activation file.",
                suggestion: "Import the file your TablePro Account makes in Devices > Create offline file.",
                kind: .wrongInput)
        }
    }

    // No step of OSMates' fixes it, and System Settings' panes are no action (ADR-0104). A Mac older than the one the
    // machine was installed on may lack its model; a newer or the same may run on other hardware (ADR-0132).
    private static func unsupportedModel(
        _ machine: String, installedOn: String?, runningOn: String?, in words: Wording
    ) -> Explanation {
        guard let installedOn, let runningOn else {
            return words.explanation(
                problem: """
                    \(machine) can't start: this Mac doesn't run the Mac hardware model it was installed with.
                    """,
                suggestion: """
                    Update this Mac in System Settings > General > Software Update. If it's up to date, start \(machine) \
                    on the Mac it was installed on, or make a new macOS machine here.
                    """)
        }
        let isOlder =
            version(of: runningOn).compare(version(of: installedOn), options: .numeric) == .orderedAscending
        return words.explanation(
            problem: installedOn == runningOn
                ? "\(machine) can't start: this Mac doesn't run the Mac hardware model it was installed with."
                : """
                \(machine) can't start: this Mac doesn't run the Mac hardware model it was installed with. It was \
                installed on macOS \(installedOn), and this Mac runs macOS \(runningOn).
                """,
            suggestion: isOlder
                ? "Update this Mac in System Settings > General > Software Update."
                : "Start \(machine) on the Mac it was installed on, or make a new macOS machine here.")
    }

    // "27.0.1" of "27.0.1 (26A434)".
    private static func version(of system: String) -> String {
        String(system.prefix { $0 != " " })
    }
}

extension VirtualMachineStatus {
    // Why a request that needs the machine running is refused while it is suspended, naming how it resumes or its
    // memory is discarded (ADR-0064). One whose suspension cannot be read is listed without it, with that refusal.
    public var suspendedRefusal: Explanation? {
        guard state == .suspended else { return nil }
        if suspension == nil, let failure { return failure }
        return ServiceError.machineSuspended(name).explanation
    }
}
