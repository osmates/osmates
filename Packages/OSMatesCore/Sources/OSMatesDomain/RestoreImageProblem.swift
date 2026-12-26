import Foundation

// Why Virtualization.framework does not install macOS from an IPSW (ADR-0104).
public enum RestoreImageProblem: Codable, Hashable, Sendable {
    case unsupported(build: String)
    // VZErrorRestoreImageLoadFailed and VZErrorInvalidRestoreImage.
    case unreadable(code: Int)
    // VZErrorInstallationRequiresUpdate.
    case needsHostUpdate
    // A macOS 27 image on a Mac older than this version (ADR-0221).
    case needsMacOS(MacOSVersion)

    // VZError.h's VZErrorRestoreImageLoadFailed, VZErrorInvalidRestoreImage and VZErrorInstallationRequiresUpdate.
    public static let loadFailed = 10004
    public static let invalid = 10005
    public static let requiresUpdate = 10006

    public init?(frameworkCode code: Int) {
        switch code {
        case Self.loadFailed, Self.invalid: self = .unreadable(code: code)
        case Self.requiresUpdate: self = .needsHostUpdate
        default: return nil
        }
    }

    public func explanation(file: String, creation: String, in words: Wording = .english) -> Explanation {
        let problem: String.LocalizationValue =
            switch self {
            case .unsupported(let build): "This Mac cannot run macOS \(build) from \(file)."
            case .unreadable(let code):
                "Apple Virtualization could not read \(file) as a restore image (\(String(code)))."
            case .needsHostUpdate: "Installing macOS from \(file) needs a software update of this Mac first."
            case .needsMacOS(let version):
                """
                This Mac doesn't install or run macOS 27, which needs macOS \(version.shortDescription) or \
                later.
                """
            }
        let suggestion: String.LocalizationValue =
            switch self {
            case .unsupported: "Use an IPSW of a macOS this Mac runs, such as the latest one from Apple."
            case .unreadable: "Download the IPSW again, or use another one."
            case .needsHostUpdate, .needsMacOS:
                "Update this Mac in System Settings > General > Software Update, or install an older macOS."
            }
        return words.explanation(
            problem: problem, suggestion: suggestion, actions: [.resumeCreation(name: creation, file: .ipsw)],
            kind: .wrongInput)
    }
}

// An adapter throws it, which the library words with the creation and its file.
extension RestoreImageProblem: Error, Worded {
    public func description(in words: Wording) -> String {
        explanation(file: words("the restore image"), creation: "", in: words).problem.description
    }
}
