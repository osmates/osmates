import CryptoKit
import Foundation

// An app of the guest's Start menu (ADR-0249 point 5).
public struct GuestApp: Codable, Hashable, Sendable {
    // Its parsing name in the apps folder, which `apps/open` and `apps/icon` take.
    public var id: String
    public var name: String
    // The SHA-256 of its icon's pixels, in hexadecimal.
    public var icon: String

    public init(id: String, name: String, icon: String) {
        self.id = id
        self.name = name
        self.icon = icon
    }

    public static let maximumIDUnits = 512
    public static let maximumNameUnits = 128

    // The form `apps/open` and `apps/icon` take, which the host checks before it asks.
    public static func isID(_ id: String) -> Bool {
        (1...maximumIDUnits).contains(id.utf16.count)
    }
}

// The listed apps Windows suggests for files of a type, its default first (ADR-0283).
public struct GuestFileType: Codable, Hashable, Sendable {
    // Lowercase, without its dot.
    public var name: String
    // Places in the list's apps.
    public var apps: [Int]

    public init(name: String, apps: [Int]) {
        self.name = name
        self.apps = apps
    }

    public static let maximumNameBytes = 16
    public static let maximumApps = 3

    private enum CodingKeys: String, CodingKey {
        case name = "extension"
        case apps
    }

    public static func isName(_ name: String) -> Bool {
        (1...maximumNameBytes).contains(name.utf8.count)
            && name.utf8.allSatisfy { byte in
                (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                    || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) || byte == UInt8(ascii: "-")
            }
    }
}

public struct GuestAppList: Codable, Hashable, Sendable {
    public var digest: String
    public var apps: [GuestApp]
    // Nil until the agent has read them, some seconds after the apps.
    public var types: [GuestFileType]?

    public init(digest: String, apps: [GuestApp], types: [GuestFileType]? = nil) {
        self.digest = digest
        self.apps = apps
        self.types = types
    }

    public static let maximumApps = 512
    public static let maximumTypes = 1024

    // Digests and icon hashes are SHA-256 in lowercase hexadecimal, as the agent writes them.
    public static func isHash(_ text: String) -> Bool {
        text.isASCIIHex(count: 64, allowingUppercase: false)
    }

    // ADR-0249 point 6.
    public func validate() throws(GuestAppListError) {
        guard apps.count <= Self.maximumApps else {
            throw .invalid("\(apps.count) apps, more than \(Self.maximumApps)")
        }
        guard Self.isHash(digest) else { throw .invalid("a digest that is not SHA-256") }
        // By UTF-16 units, as Windows compares ids: a String equals one canonically equivalent to it.
        var ids: Set<[UInt16]> = []
        for app in apps {
            guard GuestApp.isID(app.id) else { throw .invalid("an app id of \(app.id.utf16.count) units") }
            guard ids.insert(Array(app.id.utf16)).inserted else { throw .invalid("one app id twice") }
            guard app.name.utf16.count <= GuestApp.maximumNameUnits else {
                throw .invalid("an app name of \(app.name.utf16.count) units")
            }
            guard Self.isHash(app.icon) else { throw .invalid("an icon hash that is not SHA-256") }
        }
        try validateTypes()
    }

    private func validateTypes() throws(GuestAppListError) {
        guard let types else { return }
        guard types.count <= Self.maximumTypes else {
            throw .invalid("\(types.count) file types, more than \(Self.maximumTypes)")
        }
        var names: Set<String> = []
        for type in types {
            guard GuestFileType.isName(type.name) else {
                throw .invalid("a file type of \(type.name.utf8.count) bytes, or with other characters")
            }
            guard names.insert(type.name).inserted else { throw .invalid("the file type \(type.name) twice") }
            guard (1...GuestFileType.maximumApps).contains(type.apps.count),
                type.apps.allSatisfy(apps.indices.contains), Set(type.apps).count == type.apps.count
            else { throw .invalid("apps of the file type \(type.name) that are not in the list") }
        }
    }

    // The types each app's launcher claims, by the app's id: nil while they are still being read.
    public var claims: [String: [LauncherFileType]]? {
        guard let types else { return nil }
        var claims: [String: [LauncherFileType]] = [:]
        for type in types.sorted(by: { $0.name < $1.name }) {
            for index in type.apps where apps.indices.contains(index) {
                claims[apps[index].id, default: []].append(
                    LauncherFileType(name: type.name, leads: index == type.apps.first))
            }
        }
        return claims
    }
}

// An app's icon: premultiplied BGRA, top row first.
public struct GuestAppIcon: Hashable, Sendable {
    public var width: Int
    public var height: Int
    public var hash: String
    public var pixels: Data

    public init(width: Int, height: Int, hash: String, pixels: Data) {
        self.width = width
        self.height = height
        self.hash = hash
        self.pixels = pixels
    }

    // The side `apps/icon` asks for, and the only one it takes.
    public static let side = 256

    // The hash is the pixels' own, so a hash names the same pixels wherever the host keeps them.
    public func validate() throws(GuestAppListError) {
        guard width == Self.side, height == Self.side else {
            throw .invalid("an icon of \(width) x \(height) pixels, not \(Self.side) x \(Self.side)")
        }
        guard pixels.count == width * height * 4 else {
            throw .invalid("an icon of \(pixels.count) bytes for \(width) x \(height) pixels")
        }
        guard GuestAppList.isHash(hash), SHA256.hash(data: pixels).hexText == hash else {
            throw .invalid("an icon whose hash is not its pixels' SHA-256")
        }
    }
}

public enum GuestAppListError: Error, CustomStringConvertible {
    case invalid(String)

    public var description: String {
        switch self {
        case .invalid(let what): "The agent named \(what)."
        }
    }
}
