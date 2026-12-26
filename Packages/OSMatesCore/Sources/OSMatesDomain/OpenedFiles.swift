import Foundation

// A file of the guest, as Open on Mac names it and as a Windows app opens it (ADR-0283).
public enum GuestFileReference: Codable, Hashable, Sendable {
    // From the home folder of the account at the screen, with `/` between names.
    case home(String)
    // On the shares' drive, by its path in the guest.
    case path(String)

    public var isValid: Bool {
        let path =
            switch self {
            case .home(let path), .path(let path): path
            }
        return !path.isEmpty && HomePlace.isPath(path) && !path.unicodeScalars.contains(where: GuestText.isControl)
    }

    public var name: String {
        switch self {
        case .home(let path): path.split(separator: "/").last.map(String.init) ?? path
        case .path(let path): GuestFile.lastComponent(of: path)
        }
    }
}

// What the agent does to a file of the person's home by its version alone (ADR-0283). A refusal is a HomeFileRefusal.
public enum HomeFileChange: Hashable, Sendable {
    // Made in one that is there; one that is there already stays as it is.
    case folder(HomePlace)
    case remove(HomePlace, version: String)
    // The upload of `HomeFileRequest.write`, in the file's own folder, takes the file's place.
    case replace(HomePlace, upload: String, version: String)

    public func validate() throws {
        switch self {
        case .folder(let place): try place.validate()
        case .remove(let place, _): try place.validate()
        case .replace(let place, let upload, _):
            try place.validate()
            try HomeFileRequest.check(upload)
        }
    }
}

public struct MacFileVersion: Codable, Hashable, Sendable {
    public var inode: UInt64
    public var size: UInt64
    public var modifiedSeconds: Int64
    public var modifiedNanoseconds: UInt32

    public init(inode: UInt64, size: UInt64, modifiedSeconds: Int64, modifiedNanoseconds: UInt32) {
        self.inode = inode
        self.size = size
        self.modifiedSeconds = modifiedSeconds
        self.modifiedNanoseconds = modifiedNanoseconds
    }
}

// One file on both sides, and what each side had when they were last the same (ADR-0283).
public struct FileOnBothSides: Codable, Hashable, Sendable {
    public enum Home: String, Codable, Hashable, Sendable {
        // The Mac's file, open in a Windows app through a copy in the guest.
        case mac
        // The guest's file, open in a Mac app through a copy on the Mac.
        case guest
    }

    // As the guest's folder lists it.
    public struct GuestMark: Codable, Hashable, Sendable {
        public var size: UInt64
        public var modified: Date?

        public init(size: UInt64, modified: Date?) {
            self.size = size
            self.modified = modified
        }
    }

    public var id: UUID
    public var home: Home
    public var guest: HomePlace
    public var guestVersion: String
    // Nil until the folder listed the file.
    public var guestMark: GuestMark?
    public var mac: String
    public var macVersion: MacFileVersion
    // The SHA-256 of the content both sides had.
    public var digest: String
    public var isWritable: Bool
    // The copy has changes the file did not get, so nothing removes it.
    public var isUnsaved: Bool
    // When it was last opened or saved.
    public var usedAt: Date

    public init(
        id: UUID = UUID(), home: Home, guest: HomePlace, guestVersion: String, guestMark: GuestMark? = nil,
        mac: String, macVersion: MacFileVersion, digest: String, isWritable: Bool = true, isUnsaved: Bool = false,
        usedAt: Date
    ) {
        self.id = id
        self.home = home
        self.guest = guest
        self.guestVersion = guestVersion
        self.guestMark = guestMark
        self.mac = mac
        self.macVersion = macVersion
        self.digest = digest
        self.isWritable = isWritable
        self.isUnsaved = isUnsaved
        self.usedAt = usedAt
    }

    // The Mac's name of it, whichever side is its home.
    public var name: String {
        (mac as NSString).lastPathComponent
    }
}

public struct OpenedFileRecords: Codable, Hashable, Sendable {
    // The machine's latest revert as the records were written: after another, the guest's copies are older ones.
    public var revertedAt: Date?
    public var files: [FileOnBothSides]

    public init(revertedAt: Date? = nil, files: [FileOnBothSides] = []) {
        self.revertedAt = revertedAt
        self.files = files
    }
}

public enum OpenedFileLimits {
    public static let folder = "Opened from Mac"
    public static let maximumSize: UInt64 = 1 << 30
    public static let maximumFiles = 256
    // What one Open With or drop hands a launcher.
    public static let maximumAtOnce = 64
    public static let kept: TimeInterval = 7 * 24 * 60 * 60

    // Files the Mac runs, installs, mounts or follows to another place: Open on Mac refuses them by name, beside what
    // the Mac's own types say of them.
    public static let refusedExtensions: Set<String> = [
        "action", "app", "applescript", "bash", "bundle", "cdr", "class", "command", "configprofile", "csh", "dfont",
        "dmg", "docset", "download", "dylib", "fileloc", "fish", "framework", "ftploc", "inetloc", "iso", "jar", "jnlp",
        "js", "kext", "ksh", "mobileconfig", "mpkg", "networkconnect", "osax", "pkg", "pl", "plugin", "prefpane",
        "provisionprofile", "ps1", "py", "pyc", "qlgenerator", "rb", "saver", "scpt", "scptd", "service", "sh",
        "shortcut", "sparsebundle", "sparseimage", "tcl", "term", "terminal", "tool", "url", "vncloc", "webloc",
        "workflow", "xip", "xpc", "zsh",
    ]
}

public enum OpenedFileError: Error, Codable, Hashable, Sendable, Worded {
    case tooLarge(name: String)
    case tooMany(Int)
    case noAccount(machine: String)
    case notAFile(name: String)
    case noLongerThere(name: String)
    case outsideHome(name: String)
    case refusedType(name: String)
    case noApp(name: String)
    case notInFront(machine: String)
    case busy
    case justRefused
    case needsLibraryMachine
    case guestRefused(HomeFileRefusal, name: String)

    public func description(in words: Wording) -> String {
        switch self {
        case .tooLarge(let name):
            words("\(words.guest(name)) is larger than 1 GB. Put it in a folder you share with the machine.")
        case .tooMany(let count):
            words("\(count) files are too many at once. Open \(OpenedFileLimits.maximumAtOnce) or fewer.")
        case .noAccount(let machine):
            words("Sign in to Windows on \(machine) first.")
        case .notAFile(let name):
            words("\(words.guest(name)) is not a file.")
        case .noLongerThere(let name):
            words("\(words.guest(name)) is no longer there.")
        case .outsideHome(let name):
            words("\(words.guest(name)) is outside your home folder and the folders you share with this machine.")
        case .refusedType(let name):
            words(
                "\(words.guest(name)) is a kind of file that can run or change things on the Mac. Drag it to the Mac instead."
            )
        case .noApp(let name):
            words("No app on this Mac opens \(words.guest(name)).")
        case .notInFront(let machine):
            words("Bring a window of \(machine) to the front, then choose Open on Mac again.")
        case .busy:
            words("Answer the question on the Mac first.")
        case .justRefused:
            words("The last file was not opened on the Mac. Wait a moment, then try again.")
        case .needsLibraryMachine:
            words("Only machines in the OSMates library open files between Windows and the Mac.")
        case .guestRefused(let refusal, let name):
            switch refusal {
            case .notSignedIn:
                words("Another account is signed in to Windows now, so \(words.guest(name)) cannot be reached.")
            case .noSuchFile: words("\(words.guest(name)) is no longer in Windows.")
            case .outsideHome:
                words("\(words.guest(name)) is outside your home folder and the folders you share with this machine.")
            case .noSpace: words("Windows has no room for \(words.guest(name)).")
            case .denied: words("Windows does not let you change \(words.guest(name)).")
            case .badName: words("Windows cannot hold a file named \(words.guest(name)).")
            case .changed: words("\(words.guest(name)) changed in Windows meanwhile.")
            }
        }
    }
}
