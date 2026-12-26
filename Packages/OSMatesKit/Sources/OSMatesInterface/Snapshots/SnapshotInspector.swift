import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The chosen snapshot's screen, contents, Keep, size and what a revert to it does, caveat included (ADR-0155 point 10),
// or how many are chosen and what deleting them frees.
struct SnapshotInspector: View {
    let model: SnapshotsModel
    let revert: (SnapshotDetails) -> Void
    let delete: ([SnapshotDetails]) -> Void

    var body: some View {
        if let details = model.selected {
            Form {
                if details.hasScreen {
                    Section {
                        SnapshotScreen(model: model, details: details)
                    }
                }
                Section {
                    row(Text("Name", bundle: .module), details.record.shownName)
                    row(Text("Created", bundle: .module), Formats.precise(details.record.createdAt))
                    row(Text("Contents", bundle: .module), SnapshotWords.contents(details.record))
                    row(Text("Origin", bundle: .module), SnapshotWords.originDetail(details.record.origin))
                    Toggle(
                        isOn: Binding(
                            get: { details.record.isKept },
                            set: { kept in Task { await model.setKept(details.record, kept) } })
                    ) {
                        Text("Keep", bundle: .module)
                    }
                    .help(String(localized: "Keep it when OSMates deletes older automatic snapshots", bundle: .module))
                    .accessibilityIdentifier("snapshots.keep")
                }
                Section(String(localized: "Size", bundle: .module)) {
                    if let size = SnapshotWords.size(details) {
                        row(Text("Files", bundle: .module), size)
                            .help(SnapshotWords.sizeHelp)
                    }
                    if let bytes = details.reclaimableBytes {
                        row(Text("Deleting It Frees", bundle: .module), Formats.fileSize(bytes))
                    }
                    if let bytes = details.savedStateBytes {
                        row(Text("Memory", bundle: .module), Formats.fileSize(bytes))
                    }
                }
                Section(String(localized: "Reverting", bundle: .module)) {
                    Text(verbatim: SnapshotWords.revertNote(model.afterwards(reverting: details.record)))
                    if details.record.isCrashConsistent {
                        Label {
                            Text(verbatim: SnapshotWords.caveat)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .symbolRenderingMode(.multicolor)
                        }
                        .accessibilityIdentifier("snapshots.caveat")
                    }
                    // The row's, which the keyboard reaches here: Tab doesn't go into a list's rows.
                    Button(String(localized: "Revert…", bundle: .module)) { revert(details) }
                        .disabled(!model.canRevert)
                        .help(
                            model.awayPlace.flatMap(OverviewWords.away)
                                ?? String(localized: "Return the machine to this snapshot", bundle: .module)
                        )
                        .accessibilityIdentifier("snapshots.inspector.revert")
                }
            }
            .formStyle(.grouped)
            .accessibilityIdentifier("snapshots.inspector.details")
        } else if model.selectedRows.count > 1 {
            let chosen = model.selectedRows
            ContentUnavailableView {
                Label(SnapshotWords.selected(chosen.count), systemImage: "clock.arrow.circlepath")
            } description: {
                if let freed = SnapshotWords.freed(by: chosen) {
                    Text(verbatim: freed)
                }
            } actions: {
                Button(SnapshotWords.deleteTitle(chosen.count)) { delete(chosen) }
                    .accessibilityIdentifier("snapshots.inspector.delete")
            }
            .accessibilityIdentifier("snapshots.inspector.several")
        } else {
            ContentUnavailableView(
                String(localized: "No Snapshot Selected", bundle: .module), systemImage: "clock.arrow.circlepath")
        }
    }

    private func row(_ label: Text, _ value: String) -> some View {
        ReadableRow(label) {
            Text(verbatim: value)
                .textSelection(.enabled)
        }
    }
}

// The saved screen at the inspector's width, decoded once a snapshot.
struct SnapshotScreen: View {
    let model: SnapshotsModel
    let details: SnapshotDetails
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .accessibilityElement()
                    .accessibilityLabel(Text("Screen of “\(details.record.shownName)”", bundle: .module))
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel(Text("Loading the Screen", bundle: .module))
            }
        }
        .task(id: details.id) {
            image = SnapshotImages.shared.image(of: details.id)
            guard image == nil else { return }
            // A cancelled load is another snapshot's, whose image would show under this one's name.
            do {
                image = try await SnapshotImages.shared.load(details.id, from: model)
            } catch {}
        }
    }
}

@MainActor
final class SnapshotImages {
    static let shared = SnapshotImages()
    // Twice an inspector's widest column.
    static let maximumPixelSize = 840

    private let cache = NSCache<NSUUID, CGImage>()

    func image(of snapshot: UUID) -> CGImage? {
        cache.object(forKey: snapshot as NSUUID)
    }

    // The model's request goes on when the person chooses another snapshot, so a cancelled load throws once it ends.
    func load(_ snapshot: UUID, from model: SnapshotsModel) async throws -> CGImage? {
        if let cached = image(of: snapshot) { return cached }
        let png = await model.screen(of: snapshot)
        try Task.checkCancellation()
        return png.flatMap { decode($0, of: snapshot) }
    }

    // A PNG has no thumbnail of its own, so ImageIO makes one from the full image.
    func decode(_ png: Data, of snapshot: UUID) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: Self.maximumPixelSize,
                    kCGImageSourceShouldCacheImmediately: true,
                ] as CFDictionary)
        else { return nil }
        cache.setObject(image, forKey: snapshot as NSUUID)
        return image
    }
}
