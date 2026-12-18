import CryptoKit
import Foundation

// Where a store is: an S3-compatible endpoint, its region and bucket, how the bucket is addressed, and the prefix the
// person picked, under which every object lies (ADR-0260 points 2 and 3).
public struct RoamingStoreLocation: Codable, Hashable, Sendable {
    public static let longestPrefix = 256

    public var endpoint: URL
    public var region: String
    public var bucket: String
    // No slash at either end; empty for the bucket's root.
    public var prefix: String
    public var pathStyle: Bool

    // The prefix takes letters, digits, `-`, `_`, `.` and `/`, and loses a slash at either end.
    public init(endpoint: URL, region: String, bucket: String, prefix: String = "", pathStyle: Bool = false)
        throws(RoamingProblem)
    {
        let trimmed = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard trimmed.utf8.count <= Self.longestPrefix, trimmed.utf8.allSatisfy(Self.isPrefixByte),
            trimmed.isEmpty || segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else {
            throw .storeRefused(
                store: bucket, status: nil, code: "",
                reason: "a prefix is letters, digits, -, _, . and / between names, at most \(Self.longestPrefix) bytes")
        }
        self.endpoint = endpoint
        self.region = region
        self.bucket = bucket
        self.prefix = trimmed
        self.pathStyle = pathStyle
    }

    enum CodingKeys: String, CodingKey {
        case endpoint, region, bucket, prefix, pathStyle
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            endpoint: container.decode(URL.self, forKey: .endpoint),
            region: container.decode(String.self, forKey: .region),
            bucket: container.decode(String.self, forKey: .bucket),
            prefix: container.decode(String.self, forKey: .prefix),
            pathStyle: container.decode(Bool.self, forKey: .pathStyle))
    }

    // An object's key in the bucket.
    public func key(_ relative: String) -> String {
        prefix.isEmpty ? relative : prefix + "/" + relative
    }

    public var tier: RoamingTier {
        RoamingTier(endpoint: endpoint)
    }

    private static func isPrefixByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
            UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."),
            UInt8(ascii: "/"):
            true
        default: false
        }
    }
}

// The name a person gives a store on this Mac, as commands take it.
public enum RoamingStoreName {
    public static let longest = 64

    public static func isValid(_ name: String) -> Bool {
        (1...longest).contains(name.utf8.count) && name.first != "-" && name.first != "."
            && name.utf8.allSatisfy { byte in
                switch byte {
                case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                    UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."):
                    true
                default: false
                }
            }
    }
}

// The providers whose documentation promises conditional writes on PutObject (ADR-0260 point 4). The probe decides
// whether a store is used; the endpoint's host only labels it.
public enum RoamingProvider: String, Codable, Hashable, Sendable, CaseIterable {
    case amazonS3, cloudflareR2, tigris, scaleway, ovhcloud, idriveE2

    public var title: String {
        switch self {
        case .amazonS3: "Amazon S3"
        case .cloudflareR2: "Cloudflare R2"
        case .tigris: "Tigris"
        case .scaleway: "Scaleway"
        case .ovhcloud: "OVHcloud"
        case .idriveE2: "IDrive e2"
        }
    }
}

// A store's label by its endpoint's host: a provider that documents conditional writes, or one that only passed the
// probe, such as a MinIO AIStor at a host of the person's own.
public struct RoamingTier: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case documented, probeOnly
    }

    public var kind: Kind
    public var provider: RoamingProvider?

    public init(kind: Kind, provider: RoamingProvider? = nil) {
        self.kind = kind
        self.provider = provider
    }

    public init(endpoint: URL) {
        let provider = RoamingEndpoint(endpoint).provider
        self.init(kind: provider == nil ? .probeOnly : .documented, provider: provider)
    }
}

// What an endpoint's host says of it.
public struct RoamingEndpoint: Hashable, Sendable {
    public let host: String

    public init(_ endpoint: URL) {
        host = endpoint.host()?.lowercased() ?? ""
    }

    // The endpoints OSMates refuses whatever the probe says: Google Cloud Storage's S3 endpoint takes conditional
    // headers on reads only, DigitalOcean Spaces ignores If-Match, and an S3 Multi-Region Access Point replicates
    // between Regions (ADR-0260 point 4).
    public var refusal: String? {
        if host == "storage.googleapis.com" || host.hasSuffix(".storage.googleapis.com") {
            return "Google Cloud Storage's S3 endpoint doesn't check the conditions of a write"
        }
        if host.hasSuffix(".digitaloceanspaces.com") {
            return "DigitalOcean Spaces doesn't check the conditions of a write"
        }
        if host.hasSuffix(".accesspoint.s3-global.amazonaws.com") {
            return "an S3 Multi-Region Access Point replicates writes between Regions"
        }
        return nil
    }

    public var provider: RoamingProvider? {
        let labels = host.split(separator: ".").map(String.init)
        guard refusal == nil, labels.count >= 2 else { return nil }
        if host == "s3.amazonaws.com"
            || (labels.first.map { $0 == "s3" || $0.hasPrefix("s3-") } == true
                && (host.hasSuffix(".amazonaws.com") || host.hasSuffix(".amazonaws.com.cn"))
                && !labels.contains("s3-accelerate") && !labels.contains(where: { $0.hasPrefix("s3express") }))
        {
            return .amazonS3
        }
        if host.hasSuffix(".r2.cloudflarestorage.com") { return .cloudflareR2 }
        if host == "fly.storage.tigris.dev" || host == "t3.storage.dev" { return .tigris }
        if labels.first == "s3", host.hasSuffix(".scw.cloud") { return .scaleway }
        if labels.first == "s3", host.hasSuffix(".cloud.ovh.net") || host.hasSuffix(".cloud.ovh.us") {
            return .ovhcloud
        }
        if labels.last == "com", labels.dropLast().last?.hasPrefix("idrivee2") == true { return .idriveE2 }
        return nil
    }
}

// The objects of a store, each under the store's prefix (ADR-0260 point 2).
public enum RoamingObjectKey {
    // Rosters, requests, key protectors and the store's own record are small; a larger object isn't read.
    public static let smallObjectLimit = 1 << 20

    public static let store = "store.json"
    public static let rosters = "rosters/"
    public static let requests = "requests/"
    public static let machines = "machines/"
    public static let probe = "probe/"

    public static func roster(_ number: UInt64) -> String {
        rosters + "\(number).json"
    }

    // The roster's number of `rosters/<n>.json`, nil for any other key.
    public static func rosterNumber(_ key: String) -> UInt64? {
        guard key.hasPrefix(rosters), key.hasSuffix(".json") else { return nil }
        let text = key.dropFirst(rosters.count).dropLast(".json".count)
        guard text.isASCIIDigits(), text.first != "0", let number = UInt64(text) else { return nil }
        return number
    }

    public static func request(_ device: String) -> String {
        requests + device + ".json"
    }

    public static func pointer(_ roamingID: String) -> String {
        machines + roamingID + "/pointer.json"
    }

    public static func keyProtectors(_ roamingID: String) -> String {
        machines + roamingID + "/keys/"
    }

    public static func keyProtector(_ roamingID: String, epoch: UInt64) -> String {
        keyProtectors(roamingID) + "\(epoch).json"
    }

    public static func machine(_ roamingID: String) -> String {
        machines + roamingID + "/"
    }

    public static func manifests(_ roamingID: String) -> String {
        machine(roamingID) + "manifests/"
    }

    public static func manifest(_ roamingID: String, _ digest: String) -> String {
        manifests(roamingID) + digest
    }

    public static func file(_ roamingID: String, _ digest: String) -> String {
        machine(roamingID) + "files/" + digest
    }

    public static func chunk(_ roamingID: String, _ id: ChunkID) -> String {
        machine(roamingID) + "chunks/" + id.description
    }

    // The machine of `machines/<roamingID>/pointer.json`, nil for any other key.
    public static func pointerOwner(_ key: String) -> String? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "machines", parts[2] == "pointer.json", RoamingIDs.isID(parts[1]) else {
            return nil
        }
        return String(parts[1])
    }

    // The machine and the epoch of `machines/<roamingID>/keys/<epoch>.json`, nil for any other key.
    public static func keyProtectorPlace(_ key: String) -> (roamingID: String, epoch: UInt64)? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "machines", parts[2] == "keys", RoamingIDs.isID(parts[1]),
            parts[3].hasSuffix(".json")
        else { return nil }
        let epoch = parts[3].dropLast(".json".count)
        guard epoch.isASCIIDigits(), epoch.first != "0", let number = UInt64(epoch) else { return nil }
        return (String(parts[1]), number)
    }
}

// The random IDs of a store, a Mac and a roaming machine: 16 bytes, as 32 lowercase hexadecimal digits.
public enum RoamingIDs {
    public static let size = 16

    public static func make() -> String {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.hexText
    }

    public static func isID(_ text: some StringProtocol) -> Bool {
        text.isASCIIHex(count: size * 2, allowingUppercase: false)
    }
}

// store.json: the store's random ID and the format of what it holds, created once (ADR-0260 point 2).
public struct RoamingStoreFile: Codable, Hashable, Sendable {
    public static let format = 1

    public var format: Int
    public var store: String

    public init(store: String = RoamingIDs.make()) {
        format = Self.format
        self.store = store
    }

    public init(json: Data) throws(JOSE.Problem) {
        self = try JOSE.decode(Self.self, from: json, "store.json")
        guard format == Self.format else { throw .unsupported("store format \(format)") }
        guard RoamingIDs.isID(store) else { throw .malformed("store.json's store is not an ID") }
    }

    public func encoded() throws -> Data {
        try JOSE.encode(self)
    }
}

// What two people compare to know they see the same Mac and the same store: a SHA-256, shown as its first 16
// hexadecimal digits as a paired Mac's is (ADR-0260 point 7, ADR-0151).
public enum RoamingFingerprint {
    // Of a Mac's device ID and public keys: the ID's text, its key agreement key's point, then its signing key's. A
    // request that names another Mac's device ID with its own keys shows another fingerprint.
    public static func device(_ device: String, agreementKey: JWK, signingKey: JWK) throws(JOSE.Problem)
        -> DeviceFingerprint
    {
        let points = try agreementKey.agreementKey().x963Representation + signingKey.signingKey().x963Representation
        guard let fingerprint = DeviceFingerprint(hex: SHA256.hash(data: Data(device.utf8) + points).hexText) else {
            preconditionFailure("a SHA-256 is 64 hexadecimal digits")
        }
        return fingerprint
    }
}

extension DeviceFingerprint {
    // What a person confirmed, as typed: at least the 16 digits shown, spaces and case aside.
    public func matches(_ typed: String) -> Bool {
        let digits = typed.filter { !$0.isWhitespace }.lowercased()
        return digits.count >= 16 && hex.hasPrefix(digits)
    }
}
