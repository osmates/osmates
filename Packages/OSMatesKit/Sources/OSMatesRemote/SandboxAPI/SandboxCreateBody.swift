import Foundation
import OSMatesApplication
import OSMatesDomain

// An object of a request's body, whose members are taken one by one: what is left at the end is refused by name, since
// the SDK has no other way to hear that a setting was not kept.
struct SandboxBodyFields {
    private var members: [String: Any]
    private let path: String

    init(_ data: Data) throws {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SandboxAPIError.badRequest("The body is not a JSON object.")
        }
        self.init(members: object, path: "")
    }

    private init(members: [String: Any], path: String) {
        // Null is as good as absent everywhere in the API.
        self.members = members.filter { !($0.value is NSNull) }
        self.path = path
    }

    func name(_ field: String) -> String { path + field }

    func wrong(_ field: String, _ what: String) -> SandboxAPIError { .badRequest("\(name(field)) is not \(what).") }

    mutating func string(_ field: String) throws -> String? {
        guard let value = members.removeValue(forKey: field) else { return nil }
        guard let text = value as? String else { throw wrong(field, "a string") }
        return text
    }

    mutating func number(_ field: String) throws -> Double? {
        guard let value = members.removeValue(forKey: field) else { return nil }
        guard let number = value as? NSNumber, !Self.isBool(number), number.doubleValue.isFinite else {
            throw wrong(field, "a number")
        }
        return number.doubleValue
    }

    mutating func integer(_ field: String) throws -> Int? {
        guard let number = try number(field) else { return nil }
        guard number.rounded() == number, abs(number) < 1e15 else { throw wrong(field, "a whole number") }
        return Int(number)
    }

    mutating func bool(_ field: String) throws -> Bool? {
        guard let value = members.removeValue(forKey: field) else { return nil }
        guard let number = value as? NSNumber, Self.isBool(number) else { throw wrong(field, "true or false") }
        return number.boolValue
    }

    mutating func strings(_ field: String) throws -> [String]? {
        guard let value = members.removeValue(forKey: field) else { return nil }
        guard let list = value as? [String] else { throw wrong(field, "a list of strings") }
        return list
    }

    mutating func pairs(_ field: String) throws -> [String: String]? {
        guard let value = members.removeValue(forKey: field) else { return nil }
        guard let pairs = value as? [String: String] else { throw wrong(field, "an object of strings") }
        return pairs
    }

    mutating func object(_ field: String) throws -> SandboxBodyFields? {
        guard let value = members.removeValue(forKey: field) else { return nil }
        guard let object = value as? [String: Any] else { throw wrong(field, "an object") }
        return SandboxBodyFields(members: object, path: "\(name(field)).")
    }

    // What OSMates has nothing for: absent, false and an empty list ask for nothing.
    mutating func refuse(_ fields: String...) throws {
        for field in fields {
            guard let value = members.removeValue(forKey: field) else { continue }
            if let number = value as? NSNumber, Self.isBool(number), !number.boolValue { continue }
            if let list = value as? [Any], list.isEmpty { continue }
            throw SandboxAPIError.badRequest("OSMates has no \(name(field)) for a sandbox.")
        }
    }

    func finish() throws {
        guard let field = members.keys.min() else { return }
        throw SandboxAPIError.badRequest("OSMates does not know \(name(field)).")
    }

    // The same bytes however the program ordered and spaced its members.
    func digest(leavingOut fields: Set<String>) throws -> OCIDigest {
        OCIDigest.of(
            try JSONSerialization.data(
                withJSONObject: members.filter { !fields.contains($0.key) },
                options: [.sortedKeys, .withoutEscapingSlashes]))
    }

    private static func isBool(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }
}

// The body of a create: every member is kept as OSMates can, or refused.
struct SandboxCreateBody {
    static let largest = 1 << 20
    static let defaultWait = 3
    static let longestKey = 256
    // Every container machine's disk, which the guest fills as it writes.
    static let diskMiB = 64 << 10
    private static let regions: Set<String> = [SandboxWire.region, "earth"]
    private static let day = 24 * 60 * 60

    let creation: SandboxCreation
    let waitSeconds: Int

    init(_ data: Data, key: String?, id: UUID = UUID()) throws {
        guard data.count <= Self.largest else {
            throw SandboxAPIError(
                status: 413, code: "CREATE_BODY_TOO_LARGE", message: "A create has at most \(Self.largest >> 20) MiB.")
        }
        var fields = try SandboxBodyFields(data)
        // How long the program waits says nothing of the sandbox.
        let digest = try fields.digest(leavingOut: ["wait_seconds", "idempotency_key"])
        let request = try Self.request(key, fields.string("idempotency_key"), digest)

        waitSeconds = try fields.integer("wait_seconds") ?? Self.defaultWait
        guard waitSeconds >= 0 else { throw fields.wrong("wait_seconds", "0 or more") }
        guard let image = try fields.string("image"), !image.isEmpty else {
            throw SandboxAPIError.badRequest("Name the image: OSMates has no default one.")
        }
        guard !image.hasPrefix("img_") else {
            throw SandboxAPIError.badRequest("image is a registry's reference; OSMates keeps no \(image).")
        }
        let limit = try fields.integer("create_timeout_seconds") ?? -1
        guard limit == -1 || (1...Self.day).contains(limit) else {
            throw fields.wrong("create_timeout_seconds", "-1 or from 1 to \(Self.day)")
        }
        if let region = try fields.string("region_id") { try Self.check(region: region) }
        if let processor = try fields.string("cpu_arch"), !["arm64", "aarch64"].contains(processor) {
            throw SandboxAPIError.badRequest("A sandbox on this Mac is arm64, not \(processor).")
        }
        try fields.refuse(
            "persistent", "spot", "kvm", "desktop", "cpu_type", "ports", "volumes", "secrets", "identity",
            "identity_tokens")

        let lifecycle = try Self.lifecycle(&fields)
        let user = try fields.string("user")
        guard user?.isEmpty != true else { throw fields.wrong("user", "the name of an account") }
        let record = SandboxRecord(
            id: id, labels: try fields.pairs("labels") ?? [:], request: request,
            environment: try fields.pairs("env") ?? [:], user: user,
            stopsAfterIdle: lifecycle.idleMinutes)
        try record.validate()
        let cpuCount = try Self.processors(&fields)
        let memorySize = try Self.memory(&fields)
        try Self.checkDisk(&fields)
        let name = try Self.name(&fields)
        let egress = try Self.egress(&fields)
        try fields.finish()

        let reference: RegistryReference
        do {
            reference = try RegistryReference(parsing: image)
        } catch {
            throw SandboxAPIError.badRequest(error.description)
        }
        creation = SandboxCreation(
            image: reference, name: name,
            request: SandboxRequest(record: record, cpuCount: cpuCount, memorySize: memorySize), egress: egress,
            timeLimitHours: lifecycle.hours, timeout: limit == -1 ? nil : .seconds(limit))
    }

    static func check(region: String) throws {
        guard regions.contains(region) else {
            throw SandboxAPIError(
                status: 400, code: "REGION_NOT_FOUND",
                message: "There is no region \(region): every sandbox runs on this Mac, in \(SandboxWire.region).")
        }
    }

    private static func request(
        _ header: String?, _ member: String?, _ digest: OCIDigest
    ) throws -> SandboxRequestKey? {
        if let header, let member, header != member {
            throw SandboxAPIError.badRequest("Idempotency-Key and idempotency_key differ.")
        }
        guard let key = header ?? member else { return nil }
        guard (1...longestKey).contains(key.utf8.count) else {
            throw SandboxAPIError.badRequest("An idempotency key has 1 to \(longestKey) bytes.")
        }
        return SandboxRequestKey(key: key, digest: digest)
    }

    private static func name(_ fields: inout SandboxBodyFields) throws -> String? {
        guard let asked = try fields.string("name") else { return nil }
        let name = MachineName.normalized(asked)
        if let problem = MachineName.problem(of: name) {
            throw SandboxAPIError.badRequest("name: \(problem.description)")
        }
        return name
    }

    // The machine has what the sandbox may use at most, and the same is reserved for it.
    private static func processors(_ fields: inout SandboxBodyFields) throws -> Int? {
        let reserved = try fields.number("cpu")
        let most = try fields.number("cores_max")
        if let reserved, !(reserved > 0 && reserved <= 512) { throw fields.wrong("cpu", "a number of cores") }
        if let most, !(most > 0 && most <= 512 && (most * 2).rounded() == most * 2) {
            throw fields.wrong("cores_max", "a multiple of 0.5 cores")
        }
        if let reserved, let most, reserved > most { throw fields.wrong("cpu", "at most cores_max") }
        return (most ?? reserved).map { Int(($0 * 2).rounded(.up)) }
    }

    private static func memory(_ fields: inout SandboxBodyFields) throws -> UInt64? {
        let size = try fields.integer("memory_mib")
        let most = try fields.integer("memory_max_mib")
        if let size, !(1...Int(Int32.max)).contains(size) { throw fields.wrong("memory_mib", "a size") }
        if let most {
            guard let size else {
                throw SandboxAPIError.badRequest("memory_max_mib needs memory_mib: a machine's memory has one size.")
            }
            guard most >= size else { throw fields.wrong("memory_max_mib", "at least memory_mib") }
        }
        return size.map { UInt64($0) << 20 }
    }

    private static func checkDisk(_ fields: inout SandboxBodyFields) throws {
        if let size = try fields.integer("disk_mib"), !(1...diskMiB).contains(size) {
            throw SandboxAPIError.badRequest("disk_mib is from 1 to \(diskMiB): every sandbox's disk has \(diskMiB).")
        }
        if let most = try fields.integer("disk_max_mib"), most < diskMiB {
            throw SandboxAPIError.badRequest("disk_max_mib is at least \(diskMiB), which every sandbox's disk has.")
        }
    }

    private static func lifecycle(
        _ fields: inout SandboxBodyFields
    ) throws -> (idleMinutes: Int?, hours: Int?) {
        guard var policy = try fields.object("lifecycle_policy") else { return (SandboxRecord.idleMinutes, nil) }
        for action in ["on_idle_timeout", "on_timeout"] {
            guard let value = try policy.string(action) else { continue }
            // A temporary machine is gone once it stops.
            guard ["stop", "delete"].contains(value) else {
                throw SandboxAPIError.badRequest("\(policy.name(action)) is stop or delete, not \(value).")
            }
        }
        try policy.refuse("wake_on_request")
        var minutes: Int? = SandboxRecord.idleMinutes
        switch try policy.integer("idle_expiry_seconds") {
        case nil: break
        case .some(-1): minutes = nil
        case .some(let seconds):
            guard (1...day).contains(seconds), IdleSuspend.minutes.contains((seconds + 59) / 60) else {
                let range = IdleSuspend.minutes
                throw SandboxAPIError(
                    status: 400, code: "IDLE_OUT_OF_RANGE",
                    message: "\(policy.name("idle_expiry_seconds")) is from \(range.lowerBound * 60) to "
                        + "\(range.upperBound * 60), or -1 for never.")
            }
            minutes = (seconds + 59) / 60
        }
        var hours: Int?
        if let seconds = try policy.integer("timeout_seconds") {
            guard seconds % 3600 == 0, MachineTimeLimit.hours.contains(seconds / 3600) else {
                throw SandboxAPIError.badRequest(
                    "\(policy.name("timeout_seconds")) is a whole number of hours, from 3600 to "
                        + "\(MachineTimeLimit.hours.upperBound * 3600).")
            }
            hours = seconds / 3600
        }
        try policy.finish()
        return (minutes, hours)
    }

    // Nil leaves it to osmatesd. Only what lets out no more than a sandbox's own network does, which osmatesd checks
    // again against the image's template.
    private static func egress(_ fields: inout SandboxBodyFields) throws -> EgressPolicy? {
        guard var policy = try fields.object("network_policy") else { return nil }
        try policy.refuse("outbound_proxy", "passthrough_domains")
        let blocks = try policy.bool("block_all")
        let names = try policy.strings("allow_domains")
        let ranges = try policy.strings("allow_cidrs") ?? []
        try policy.finish()
        guard blocks != nil || names != nil || !ranges.isEmpty else { return nil }
        guard blocks ?? (names != nil) else {
            if names != nil {
                throw SandboxAPIError(
                    status: 400, code: "NETWORK_POLICY_DOMAINS_REQUIRE_BLOCK_ALL",
                    message: "allow_domains goes with block_all.")
            }
            guard ranges.isEmpty else { throw SandboxAPIError.badRequest("allow_cidrs goes with block_all.") }
            throw SandboxAPIError.notEnabled("A sandbox's network is never open; leave block_all out for its own.")
        }
        let rules = try (names ?? []).map(name(rule:)) + ranges.map(range(rule:))
        guard !rules.isEmpty else { return .blocked }
        let asked = EgressPolicy(mode: .allowlist, rules: rules)
        let widest = MachinePreset.agentSandbox.egress(from: .open).policy
        let wider = Set(asked.rules).subtracting(widest.expandedRules)
        guard let first = wider.map(\.description).min() else { return asked }
        throw SandboxAPIError.notEnabled(
            "A program can't let a sandbox reach \(first); only a person on the Mac can allow more than the package "
                + "registries, GitHub and the model providers.")
    }

    private static func name(rule text: String) throws -> EgressRule {
        do {
            let rule = try EgressRule(text.hasSuffix(".") ? String(text.dropLast()) : text)
            guard rule.isNameRule, rule.transport == nil, rule.ports == nil else {
                throw SandboxAPIError.badRequest("allow_domains: \(text) is not a domain.")
            }
            return rule
        } catch let error as EgressRuleError {
            throw SandboxAPIError.badRequest("allow_domains: \(error.description)")
        }
    }

    private static func range(rule text: String) throws -> EgressRule {
        guard let range = IPRange(text), !range.isIPv6 else {
            throw SandboxAPIError.badRequest("allow_cidrs: \(text) is not an IPv4 address or range.")
        }
        do {
            return try EgressRule(destination: .addresses(range))
        } catch {
            throw SandboxAPIError.badRequest("allow_cidrs: \(error.description)")
        }
    }
}
