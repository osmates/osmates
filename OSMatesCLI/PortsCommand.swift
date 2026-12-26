import ArgumentParser
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP

extension VirtualMachineCommand {
    struct Ports: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the TCP ports programs in a running machine listen on.",
            discussion: """
                Listing a port opens nothing on this Mac. Forward one with `osmates vm set <machine> --forward`.

                Examples:
                $ osmates vm ports dev
                $ osmates vm set dev --forward 3000
                """)

        @Argument(help: MachineArgument.help, completion: .names(.machines))
        var machine: String

        @OptionGroup var output: OutputOptions<ListeningPorts>

        func run() async throws {
            let service = makeService()
            let info = try await service.info(of: machine)
            let listening = try await service.listeningPorts(in: info.status.id)
            if output.json {
                try output.printJSON(listening)
                return
            }
            print(VirtualMachineToolbox.describe(listening, forwards: info.forwards ?? []))
        }
    }
}
