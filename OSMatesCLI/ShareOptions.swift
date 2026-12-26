import ArgumentParser
import Darwin
import Foundation
import OSMatesDomain

struct ShareOptions: ParsableArguments {
    @Option(
        help: ArgumentHelp(
            "A share's name and its folder on the Mac.",
            discussion: """
                Windows shows it on its share drive, such as Z:\\name. Linux and macOS show it in \
                /mnt/osmates/name and /Volumes/osmates/name once the guest agent mounts it. `osmates vm set` \
                replaces a share of the same name, which is how --read-only goes on or off for one.
                """,
            valueName: "name=folder"))
    var share: [ShareArgument] = []

    @Flag(help: "The guest only reads the shares this command gives.")
    var readOnly = false

    @Flag(help: "The Mac's changes to the shares this command gives don't reach the guest's file watchers.")
    var noEvents = false

    var folders: [SharedFolder] {
        share.map { SharedFolder(name: $0.name, folder: $0.folder, readOnly: readOnly, events: !noEvents) }
    }

    func validate() throws {
        guard !readOnly || !share.isEmpty else { throw ValidationError("--read-only goes with --share.") }
        guard !noEvents || !share.isEmpty else { throw ValidationError("--no-events goes with --share.") }
    }

    // Only what the person mistyped: a folder this command may not read is macOS's to ask about, once a machine
    // shares it (ADR-0043).
    func checkFolders() throws {
        for folder in share.map(\.folder) {
            let path = folder.path(percentEncoded: false)
            var status = stat()
            if stat(path, &status) == 0 {
                guard status.st_mode & S_IFMT == S_IFDIR else { throw ValidationError("\(path) is not a folder.") }
            } else if [ENOENT, ENOTDIR].contains(errno) {
                throw ValidationError("There is no folder \(path).")
            }
        }
    }
}
