import Foundation
import OSMatesDomain
import Testing
import UniformTypeIdentifiers

@testable import OSMatesLaunchers

// What a launcher tells macOS it opens (ADR-0283).
struct LauncherDocumentsTests {
    static func info(_ types: [LauncherFileType]) -> [String: [String]] {
        let documents = LauncherDocuments.info(for: types)["CFBundleDocumentTypes"] as? [[String: Any]] ?? []
        return Dictionary(
            uniqueKeysWithValues: documents.map {
                ($0["LSHandlerRank"] as? String ?? "", $0["LSItemContentTypes"] as? [String] ?? [])
            })
    }

    // Alternate is in Open With and never a default; None takes drops alone.
    @Test func noTypeIsTakenOver() {
        let info = Self.info([
            LauncherFileType(name: "txt", leads: true), LauncherFileType(name: "png", leads: false),
        ])
        #expect(info == ["Alternate": ["public.plain-text"], "None": ["public.png"]])
        #expect(LauncherDocuments.info(for: []).isEmpty)
    }

    @Test func twoExtensionsOfOneTypeAreOne() {
        let info = Self.info([
            LauncherFileType(name: "jpg", leads: false), LauncherFileType(name: "jpeg", leads: true),
        ])
        #expect(info == ["Alternate": ["public.jpeg"]])
    }

    // An extension macOS knows nothing of is declared, or Open With would not find the launcher.
    @Test func aTypeTheMacDoesNotKnowIsDeclared() throws {
        let types = [LauncherFileType(name: "osmatesunknown", leads: true)]
        #expect(Self.info(types) == ["Alternate": ["com.osmates.OSMates.file.osmatesunknown"]])
        let declared = try #require(
            LauncherDocuments.info(for: types)["UTImportedTypeDeclarations"] as? [[String: Any]])
        #expect(declared.count == 1)
        #expect(declared.first?["UTTypeConformsTo"] as? [String] == ["public.data"])
    }

    // Windows opens no folder the Mac shows as a file.
    @Test func packagesAreLeftOut() {
        #expect(Self.info(["rtfd", "bundle"].map { LauncherFileType(name: $0, leads: true) }).isEmpty)
    }
}
