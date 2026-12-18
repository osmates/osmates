import CryptoKit
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesImages

// awslabs/aws-c-auth's Signature Version 4 suite, run as its own runner runs it: the canonical headers, the query and
// the string to sign of 38 requests, beside S3's own examples in SignatureV4Tests (ADR-0260 point 3).
@Suite(.timeLimit(.minutes(1))) struct SigningSuiteTests {
    static let cases = [
        "get-header-key-duplicate", "get-header-value-multiline", "get-header-value-order", "get-header-value-trim",
        "get-relative-normalized", "get-relative-relative-normalized", "get-relative-relative-unnormalized",
        "get-relative-unnormalized", "get-slash-dot-slash-normalized", "get-slash-dot-slash-unnormalized",
        "get-slash-normalized", "get-slash-pointless-dot-normalized", "get-slash-pointless-dot-unnormalized",
        "get-slash-unnormalized", "get-slashes-normalized", "get-slashes-unnormalized", "get-space-normalized",
        "get-space-unnormalized", "get-unreserved", "get-utf8", "get-vanilla", "get-vanilla-empty-query-key",
        "get-vanilla-query", "get-vanilla-query-order-encoded", "get-vanilla-query-order-key-case",
        "get-vanilla-query-unreserved", "get-vanilla-utf8-query", "get-vanilla-with-session-token",
        "post-header-key-case", "post-header-key-sort", "post-header-value-case", "post-sts-header-after",
        "post-sts-header-before", "post-vanilla", "post-vanilla-empty-query-value", "post-vanilla-query",
        "post-x-www-form-urlencoded", "post-x-www-form-urlencoded-parameters",
    ]

    struct Context: Decodable {
        struct Credentials: Decodable {
            var accessKeyID: String
            var secretAccessKey: String
            var token: String?

            enum CodingKeys: String, CodingKey {
                case accessKeyID = "access_key_id"
                case secretAccessKey = "secret_access_key"
                case token
            }
        }

        var credentials: Credentials
        var normalize: Bool
        var omitSessionToken: Bool?
        var region: String
        var service: String
        var signBody: Bool
        var timestamp: String

        enum CodingKeys: String, CodingKey {
            case credentials
            case normalize
            case omitSessionToken = "omit_session_token"
            case region
            case service
            case signBody = "sign_body"
            case timestamp
        }
    }

    struct Request {
        var method: String
        var path: String
        var query: [(name: String, value: String)]
        var headers: [(name: String, value: String)]
        var body: Data
    }

    static func folder() throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/aws-signing-test-suite/v4", withExtension: nil))
    }

    static func text(_ name: String, _ file: String) throws -> String {
        String(decoding: try Data(contentsOf: folder().appending(path: "\(name)/\(file)")), as: UTF8.self)
    }

    // `request.txt` as HTTP/1.1 writes a request: a line that starts with a space continues the field before it
    // (RFC 9112 5.2), and the target's query is decoded, since the signer encodes it.
    static func request(_ text: String) throws -> Request {
        let parts = text.split(separator: "\n\n", maxSplits: 1, omittingEmptySubsequences: false)
        var lines = parts[0].split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let start = lines.removeFirst()
        let method = String(start.prefix { $0 != " " })
        let target = start.dropFirst(method.count + 1).dropLast(" HTTP/1.1".count)
        let path = String(target.prefix { $0 != "?" })
        let query = target.dropFirst(path.count + 1).split(separator: "&").map { item in
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (
                name: String(pair[0]).removingPercentEncoding ?? String(pair[0]),
                value: pair.count > 1 ? String(pair[1]).removingPercentEncoding ?? String(pair[1]) : ""
            )
        }
        var headers: [(name: String, value: String)] = []
        for line in lines where !line.isEmpty {
            if line.first == " " || line.first == "\t", let last = headers.popLast() {
                headers.append((last.name, last.value + " " + line.trimmingCharacters(in: .whitespaces)))
            } else {
                let field = try #require(line.firstIndex(of: ":"))
                headers.append((String(line[..<field]), String(line[line.index(after: field)...])))
            }
        }
        return Request(
            method: method, path: path, query: query, headers: headers,
            body: parts.count > 1 ? Data(parts[1].utf8) : Data())
    }

    // The suite's normalizing, which S3 never asks for: dot segments resolved and empty segments dropped.
    static func normalized(_ path: String) -> String {
        var segments: [Substring] = []
        for segment in path.split(separator: "/") where segment != "." {
            if segment == ".." {
                _ = segments.popLast()
            } else {
                segments.append(segment)
            }
        }
        let joined = "/" + segments.joined(separator: "/")
        return path.hasSuffix("/") && joined != "/" ? joined + "/" : joined
    }

    @Test(arguments: cases) func signsAsTheSuiteDoes(_ name: String) throws {
        let context = try JSONDecoder().decode(Context.self, from: Data(try Self.text(name, "context.json").utf8))
        let request = try Self.request(try Self.text(name, "request.txt"))
        var headers = request.headers
        var payloadHash = SignatureV4.emptyPayloadHash
        if context.signBody {
            payloadHash = SHA256.hash(data: request.body).hexText
            headers.append(("x-amz-content-sha256", payloadHash))
        }
        // A case that adds its token after signing signs as a credential without one; S3Client always signs it.
        let signer = SignatureV4(
            credential: S3Credential(
                accessKeyID: context.credentials.accessKeyID, secret: context.credentials.secretAccessKey,
                sessionToken: context.omitSessionToken == true ? nil : context.credentials.token),
            region: context.region, service: context.service)
        // request.txt holds each path unencoded, so the runner's second encoding is its only one.
        let path = context.normalize ? Self.normalized(request.path) : request.path
        let signed = signer.sign(
            request.method, path: SignatureV4.encoded(path, keepingSlashes: true), query: request.query,
            headers: headers, payloadHash: payloadHash, at: try Date(context.timestamp, strategy: .iso8601))

        #expect(signed.canonicalRequest == (try Self.text(name, "header-canonical-request.txt")))
        #expect(signed.stringToSign == (try Self.text(name, "header-string-to-sign.txt")))
        #expect(signed.signature == (try Self.text(name, "header-signature.txt")))
        let signedRequest = try Self.text(name, "header-signed-request.txt")
        #expect(
            signedRequest.split(separator: "\n").contains { $0 == "Authorization:\(signed.authorization)" },
            "\(signedRequest)")
    }

    @Test func theFixturesHoldTheCasesThatRun() throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: Self.folder().path(percentEncoded: false))
        #expect(names.sorted() == Self.cases.sorted())
    }
}
