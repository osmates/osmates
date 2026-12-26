import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

struct ConsoleWindow: View {
    static let id = "console"

    let machine: VirtualMachineID
    @Environment(LibraryModel.self) private var library
    @Environment(\.daemon) private var daemon
    @State private var model: ConsoleModel?
    // Kept once the machine is gone.
    @State private var name = ""

    var body: some View {
        Group {
            if let model {
                ConsoleView(model: model, machine: name)
            } else {
                Color.clear
            }
        }
        .onChange(of: machine, initial: true) {
            guard let daemon else { return }
            model = ConsoleModel(machine: machine, service: daemon.service)
        }
        .onChange(of: listedName, initial: true) {
            if let listedName { name = listedName }
        }
    }

    private var listedName: String? {
        library.items.first { $0.id == machine }?.name
    }
}
