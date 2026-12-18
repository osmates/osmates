import Foundation

// A bucket at an S3-compatible endpoint. The region goes into every signature, and the addressing puts the bucket's
// name in the path or in the host, as S3's "Virtual hosting of general purpose buckets" describes (ADR-0260 point 3).
public struct S3Bucket: Hashable, Sendable {
    public enum Addressing: Hashable, Sendable {
        // https://<endpoint>/<bucket>/<key>
        case path
        // https://<bucket>.<endpoint>/<key>
        case virtualHosted
    }

    public var endpoint: URL
    public var region: String
    public var name: String
    public var addressing: Addressing

    public init(endpoint: URL, region: String, name: String, addressing: Addressing) {
        self.endpoint = endpoint
        self.region = region
        self.name = name
        self.addressing = addressing
    }

    // HTTPS to every endpoint, plain HTTP only to this Mac. An endpoint is a scheme, a host and a port: a path of its
    // own would shift every key.
    func check() throws {
        let scheme = endpoint.scheme?.lowercased()
        guard let host = endpoint.host(), !host.isEmpty, scheme == "https" || scheme == "http",
            endpoint.user() == nil, endpoint.password() == nil, endpoint.query() == nil, endpoint.fragment() == nil,
            ["", "/"].contains(endpoint.path(percentEncoded: true))
        else {
            throw S3Error.invalidBucket("\(endpoint.absoluteString) is not an endpoint's address")
        }
        guard scheme == "https" || OCIRegistryClient.isLoopback(host) else {
            throw S3Error.insecure(endpoint: endpoint.absoluteString)
        }
        guard !region.isEmpty, region.utf8.allSatisfy(Self.isRegionByte) else {
            throw S3Error.invalidBucket("\(region) is not a region")
        }
        switch addressing {
        case .path:
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else {
                throw S3Error.invalidBucket("\(name) is not a bucket's name")
            }
        case .virtualHosted:
            // The provider's wildcard certificate covers one label, so a name with dots fails TLS.
            guard (3...63).contains(name.utf8.count), name.utf8.allSatisfy(Self.isLabelByte),
                name.first != "-", name.last != "-", scheme == "http" || !name.contains(".")
            else {
                throw S3Error.invalidBucket("\(name) can't be a host name's first label; use path-style addressing")
            }
            guard !host.contains(":"), !host.utf8.allSatisfy({ $0 == UInt8(ascii: ".") || Self.isDigit($0) }) else {
                throw S3Error.invalidBucket("an IP address has no host name to put \(name) in")
            }
        }
    }

    // S3's limit is 1,024 bytes. A "." or ".." segment is refused, since S3 keeps it and a URL may resolve it away.
    static func check(key: String) throws {
        let segments = key.split(separator: "/", omittingEmptySubsequences: false)
        guard !key.isEmpty, key.utf8.count <= 1024, !segments.contains("."), !segments.contains("..") else {
            throw S3Error.invalidKey(key)
        }
    }

    // A request's URL, its path as signed and its Host. The key is encoded once with its slashes kept, and the query is
    // the canonical one, so the URL carries exactly what the signature covers.
    func target(for key: String?, query: [(name: String, value: String)]) throws -> (
        url: URL, path: String, host: String
    ) {
        let base = endpoint.host()?.lowercased() ?? ""
        var host = base.contains(":") ? "[\(base)]" : base
        var path = ""
        switch addressing {
        case .path:
            path = "/" + SignatureV4.encoded(name)
        case .virtualHosted:
            host = "\(name).\(host)"
        }
        if let key {
            try Self.check(key: key)
            path += "/" + SignatureV4.encoded(key, keepingSlashes: true)
        }
        var components = URLComponents()
        components.scheme = endpoint.scheme?.lowercased()
        components.percentEncodedHost = host
        let defaultPort = components.scheme == "https" ? 443 : 80
        components.port = endpoint.port.flatMap { $0 == defaultPort ? nil : $0 }
        components.percentEncodedPath = path.isEmpty ? "/" : path
        let canonicalQuery = SignatureV4.canonicalQuery(query)
        components.percentEncodedQuery = canonicalQuery.isEmpty ? nil : canonicalQuery
        guard let url = components.url else { throw S3Error.invalidKey(key ?? "") }
        return (url, components.percentEncodedPath, host + (components.port.map { ":\($0)" } ?? ""))
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }

    private static func isLabelByte(_ byte: UInt8) -> Bool {
        isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || byte == UInt8(ascii: "-")
            || byte == UInt8(ascii: ".")
    }

    // AWS's codes, R2's `auto`, and the other providers' own, such as `fr-par` or `GRA`.
    private static func isRegionByte(_ byte: UInt8) -> Bool {
        byte != UInt8(ascii: ".")
            && (isLabelByte(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || byte == UInt8(ascii: "_"))
    }
}

// A provider's access key, as the person typed it on this Mac. Nothing prints its secret (ADR-0260 point 5).
public struct S3Credential: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
    CustomReflectable
{
    public var accessKeyID: String
    public var secret: String
    // A temporary credential's token, sent and signed as x-amz-security-token.
    public var sessionToken: String?

    public init(accessKeyID: String, secret: String, sessionToken: String? = nil) {
        self.accessKeyID = accessKeyID
        self.secret = secret
        self.sessionToken = sessionToken
    }

    public var description: String {
        "access key \(accessKeyID)" + (sessionToken == nil ? "" : " with a session token")
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}
