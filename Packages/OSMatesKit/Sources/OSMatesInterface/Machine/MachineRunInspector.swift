import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The guest's CPU, the Mac's and the power it draws for an engine machine (ADR-0076), and the memory the machine takes
// on the Mac against its budget (ADR-0149), while it runs or is paused.
struct UsageSection: View {
    let facts: MachineOverviewFacts

    var body: some View {
        let activity = facts.entry.state == .running ? facts.info?.activity : nil
        let memory = facts.entry.state == .running || facts.entry.isPaused ? facts.info?.memory : nil
        if activity != nil || memory != nil {
            Section(String(localized: "Usage", bundle: .module)) {
                if let activity {
                    ValueRow(
                        activity.guestBusy.map { Formats.percent($0) }
                            ?? String(localized: "Needs macOS 27 or later", bundle: .module)
                    ) { Text("Guest CPU", bundle: .module) }
                    .help(
                        String(
                            localized:
                                "Share of the machine’s CPU time it did not spend waiting, over the last 5 seconds.",
                            bundle: .module))
                    ValueRow(Formats.percent(activity.macCPU)) { Text("Mac CPU", bundle: .module) }
                        .help(
                            String(
                                localized:
                                    "CPU time this machine takes on the Mac, as Activity Monitor counts it: a whole core is 100 percent.",
                                bundle: .module))
                    if let watts = activity.watts {
                        ValueRow(Formats.power(watts), identifier: "overview.power") {
                            Text(
                                verbatim: String(
                                    localized: "usage.power", defaultValue: "Power", bundle: .module,
                                    comment: "How many watts a machine draws"))
                        }
                        .help(String(localized: "Power the machine’s process draws on the Mac.", bundle: .module))
                    }
                }
                if let memory {
                    self.memory(memory)
                }
            }
        }
    }

    private func memory(_ memory: MachineMemory) -> some View {
        let used = String(
            localized:
                "\(MachineMemory.spoken(memory.footprint, in: .app)) of \(MachineMemory.spoken(memory.budget.bytes, in: .app))",
            bundle: .module)
        return switch memory.budget.engine {
        case .hypervisor:
            ValueRow(used) { Text("Memory in Use", bundle: .module) }
                .help(
                    String(
                        localized:
                            "The machine’s memory and what OSMates needs beside it, as Activity Monitor counts them.",
                        bundle: .module))
        case .virtualization:
            ValueRow(used) { Text("OSMates’ Process", bundle: .module) }
                .help(
                    String(
                        localized:
                            "Apple Virtualization holds the machine’s memory in a process of its own, which Activity Monitor lists by the machine’s name.",
                        bundle: .module))
        }
    }
}

// What the machine takes on this Mac, in every state (ADR-0053, ADR-0124, ADR-0159).
struct MachineStorageSection: View {
    let facts: MachineOverviewFacts

    var body: some View {
        if let configuration = facts.entry.configuration {
            Section(String(localized: "Storage", bundle: .module)) {
                if let volume = facts.entry.volume {
                    ValueRow(volume, identifier: "overview.volume") { Text("Volume", bundle: .module) }
                }
                ValueRow(
                    OverviewWords.disk(size: configuration.diskSize, allocated: facts.info?.disk?.allocated),
                    identifier: "overview.disk"
                ) { Text("Disk", bundle: .module) }
                if let snapshots = facts.info?.snapshots, !snapshots.isEmpty {
                    LabeledContent {
                        if let space = facts.info?.space {
                            Text(verbatim: Formats.fileSize(space.snapshotsTotal.allocated))
                                .foregroundStyle(.primary)
                        }
                    } label: {
                        Text("Snapshots", bundle: .module)
                        Text(verbatim: OverviewWords.snapshots(snapshots.count))
                            .foregroundStyle(.primary)
                    }
                }
                if let space = facts.info?.space {
                    ValueRow(Formats.fileSize(space.bundle.allocated)) { Text("Total on This Mac", bundle: .module) }
                        .help(
                            String(
                                localized:
                                    "The machine’s disk, snapshots, saved memory and firmware. Blocks a snapshot shares with the disk count in both; the Snapshots view says what deleting one frees.",
                                bundle: .module))
                }
            }
        }
    }
}

// The disc in the machine's DVD drive, while it runs or is shut down; an ISO or CDR file dropped on it goes in, before
// the library's own drop, which would open a creator (ADR-0122, ADR-0152).
struct DiscSection: View {
    @Environment(\.libraryHandlers) private var handlers
    @Environment(\.overviewHandlers) private var overview
    let facts: MachineOverviewFacts

    var body: some View {
        let entry = facts.entry
        if entry.isInLibrary, !entry.isCreation {
            Section(String(localized: "Disc", bundle: .module)) {
                ValueRow(
                    entry.disc.map(DiscFile.name(of:)) ?? String(localized: "None", bundle: .module),
                    identifier: "overview.disc.name"
                ) { Text("Drive 1", bundle: .module) }
                ButtonRow {
                    ForEach(facts.items([.insertDisc, .ejectDisc], offers: handlers.offers)) { item in
                        MachineActionButton(
                            item: item, entry: entry,
                            title: LibraryWords.title(of: item.action, for: entry))
                    }
                }
                if let block = facts.discBlock {
                    Text(verbatim: OverviewWords.disc(block))
                        .accessibilityIdentifier("overview.disc.blocked")
                }
            }
            .dropDestination(for: URL.self, isEnabled: facts.discBlock == nil && handlers.isAvailable) { urls, _ in
                overview.tookDrop(urls, "overview.discs")
                guard let file = urls.first(where: { $0.isFileURL && Self.isDisc($0) }) else { return }
                overview.insertDisc(file, entry)
            }
            .dropConfiguration { _ in .oneFile }
            .accessibilityDropPoint(
                .center, description: Text("Put a disc image in the machine’s drive", bundle: .module)
            )
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("overview.discs")
        }
    }

    static func isDisc(_ url: URL) -> Bool {
        ["iso", "cdr"].contains(url.pathExtension.lowercased())
    }
}

// What the guest agent says of itself and the guest while it runs, and the machine's host name (ADR-0081, ADR-0235).
struct GuestSection: View {
    let facts: MachineOverviewFacts

    var body: some View {
        let entry = facts.entry
        let agent = entry.state == .running ? facts.info?.agent : nil
        // A library machine's host name is its own; a spec file's run shows the guest's.
        let hostName = entry.isInLibrary ? entry.hostName : agent?.guest?.hostname
        if hostName != nil || agent != nil {
            Section(String(localized: "Guest", bundle: .module)) {
                if let hostName {
                    ValueRow(hostName, identifier: "overview.hostName") { Text("Host Name", bundle: .module) }
                }
                if let agent {
                    ValueRow(OverviewWords.agent(agent), identifier: "overview.agentStatus") {
                        Text("Guest Agent", bundle: .module)
                    }
                    .help(agent.identity == nil ? agent.problem?.description(in: .app) ?? "" : "")
                    if let allowed = agent.session?.isAccessibilityAllowed {
                        ValueRow(
                            allowed
                                ? String(localized: "Allowed", bundle: .module)
                                : String(localized: "Not Allowed", bundle: .module)
                        ) { Text("Accessibility", bundle: .module) }
                    }
                }
            }
        }
    }
}
