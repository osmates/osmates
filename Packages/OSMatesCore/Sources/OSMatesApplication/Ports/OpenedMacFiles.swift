import Foundation
import OSMatesDomain

// The Mac's files that are open on both sides (ADR-0283). macOS gives a launcher the file the person opened with it, not
// the worker, which so works through the launcher's descriptor.
public protocol OpenedMacFiles: Sendable {
    // Nil once no folder but the Trash holds the file.
    func version(of file: HandedFile) -> MacFileVersion?
    func source(of file: HandedFile) throws -> any HostByteSource
    // In place, so the file keeps its tags, its permissions and what else names it.
    func overwrite(_ file: HandedFile, with staged: String) throws
    func open(_ path: String, writing: Bool) throws -> HandedFile
    // Makes the file, or takes the one there, which the person chose to replace.
    func create(_ path: String) throws -> HandedFile
    // False for a file by whose name the Mac would run, install or mount it, or follow it elsewhere.
    func opensOnMac(_ name: String) -> Bool
    // The same of a file on the Mac, whose permissions can also make it a program.
    func opensOnMac(at path: String) -> Bool
    // With the Mac's app for it.
    func show(_ path: String) async throws
}

public protocol OpenedFileStore: Sendable {
    // Nil when there is none, or none this build reads.
    func load(from folder: URL) -> OpenedFileRecords?
    func save(_ records: OpenedFileRecords, in folder: URL) throws
}

// Why a save in Windows does not go into the Mac's file by itself.
public enum UnsavedFileProblem: Hashable, Sendable {
    case changedOnMac
    case readOnly
    case gone
    case notWritten(FailureReason)
}

public enum OpenedFileChoice: Hashable, Sendable {
    case replace
    case saveCopy(path: String)
    case discard
    // Nobody answered, as the window or the worker went: it is asked again.
    case unanswered
}

public enum OpenedFileStep: Hashable, Sendable {
    case opening
    case saving
}

// What the worker's windows ask and tell the person.
public struct OpenedFileQuestions: Sendable {
    // Whether one of the machine's windows has the person's attention.
    public var mayAsk: @Sendable () async -> Bool
    public var openOnMac: @Sendable (_ name: String) async -> Bool
    public var choose: @Sendable (_ name: String, _ problem: UnsavedFileProblem) async -> OpenedFileChoice
    // A Mac app's save that went into Windows under another name, as the guest's file had changed.
    public var savedBeside: @Sendable (_ name: String, _ newName: String) async -> Void
    public var tell: @Sendable (OpenedFileStep, FailureReason) async -> Void

    public init(
        mayAsk: @escaping @Sendable () async -> Bool, openOnMac: @escaping @Sendable (_ name: String) async -> Bool,
        choose: @escaping @Sendable (_ name: String, _ problem: UnsavedFileProblem) async -> OpenedFileChoice,
        savedBeside: @escaping @Sendable (_ name: String, _ newName: String) async -> Void,
        tell: @escaping @Sendable (OpenedFileStep, FailureReason) async -> Void
    ) {
        self.mayAsk = mayAsk
        self.openOnMac = openOnMac
        self.choose = choose
        self.savedBeside = savedBeside
        self.tell = tell
    }
}
