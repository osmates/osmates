import Foundation
import OSMatesApplication
import OSMatesDomain

// A sandbox's status by the API's names.
enum SandboxStatusName: String, Encodable, CaseIterable {
    case queued, pending, assigned, booting, running, pausing, paused, stopping, stopped, deleting, deleted, failed,
        lost

    // What ends a wait for another status.
    static let ends: Set<Self> = [.stopping, .stopped, .deleting, .deleted, .failed, .lost]
    static let exactEnds: Set<Self> = [.stopped, .deleted, .failed, .lost]
    static let failures: Set<Self> = [.failed, .lost]

    // A temporary machine that stops is deleted, so one that stopped is on its way out.
    init(_ state: Sandbox.State) {
        self =
            switch state {
            case .waiting: .queued
            case .preparing: .pending
            case .starting: .booting
            case .running: .running
            case .stopping, .stopped: .deleting
            case .failed: .failed
            }
    }

    init(named name: String) throws {
        guard let status = Self(rawValue: name) else { throw SandboxAPIError.badRequest("There is no status \(name).") }
        self = status
    }
}

extension UUID {
    var wireID: String { uuidString.lowercased() }
}

struct SandboxWire: Encodable {
    static let region = "local"

    struct Lifecycle: Encodable {
        var idleExpirySeconds: Int?
        var onIdleTimeout: String?
        var wakeOnRequest = false

        init(_ sandbox: Sandbox) {
            idleExpirySeconds = sandbox.stopsAfterIdle.map { $0 * 60 }
            onIdleTimeout = sandbox.stopsAfterIdle.map { _ in "delete" }
        }

        enum CodingKeys: String, CodingKey {
            case idleExpirySeconds = "idle_expiry_seconds"
            case onIdleTimeout = "on_idle_timeout"
            case wakeOnRequest = "wake_on_request"
        }
    }

    var id: String
    var name: String
    var status: SandboxStatusName
    var sandboxClass = "linux"
    // The API counts cores of two virtual processors each.
    var cpu: Double
    var coresMax: Double
    var memoryMiB: UInt64
    var diskMiB: UInt64
    var ports: [Int] = []
    var region = Self.region
    var toolbox: String
    var image: String
    var labels: [String: String]
    var user: String?
    var persistent = false
    var error: String?
    var createdAt: Date
    var lifecycle: Lifecycle
    // Only a search's.
    var cursor: String?

    init(_ sandbox: Sandbox, toolbox: String, cursor: String? = nil) {
        id = sandbox.id.wireID
        name = sandbox.name
        status = SandboxStatusName(sandbox.state)
        cpu = Double(sandbox.cpuCount) / 2
        coresMax = Double(sandbox.cpuCount) / 2
        memoryMiB = sandbox.memorySize >> 20
        diskMiB = sandbox.diskSize >> 20
        self.toolbox = toolbox
        image = sandbox.image
        labels = sandbox.labels
        user = sandbox.user
        error = sandbox.failure
        createdAt = sandbox.createdAt
        lifecycle = Lifecycle(sandbox)
        self.cursor = cursor
    }

    enum CodingKeys: String, CodingKey {
        case id, name, status, cpu, labels, user, persistent, error, cursor
        case sandboxClass = "class"
        case coresMax = "cores_max"
        case memoryMiB = "memory_mib"
        case diskMiB = "disk_mib"
        case ports = "port_map"
        case region = "region_id"
        case toolbox = "toolbox_proxy_url"
        case image = "image_ref"
        case createdAt = "created_at"
        case lifecycle = "lifecycle_policy"
    }
}

extension Sandbox {
    var failure: String? {
        if case .failed(let explanation) = state { explanation.description } else { nil }
    }
}

struct SandboxListWire: Encodable {
    var sandboxes: [SandboxWire]
}

struct SandboxPageWire: Encodable {
    var sandboxes: [SandboxWire]
    var total: Int
    var totalRelation = "eq"
    var nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case sandboxes, total
        case totalRelation = "total_relation"
        case nextCursor = "next_cursor"
    }
}

struct SandboxOperationWire: Encodable {
    var id: String
    var status: SandboxStatusName
}

// What a create answers: enough for the SDK to go on without another request.
struct SandboxCreatedWire: Encodable {
    var id: String
    var name: String
    var status: SandboxStatusName
    var region = SandboxWire.region
    var toolbox: String
    var waitCap: Int
    var error: String?
    var lifecycle: SandboxWire.Lifecycle
    var token: String?
    var tokenExpiresAt: Date?

    init(_ sandbox: Sandbox, toolbox: String, waitCap: Int) {
        id = sandbox.id.wireID
        name = sandbox.name
        status = SandboxStatusName(sandbox.state)
        self.toolbox = toolbox
        self.waitCap = waitCap
        error = sandbox.failure
        lifecycle = SandboxWire.Lifecycle(sandbox)
    }

    enum CodingKeys: String, CodingKey {
        case id, name, status, error
        case region = "region_id"
        case toolbox = "toolbox_proxy_url"
        case waitCap = "wait_cap_seconds"
        case lifecycle = "lifecycle_policy"
        case token = "access_token"
        case tokenExpiresAt = "access_token_expires_at"
    }
}

struct SandboxTokenWire: Encodable {
    var token: String
    var expiresAt: Date
    var operations = ["toolbox"]
    // None: a sandbox's ports are not served.
    var ports: [Int] = []
    var type = "Bearer"

    enum CodingKeys: String, CodingKey {
        case operations, ports
        case token = "access_token"
        case expiresAt = "expires_at"
        case type = "token_type"
    }
}
