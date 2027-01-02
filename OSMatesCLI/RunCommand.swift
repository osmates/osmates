import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesMCP

struct RunCommand: AsyncParsableCommand, CommandExitStatuses {
    static let exitStatuses: [ExitStatus] = [.program, .timedOut, .signal, .ownFailure]

    static let configuration = CommandConfiguration(
        commandName: "run",
        abstract: "Run a program in a throwaway clone of a machine.",
        discussion: """
            Clones the machine, starts the clone, copies --copy-in files in and runs the program. Then it copies \
            --copy-out files out and deletes the clone, whatever happened. The source doesn't change.

            The output streams here as it comes. The command exits with the program's status, 124 when it ran out \
            of time, 125 when the run failed, or 128 plus the signal that ended it.

            Control-C stops the program and deletes the clone. A clone a person took control of stays until they \
            give it back.

            --image takes a container image, such as python:3.12-slim, and runs the program in a machine of its \
            own on the image's files. The first run of an image downloads it, with the login `docker login` kept \
            for its registry, and makes a template of it.

            Throwaway clones and the template for agents: https://osmates.com/docs/clone

            Examples:
            $ osmates run -- uname -a
            $ osmates run dev --copy-in ./tests:/tmp/tests -- sh /tmp/tests/run.sh
            $ osmates run dev --workspace . -- make test
            $ osmates run --image python:3.12-slim -- python3 -c 'print(6 * 7)'
            """
    )

    @Argument(
        help: ArgumentHelp(
            "The machine to clone; the template for agents when left out.",
            discussion: """
                The template for agents is Debian without a desktop, with 2 CPUs, 1 GiB of memory and an 8 GiB \
                disk. The first run that needs it makes it, a minute or two more. `osmates template list` lists it.
                """),
        completion: .names(.machinesAndTemplates))
    var machine: String?

    @Option(
        help: ArgumentHelp(
            "A container image to run on instead of a machine, for arm64 Linux.",
            discussion: "A name without a registry is Docker Hub's. `osmates template list` lists those it has.",
            valueName: "reference"))
    var image: String?

    @Option(
        help: "A snapshot of the machine to clone instead of its current state.",
        completion: .names(.snapshots(afterSubcommands: 1)))
    var snapshot: String?

    @Option(
        name: .customLong("copy-in"),
        help: ArgumentHelp("Copy a local file or folder into the clone first.", valueName: "local:guest"))
    var copiesIn: [String] = []

    @Option(
        name: .customLong("copy-out"),
        help: ArgumentHelp(
            "Copy a file or folder out of the clone afterwards, whether the program succeeded or not.",
            discussion: """
                It arrives quarantined, as a download does, so macOS checks an app or a script from it before it \
                first opens. `xattr -dr com.apple.quarantine <path>` removes that, after `chmod -R u+rwX <path>` where \
                items are read-only.
                """,
            valueName: "guest:local"))
    var copiesOut: [String] = []

    @Option(
        help: ArgumentHelp(
            "A folder of the Mac to work on in the clone.",
            discussion: """
                It goes in as `osmates workspace push` puts it, before --copy-in, and its diff comes out after \
                --copy-out. A diff that fails keeps the clone, and the command names it.
                """,
            valueName: "local[:guest]"))
    var workspace: String?

    @Option(
        help: ArgumentHelp(
            "Where the workspace's patch goes. Default: ~/Library/Application Support/OSMates/Workspaces.",
            valueName: "file"))
    var diff: String?

    @Flag(
        help: ArgumentHelp(
            "Wait for a place instead of being refused.",
            discussion: "Two macOS machines run at once, Apple's limit."))
    var queue = false

    @OptionGroup var program: ProgramOptions

    @Argument(parsing: .postTerminator, help: "The program and its arguments, after --.")
    var arguments: [String] = []

    func validate() throws {
        guard !arguments.isEmpty else { throw ValidationError("Name the program to run after --.") }
        guard machine == nil || image == nil else {
            throw ValidationError("Name a machine or --image, not both.")
        }
        guard machine != nil || snapshot == nil else { throw ValidationError("--snapshot goes with a machine.") }
        guard diff == nil || workspace != nil else { throw ValidationError("--diff goes with --workspace.") }
        _ = try runRequest()
    }

    func runRequest() throws -> RunRequest {
        RunRequest(
            source: machine, snapshot: snapshot, process: try program.request(arguments),
            copiesIn: try copiesIn.map { try Self.copy($0, guestFirst: false) },
            copiesOut: try copiesOut.map { try Self.copy($0, guestFirst: true) },
            workspace: try workspace.map(Self.workspace), diffOutput: diff.map(VirtualMachineCommand.Copy.absolute),
            queue: queue, containerImage: try image.map(RegistryLogin.reference))
    }

    func run() async throws {
        let request = try runRequest()
        try await exitingOnOwnFailure {
            let service = makeService()
            var request = request
            if let image = request.containerImage {
                request.registryCredential = try await RegistryLogin.credential(forContainerImage: image, in: service)
            }
            let job = try await service.startJob(.run(request))
            async let output: Void = stream(job.id, from: service)
            let status = try await follow(job, in: service)
            try await output
            guard case .run(let run) = try result(of: status) else { return }
            for copied in run.copiedOut {
                printError("Copied \(copied.bytes) bytes to \(copied.destination). \(copied.verification)")
            }
            if let diff = run.workspace {
                printError(VirtualMachineToolbox.describe(diff).description)
            }
            // Once, after the command's own output (ADR-0078).
            if let warning = run.readiness?.warning {
                printError(warning.description)
            }
            let code = ExitStatus.status(of: run.exit)
            if code != 0 { throw ExitCode(code) }
        }
    }

    // local or local:guest, split at the first colon after the folder, so a Windows guest path keeps its drive.
    static func workspace(_ text: String) throws -> WorkspaceRequest {
        guard let separator = text.firstIndex(of: ":") else {
            return WorkspaceRequest(folder: VirtualMachineCommand.Copy.absolute(text))
        }
        let folder = String(text[..<separator])
        let guest = String(text[text.index(after: separator)...])
        guard !folder.isEmpty, !guest.isEmpty else { throw ValidationError("\"\(text)\" is not local[:guest].") }
        return WorkspaceRequest(folder: VirtualMachineCommand.Copy.absolute(folder), guestPath: guest)
    }

    // local:guest or guest:local; the guest side is the part a Windows drive letter cannot split.
    static func copy(_ text: String, guestFirst: Bool) throws -> FileCopy {
        let parts = text.split(separator: ":", maxSplits: guestFirst ? .max : 1, omittingEmptySubsequences: false)
        let local: String
        let guest: String
        if guestFirst {
            guard parts.count >= 2 else { throw ValidationError("\"\(text)\" is not guest:local.") }
            local = String(parts[parts.count - 1])
            guest = parts.dropLast().joined(separator: ":")
        } else {
            guard parts.count == 2 else { throw ValidationError("\"\(text)\" is not local:guest.") }
            local = String(parts[0])
            guest = String(parts[1])
        }
        return FileCopy(host: VirtualMachineCommand.Copy.absolute(local), guest: guest)
    }
}
