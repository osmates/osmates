import CryptoKit
import Foundation
import OSMatesDomain

// AWS Signature Version 4 in the Authorization header, as AWS's "Create a signed AWS API request" and S3's "Signature
// Calculations for the Authorization Header" give it. The path is the caller's, encoded once and never normalized, as
// S3 takes it; no presigned URL and no chunked payload (ADR-0260 point 3).
struct SignatureV4: Sendable {
    static let algorithm = "AWS4-HMAC-SHA256"
    static let emptyPayloadHash = SHA256.hash(data: Data()).hexText

    struct Signed: Hashable, Sendable {
        var canonicalRequest: String
        var stringToSign: String
        var signature: String
        var authorization: String
        // x-amz-date and a session's x-amz-security-token, which the signature covers and the request carries.
        var headers: [String: String]
    }

    var credential: S3Credential
    var region: String
    var service: String

    // `path` is the canonical URI as `encoded(_:keepingSlashes:)` wrote it; `query` and `headers` are unencoded, and
    // `headers` holds Host and every other field to sign.
    func sign(
        _ method: String, path: String, query: [(name: String, value: String)],
        headers: [(name: String, value: String)], payloadHash: String, at date: Date
    ) -> Signed {
        let time = date.formatted(Self.timeFormat)
        let scope = "\(time.prefix(8))/\(region)/\(service)/aws4_request"
        var added = ["x-amz-date": time]
        if let token = credential.sessionToken {
            added["x-amz-security-token"] = token
        }
        let fields = Self.canonicalHeaders(headers + added.map { ($0.key, $0.value) })
        let signedHeaders = fields.map(\.name).joined(separator: ";")
        let canonicalRequest = [
            method, path, Self.canonicalQuery(query), fields.map { "\($0.name):\($0.value)\n" }.joined(),
            signedHeaders, payloadHash,
        ].joined(separator: "\n")
        let stringToSign = [Self.algorithm, time, scope, SHA256.hash(data: Data(canonicalRequest.utf8)).hexText]
            .joined(separator: "\n")
        var key = SymmetricKey(data: Data("AWS4\(credential.secret)".utf8))
        for part in [String(time.prefix(8)), region, service, "aws4_request"] {
            key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: Data(part.utf8), using: key))
        }
        let signature = HMAC<SHA256>.authenticationCode(for: Data(stringToSign.utf8), using: key).hexText
        return Signed(
            canonicalRequest: canonicalRequest, stringToSign: stringToSign, signature: signature,
            authorization: "\(Self.algorithm) Credential=\(credential.accessKeyID)/\(scope), "
                + "SignedHeaders=\(signedHeaders), Signature=\(signature)",
            headers: added)
    }

    // Names in lowercase and in order, each value trimmed with its runs of spaces made one, and the values of a name
    // that comes more than once joined with commas in the order they came.
    static func canonicalHeaders(_ headers: [(name: String, value: String)]) -> [(name: String, value: String)] {
        var values: [String: [String]] = [:]
        for (name, value) in headers {
            values[name.lowercased(), default: []].append(
                value.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " "))
        }
        return values.keys.sorted().map { ($0, values[$0, default: []].joined(separator: ",")) }
    }

    // Each name and value encoded, then sorted by name and by value.
    static func canonicalQuery(_ items: [(name: String, value: String)]) -> String {
        items.map { (encoded($0.name), encoded($0.value)) }.sorted { $0 < $1 }.map { "\($0)=\($1)" }
            .joined(separator: "&")
    }

    // UriEncode: every byte but A-Z, a-z, 0-9, '-', '.', '_' and '~' as %XX in uppercase, '/' kept only in a key.
    static func encoded(_ text: String, keepingSlashes: Bool = false) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.utf8.count)
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
                UInt8(ascii: "~"):
                bytes.append(byte)
            case UInt8(ascii: "/") where keepingSlashes:
                bytes.append(byte)
            default:
                bytes += [UInt8(ascii: "%"), hexDigits[Int(byte >> 4)], hexDigits[Int(byte & 0x0F)]]
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static let hexDigits = Array("0123456789ABCDEF".utf8)

    private static let timeFormat = Date.ISO8601FormatStyle(
        dateSeparator: .omitted, dateTimeSeparator: .standard, timeSeparator: .omitted, timeZone: .gmt)
}
