import Foundation
import OSMatesDomain
import UniformTypeIdentifiers

// A launcher's file types as its Info.plist declares them (ADR-0283).
enum LauncherDocuments {
    static let typePrefix = "com.osmates.OSMates.file."

    // Packages and folders are not files to Windows. An extension the Mac has no type of its own for gets one here.
    static func contentType(of name: String) -> (identifier: String, isOwn: Bool)? {
        // A type another launcher declared comes back in lowercase.
        if let type = UTType(filenameExtension: name), !type.isDynamic,
            !type.identifier.lowercased().hasPrefix(typePrefix.lowercased())
        {
            return (type.identifier, false)
        }
        let folder = UTType(filenameExtension: name, conformingTo: .directory)
        return folder?.isDynamic == false ? nil : (typePrefix + name, true)
    }

    // Alternate puts the app in Open With and never makes it a type's default; None leaves it to drops on its icon.
    static func info(for types: [LauncherFileType]) -> [String: Any] {
        var leads: [String: Bool] = [:]
        var own: [String: String] = [:]
        for type in types {
            guard let (identifier, isOwn) = contentType(of: type.name) else { continue }
            leads[identifier] = leads[identifier, default: false] || type.leads
            if isOwn { own[identifier] = type.name }
        }
        guard !leads.isEmpty else { return [:] }
        let documents = [("Alternate", true), ("None", false)].compactMap { rank, isLeading -> [String: Any]? in
            let identifiers = leads.filter { $0.value == isLeading }.keys.sorted()
            guard !identifiers.isEmpty else { return nil }
            return [
                "CFBundleTypeName": "Windows app file", "CFBundleTypeRole": "Editor", "LSHandlerRank": rank,
                "LSItemContentTypes": identifiers,
            ]
        }
        var info: [String: Any] = ["CFBundleDocumentTypes": documents]
        if !own.isEmpty {
            info["UTImportedTypeDeclarations"] = own.sorted { $0.key < $1.key }.map { identifier, name in
                [
                    "UTTypeIdentifier": identifier, "UTTypeConformsTo": ["public.data"],
                    "UTTypeDescription": "\(name.uppercased()) file",
                    "UTTypeTagSpecification": ["public.filename-extension": [name]],
                ] as [String: Any]
            }
        }
        return info
    }
}
