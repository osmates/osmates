import Foundation

// What a program asks of a container sandbox over the sandbox API beyond a clone's own settings (ADR-0304).
public struct SandboxRequest: Codable, Hashable, Sendable {
    public var record: SandboxRecord
    // Nil keeps the template's.
    public var cpuCount: Int?
    public var memorySize: UInt64?

    public init(record: SandboxRecord, cpuCount: Int? = nil, memorySize: UInt64? = nil) {
        self.record = record
        self.cpuCount = cpuCount
        self.memorySize = memorySize
    }
}

// What its machine keeps of it.
public struct SandboxRecord: Codable, Hashable, Sendable, Identifiable {
    public static let mostLabels = 64
    // Of the labels and of the environment, each as its names and values are long together.
    public static let mostBytes = 64 << 10
    // osmatesd stops it after this many minutes without use, unless the program names others.
    public static let idleMinutes = 15

    // What the program calls it: the clone it asks for may have no machine yet, or wait for the person.
    public var id: UUID
    public var labels: [String: String]
    public var request: SandboxRequestKey?
    // Over the image's, for every program it runs. Kept out of what osmatesd shows, as it may hold secrets.
    public var environment: [String: String]
    // In place of the image's.
    public var user: String?
    // Nil is never.
    public var stopsAfterIdle: Int?

    public init(
        id: UUID = UUID(), labels: [String: String] = [:], request: SandboxRequestKey? = nil,
        environment: [String: String] = [:], user: String? = nil, stopsAfterIdle: Int? = Self.idleMinutes
    ) {
        self.id = id
        self.labels = labels
        self.request = request
        self.environment = environment
        self.user = user
        self.stopsAfterIdle = stopsAfterIdle
    }

    public func validate() throws {
        guard labels.count <= Self.mostLabels, Self.bytes(of: labels) <= Self.mostBytes else {
            throw SandboxRecordError.labels
        }
        guard Self.bytes(of: environment) <= Self.mostBytes else { throw SandboxRecordError.environment }
        try GuestProcessRequest(["/"], environment: environment, user: user).validate()
        if let stopsAfterIdle, !IdleSuspend.minutes.contains(stopsAfterIdle) { throw SandboxRecordError.idle }
    }

    private static func bytes(of pairs: [String: String]) -> Int {
        pairs.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
    }

    // The image's defaults as the sandbox's programs get them.
    public func applied(to image: ContainerDefaults) -> ContainerDefaults {
        var image = image
        image.environment += environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        image.user = user ?? image.user
        return image
    }
}

// A program that asks twice with one key gets one sandbox; the digest is of the whole request.
public struct SandboxRequestKey: Codable, Hashable, Sendable {
    public var key: String
    public var digest: OCIDigest

    public init(key: String, digest: OCIDigest) {
        self.key = key
        self.digest = digest
    }
}

public enum SandboxRecordError: Error, Hashable, Sendable, CustomStringConvertible {
    case labels
    case environment
    case idle

    public var description: String {
        switch self {
        case .labels:
            "A sandbox takes up to \(SandboxRecord.mostLabels) labels of \(SandboxRecord.mostBytes >> 10) KiB together."
        case .environment: "A sandbox takes up to \(SandboxRecord.mostBytes >> 10) KiB of environment."
        case .idle:
            "A sandbox stops after \(IdleSuspend.minutes.lowerBound) to \(IdleSuspend.minutes.upperBound) idle "
                + "minutes, or never."
        }
    }
}

// What osmatesd shows of it.
public struct SandboxDetails: Codable, Hashable, Sendable {
    public var id: UUID
    public var labels: [String: String]
    public var request: SandboxRequestKey?
    public var user: String?
    public var stopsAfterIdle: Int?

    public init(_ record: SandboxRecord) {
        id = record.id
        labels = record.labels
        request = record.request
        user = record.user
        stopsAfterIdle = record.stopsAfterIdle
    }
}
