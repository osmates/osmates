import Foundation
import OSMatesDomain

// The files open on both sides of a library machine with Windows, under the switch and the policy of drag and drop
// (ADR-0283).
extension VirtualMachineRunner {
    // Whether a launcher claims the types of its app, and takes files for it.
    public var launchersOpenFiles: Bool {
        get async {
            guard openedFilesHost != nil, dragSystem == .windows, assignment?.lock != nil else { return false }
            return (try? await requireDragAndDrop()) != nil
        }
    }

    func startOpenedFiles() async {
        guard let host = openedFilesHost, dragSystem == .windows, let lock = assignment?.lock else { return }
        let files =
            openedFiles
            ?? OpenedFiles(
                folder: MachineBundle(url: lock.deletingLastPathComponent()).openedFiles, host: host, log: log
            ) { [weak self] in await self?.openedFilesAgent }
        openedFiles = files
        await files.start(revertedAt: assignment?.guestNotice?.revert?.at)
    }

    private var openedFilesAgent: (any GuestAgent)? {
        pauseReason == nil ? readyAgent() : nil
    }

    // The files the person opened with an app's launcher; why some did not open, once for each reason.
    public func openGuestFiles(_ files: [OpenedFiles.Handed], with app: String) async throws -> [FailureReason] {
        try await requireDragAndDrop()
        guard let openedFiles else {
            throw ServiceError.invalidInput(FailureReason(OpenedFileError.needsLibraryMachine))
        }
        let agent = try desktopAgent()
        guard let user = try await agent.sessionState().user else {
            throw ServiceError.invalidInput(FailureReason(OpenedFileError.noAccount(machine: machineName)))
        }
        let shares = await sharePaths(with: agent)
        var problems: [FailureReason] = []
        for file in files {
            do {
                try await openedFiles.open(file, with: app, as: user, shares: shares, agent: agent)
            } catch {
                let problem = FailureReason(error)
                if !problems.contains(problem) {
                    problems.append(problem)
                }
            }
        }
        return problems
    }

    // Open on Mac in the guest's Explorer: the worker asks the person at its own window, and osmatesd has no part.
    func openOnMac(_ file: GuestFileReference) async -> GuestHostAnswer {
        do {
            try await requireDragAndDrop()
            guard let openedFiles else {
                throw ServiceError.invalidInput(FailureReason(OpenedFileError.needsLibraryMachine))
            }
            let agent = try desktopAgent()
            return await openedFiles.openOnMac(
                file, as: try await agent.sessionState().user, machine: machineName,
                shares: await sharePaths(with: agent), agent: agent)
        } catch {
            return .refused(GuestHostRequests.words(of: error))
        }
    }
}
