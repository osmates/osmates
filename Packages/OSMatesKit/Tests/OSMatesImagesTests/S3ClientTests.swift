import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// The S3 client against a bucket in the test process: the store's answers to conditional writes, what is sent again
// and how, and a signature on every request that S3 would check (ADR-0260 points 2, 3 and 6).
@Suite(.timeLimit(.minutes(1))) struct S3ClientTests {
    static let credential = S3Credential(accessKeyID: "AKIDEXAMPLE", secret: "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY")
    static let pointer = "machines/4f1c/pointer.json"

    func client(
        _ fake: FakeS3, addressing: S3Bucket.Addressing = .path, bucket: String? = nil,
        credential: S3Credential = credential, mostPages: Int = 4096
    ) throws -> S3Client {
        try S3Client(
            bucket: S3Bucket(
                endpoint: fake.endpoint, region: "us-east-1", name: bucket ?? fake.bucket, addressing: addressing),
            credential: credential, configuration: FakeS3.configuration, backoff: .zero, mostPages: mostPages)
    }

    // What S3 does with a request: its path, query and signed fields as they arrived, signed again with the secret,
    // give its Authorization, and its body hashes to its x-amz-content-sha256.
    static func isSigned(_ request: FakeS3.Request, by credential: S3Credential = credential) -> Bool {
        guard let authorization = request.headers["authorization"],
            let names = authorization.split(separator: " ").first(where: { $0.hasPrefix("SignedHeaders=") })?
                .dropFirst("SignedHeaders=".count).dropLast().split(separator: ";").map(String.init),
            let time = request.headers["x-amz-date"],
            let date = try? Date(
                time,
                strategy: Date.ISO8601FormatStyle(
                    dateSeparator: .omitted, dateTimeSeparator: .standard, timeSeparator: .omitted, timeZone: .gmt)),
            let payloadHash = request.headers["x-amz-content-sha256"],
            payloadHash == SHA256.hash(data: request.body).hexText
        else { return false }
        let query = request.query.split(separator: "&").map { item in
            let pair = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (
                name: String(pair[0]).removingPercentEncoding ?? "",
                value: pair.count > 1 ? String(pair[1]).removingPercentEncoding ?? "" : ""
            )
        }
        let headers = names.filter { !["x-amz-date", "x-amz-security-token"].contains($0) }.map { name in
            (name: name, value: name == "host" ? request.host : request.headers[name] ?? "")
        }
        let signed = SignatureV4(credential: credential, region: "us-east-1", service: "s3").sign(
            request.method, path: request.path, query: query, headers: headers, payloadHash: payloadHash, at: date)
        return signed.authorization == authorization
            && signed.headers.allSatisfy { request.headers[$0.key] == $0.value }
    }

    // MARK: - Objects

    @Test func writesReadsAndDeletesAnObject() async throws {
        let fake = FakeS3()
        let store = try client(fake)
        let body = Data("{\"generation\":1}".utf8)

        #expect(try await store.create(Self.pointer, body) == .written(etag: FakeS3.etag(of: body)))
        #expect(fake.object(at: Self.pointer) == body)
        #expect(
            try await store.get(Self.pointer, limit: 1 << 20)
                == .found(S3Object(data: body, etag: FakeS3.etag(of: body))))
        #expect(
            try await store.head(Self.pointer) == S3ObjectInfo(etag: FakeS3.etag(of: body), size: UInt64(body.count)))
        try await store.delete(Self.pointer)
        #expect(try await store.get(Self.pointer, limit: 1 << 20) == .missing)
        #expect(try await store.head(Self.pointer) == nil)
        try await store.delete(Self.pointer)

        #expect(fake.requests.map(\.method) == ["PUT", "GET", "HEAD", "DELETE", "GET", "HEAD", "DELETE"])
        #expect(fake.requests.allSatisfy { $0.host == fake.host && $0.path == "/roaming/\(Self.pointer)" })
        #expect(fake.requests.allSatisfy { Self.isSigned($0) })
        #expect(fake.requests[0].headers["if-none-match"] == "*")
        #expect(fake.requests[0].headers["content-type"] == "application/octet-stream")
    }

    @Test func aVirtualHostedBucketIsInTheHost() async throws {
        let fake = FakeS3()
        let store = try client(fake, addressing: .virtualHosted)
        _ = try await store.create("store.json", Data("{}".utf8))
        _ = try await store.list(prefix: "machines/")

        #expect(fake.requests.map(\.host) == ["roaming.\(fake.host)", "roaming.\(fake.host)"])
        #expect(fake.requests.map(\.path) == ["/store.json", "/"])
        #expect(fake.requests[1].query == "list-type=2&prefix=machines%2F")
        #expect(fake.requests.allSatisfy { Self.isSigned($0) })
    }

    // S3 reads the path as the key encoded once and signs it as it arrives.
    @Test func aKeyIsEncodedOnceOnTheWire() async throws {
        let fake = FakeS3()
        let key = "machines/a b/$c%d~ሴ"
        _ = try await client(fake).create(key, Data("x".utf8))

        #expect(fake.requests.map(\.path) == ["/roaming/machines/a%20b/%24c%25d~%E1%88%B4"])
        #expect(fake.object(at: key) == Data("x".utf8))
        #expect(fake.requests.allSatisfy { Self.isSigned($0) })
    }

    // MARK: - Conditional writes

    @Test func aCreateWritesOnlyWhereNothingIs() async throws {
        let fake = FakeS3()
        let store = try client(fake)
        #expect(
            try await store.create("files/a", Data("first".utf8))
                == .written(etag: FakeS3.etag(of: Data("first".utf8))))
        #expect(try await store.create("files/a", Data("second".utf8)) == .exists)
        #expect(fake.object(at: "files/a") == Data("first".utf8))
    }

    // Steps 3 to 7 of the write probe (ADR-0260 point 4).
    @Test func aReplaceNeedsTheETagItRead() async throws {
        let fake = FakeS3()
        let store = try client(fake)
        fake.put(Data("generation 1".utf8), at: Self.pointer)
        guard case .found(let read) = try await store.get(Self.pointer, limit: 1 << 10) else {
            Issue.record("the pointer is there")
            return
        }

        #expect(
            try await store.replace(Self.pointer, Data("x".utf8), ifMatch: "\"0123\"") == .preconditionFailed)
        let next = Data("generation 2".utf8)
        let written = try await store.replace(Self.pointer, next, ifMatch: read.etag)
        #expect(written == .written(etag: FakeS3.etag(of: next)))
        #expect(written != .written(etag: read.etag))
        #expect(
            try await store.replace(Self.pointer, Data("generation 3".utf8), ifMatch: read.etag)
                == .preconditionFailed)
        #expect(
            try await store.get(Self.pointer, limit: 1 << 10)
                == .found(S3Object(data: next, etag: FakeS3.etag(of: next))))
        #expect(
            fake.requests.filter { $0.method == "PUT" }.map { $0.headers["if-match"] } == [
                "\"0123\"", read.etag, read.etag,
            ])
    }

    // S3 answers If-Match on a key with no object with 404, never 412.
    @Test func ifMatchOnAMissingKeyIsMissing() async throws {
        let fake = FakeS3()
        #expect(try await client(fake).replace(Self.pointer, Data("x".utf8), ifMatch: "\"0123\"") == .missing)
        #expect(fake.object(at: Self.pointer) == nil)
    }

    @Test func aReadWithIfMatchOfAnotherETagFails() async throws {
        let fake = FakeS3()
        let body = Data("pointer".utf8)
        fake.put(body, at: Self.pointer)
        let store = try client(fake)
        #expect(try await store.get(Self.pointer, ifMatch: "\"0123\"", limit: 1 << 10) == .preconditionFailed)
        #expect(
            try await store.get(Self.pointer, ifMatch: FakeS3.etag(of: body), limit: 1 << 10)
                == .found(S3Object(data: body, etag: FakeS3.etag(of: body))))
        #expect(try await store.get("missing", ifMatch: "\"0123\"", limit: 1 << 10) == .missing)
    }

    // A 409 is sent again with the If-Match it had: a new ETag would write over a change this Mac never read.
    @Test func aConflictIsSentAgainWithItsIfMatch() async throws {
        let fake = FakeS3()
        fake.put(Data("generation 1".utf8), at: Self.pointer)
        let etag = try #require(fake.etag(at: Self.pointer))
        fake.failNext([.status(409)])
        let next = Data("generation 2".utf8)

        #expect(
            try await client(fake).replace(Self.pointer, next, ifMatch: etag)
                == .written(etag: FakeS3.etag(of: next)))
        let puts = fake.requests.filter { $0.method == "PUT" }
        #expect(puts.count == 2)
        #expect(puts.allSatisfy { $0.headers["if-match"] == etag && $0.body == next && Self.isSigned($0) })
    }

    @Test func aConflictOnEveryAttemptIsAConflict() async throws {
        let fake = FakeS3()
        fake.failNext(Array(repeating: .status(409), count: S3Client.attempts))
        #expect(try await client(fake).create("files/a", Data("x".utf8)) == .conflict)
        #expect(fake.requests.count == S3Client.attempts)
        #expect(fake.object(at: "files/a") == nil)
    }

    // The write committed and its answer was lost: the same request again meets the write it made, and the caller reads
    // the pointer for its writeID (ADR-0260 point 6).
    @Test func aWriteWhoseAnswerWasLostIsSentAgainAsItWas() async throws {
        let fake = FakeS3()
        fake.put(Data("generation 1".utf8), at: Self.pointer)
        let etag = try #require(fake.etag(at: Self.pointer))
        fake.failNext([.lostAnswer(committed: true)])
        let next = Data("generation 2, writeID 7c1e".utf8)

        #expect(try await client(fake).replace(Self.pointer, next, ifMatch: etag) == .preconditionFailed)
        #expect(fake.object(at: Self.pointer) == next)
        let puts = fake.requests.filter { $0.method == "PUT" }
        #expect(puts.count == 2)
        #expect(puts.allSatisfy { $0.headers["if-match"] == etag && $0.body == next && Self.isSigned($0) })
        #expect(puts[0].headers["x-amz-content-sha256"] == puts[1].headers["x-amz-content-sha256"])
    }

    @Test func aWriteThatTimedOutBeforeItCommittedIsWritten() async throws {
        let fake = FakeS3()
        fake.put(Data("generation 1".utf8), at: Self.pointer)
        let etag = try #require(fake.etag(at: Self.pointer))
        fake.failNext([.lostAnswer(committed: false), .lostAnswer(committed: false)])
        let next = Data("generation 2".utf8)

        #expect(
            try await client(fake).replace(Self.pointer, next, ifMatch: etag)
                == .written(etag: FakeS3.etag(of: next)))
        #expect(fake.requests.count == 3)
    }

    @Test func aCreateWhoseAnswerWasLostFindsItsObject() async throws {
        let fake = FakeS3()
        fake.failNext([.lostAnswer(committed: true)])
        let chunk = Data(repeating: 7, count: 4096)
        #expect(try await client(fake).create("chunks/9a", chunk) == .exists)
        #expect(fake.object(at: "chunks/9a") == chunk)
    }

    @Test func aConnectionThatFailsEveryTimeIsUnreachable() async throws {
        let fake = FakeS3()
        fake.failNext(Array(repeating: .lostAnswer(committed: false), count: S3Client.attempts))
        let error = await #expect(throws: S3Error.self) {
            _ = try await client(fake).get(Self.pointer, limit: 1 << 10)
        }
        guard case .unreachable = error else {
            Issue.record("\(String(describing: error)) is not unreachable")
            return
        }
        #expect(fake.requests.count == S3Client.attempts)
    }

    // MARK: - Failures

    @Test func triesAgainAfterTheStoreFails() async throws {
        let fake = FakeS3()
        let body = Data("pointer".utf8)
        fake.put(body, at: Self.pointer)
        fake.failNext([.status(503), .status(500)])
        #expect(
            try await client(fake).get(Self.pointer, limit: 1 << 10)
                == .found(S3Object(data: body, etag: FakeS3.etag(of: body))))

        fake.failNext([.status(429)])
        #expect(
            try await client(fake).create("files/b", body) == .written(etag: FakeS3.etag(of: body)))

        // A HEAD's error has no body to name its code.
        fake.failNext(Array(repeating: .status(503), count: S3Client.attempts))
        await #expect(throws: S3Error.refused(status: 503, code: "", message: "")) {
            _ = try await client(fake).head(Self.pointer)
        }
        #expect(fake.requests.count == 3 + 2 + S3Client.attempts)
    }

    // 501 is how a store without conditional writes may refuse If-None-Match (ADR-0260 point 4, step 2).
    @Test func aRefusalIsNotTriedAgain() async throws {
        let fake = FakeS3()
        fake.failNext([.status(403), .status(501)])
        await #expect(
            throws: S3Error.refused(status: 403, code: "AccessDenied", message: "the fake bucket was told to fail")
        ) {
            _ = try await client(fake).create(Self.pointer, Data("x".utf8))
        }
        await #expect(
            throws: S3Error.refused(status: 501, code: "NotImplemented", message: "the fake bucket was told to fail")
        ) {
            _ = try await client(fake).create(Self.pointer, Data("x".utf8))
        }
        #expect(fake.requests.count == 2)
    }

    @Test func aMissingBucketIsTheStoresRefusal() async throws {
        let fake = FakeS3()
        let store = try client(fake, bucket: "elsewhere")
        await #expect(
            throws: S3Error.refused(status: 404, code: "NoSuchBucket", message: "The specified bucket does not exist")
        ) {
            _ = try await store.get(Self.pointer, limit: 1 << 10)
        }
        await #expect(
            throws: S3Error.refused(status: 404, code: "NoSuchBucket", message: "The specified bucket does not exist")
        ) {
            _ = try await store.replace(Self.pointer, Data("x".utf8), ifMatch: "\"0123\"")
        }
    }

    // A signed request names its host, and a redirect would hand the Authorization to another.
    @Test func neverFollowsARedirect() async throws {
        let fake = FakeS3()
        let elsewhere = FakeS3()
        fake.redirect(to: elsewhere.host)
        let error = await #expect(throws: S3Error.self) {
            _ = try await client(fake).get(Self.pointer, limit: 1 << 10)
        }
        guard case .refused(307, _, _) = error else {
            Issue.record("\(String(describing: error)) is not the redirect")
            return
        }
        #expect(fake.requests.count == 1)
        #expect(elsewhere.requests.isEmpty)
    }

    @Test func aBodyPastItsLimitIsRefused() async throws {
        let fake = FakeS3()
        fake.put(Data(repeating: 1, count: 100), at: "chunks/1")
        await #expect(throws: S3Error.unexpectedAnswer(status: 200, reason: "it sent more than 99 bytes")) {
            _ = try await client(fake).get("chunks/1", limit: 99)
        }
    }

    @Test func anUnsignedReadFindsAPublicBucket() async throws {
        let fake = FakeS3()
        fake.put(Data("probe".utf8), at: "probe/1/a")
        let store = try client(fake)
        #expect(try await store.isPublic("probe/1/a") == false)
        fake.makePublic()
        #expect(try await store.isPublic("probe/1/a"))
        #expect(fake.requests.allSatisfy { $0.method == "GET" && $0.headers["authorization"] == nil })
        #expect(
            fake.requests.allSatisfy { $0.headers["x-amz-date"] == nil && $0.headers["x-amz-content-sha256"] == nil })
    }

    // MARK: - Listing

    @Test func listsEveryPageUnderAPrefix() async throws {
        let fake = FakeS3()
        let keys = (1...5).map { "machines/4f1c/chunks/\($0)" }
        for key in keys {
            fake.put(Data(key.utf8), at: key)
        }
        fake.put(Data("other".utf8), at: "machines/9b2e/chunks/1")
        fake.pageKeys(by: 2)

        let objects = try await client(fake).objects(prefix: "machines/4f1c/chunks/")
        #expect(objects.map(\.key) == keys)
        #expect(objects.map(\.etag) == keys.map { FakeS3.etag(of: Data($0.utf8)) })
        #expect(objects.allSatisfy { $0.size == UInt64($0.key.utf8.count) })

        let pages = fake.requests
        #expect(pages.count == 3)
        #expect(pages.allSatisfy { $0.method == "GET" && $0.path == "/roaming" && Self.isSigned($0) })
        #expect(pages[0].query == "list-type=2&prefix=machines%2F4f1c%2Fchunks%2F")
        #expect(pages[1].query.hasPrefix("continuation-token="))
        #expect(pages[2].query.hasPrefix("continuation-token="))
    }

    // A store that keeps giving new tokens is stopped, as one that gives a token twice is.
    @Test func aListThatGoesOnPastItsPagesIsRefused() async throws {
        let fake = FakeS3()
        for index in 0...3 {
            fake.put(Data(), at: "chunks/\(index)")
        }
        fake.pageKeys(by: 1)

        await #expect(throws: S3Error.unexpectedAnswer(status: 200, reason: "its list went on past 3 pages")) {
            _ = try await client(fake, mostPages: 3).objects(prefix: "chunks/")
        }
        #expect(fake.requests.count == 3)
        #expect(try await client(fake, mostPages: 4).objects(prefix: "chunks/").count == 4)
    }

    // MARK: - Endpoints and credentials

    @Test func plainHTTPGoesOnlyToThisMac() throws {
        for endpoint in ["http://127.0.0.1:9000", "http://localhost:9000", "http://[::1]:9000"] {
            let bucket = S3Bucket(
                endpoint: try #require(URL(string: endpoint)), region: "us-east-1", name: "roaming", addressing: .path)
            _ = try S3Client(bucket: bucket, credential: Self.credential)
        }
        let away = S3Bucket(
            endpoint: try #require(URL(string: "http://s3.example.com")), region: "us-east-1", name: "roaming",
            addressing: .path)
        #expect(throws: S3Error.insecure(endpoint: "http://s3.example.com")) {
            _ = try S3Client(bucket: away, credential: Self.credential)
        }
    }

    @Test func refusesABucketItsAddressingCantCarry() throws {
        let refused = [
            ("https://s3.example.com", "my.bucket", S3Bucket.Addressing.virtualHosted),
            ("https://192.0.2.1", "roaming", .virtualHosted),
            ("https://[2001:db8::1]", "roaming", .virtualHosted),
            ("https://s3.example.com", "Roaming", .virtualHosted),
            ("https://s3.example.com/base", "roaming", .path),
            ("https://s3.example.com?x=1", "roaming", .path),
            ("https://s3.example.com", "a/b", .path),
            ("ftp://s3.example.com", "roaming", .path),
        ]
        for (endpoint, name, addressing) in refused {
            let bucket = S3Bucket(
                endpoint: try #require(URL(string: endpoint)), region: "us-east-1", name: name, addressing: addressing)
            #expect(throws: S3Error.self, "\(endpoint) \(name)") { try bucket.check() }
        }
        let noRegion = S3Bucket(
            endpoint: try #require(URL(string: "https://s3.example.com")), region: "", name: "roaming",
            addressing: .path)
        #expect(throws: S3Error.self) { try noRegion.check() }
    }

    @Test func refusesAKeyS3WouldReadAsAnother() async throws {
        let store = try client(FakeS3())
        for key in ["", "a/../b", "./a", "a/.", String(repeating: "k", count: 1025)] {
            await #expect(throws: S3Error.invalidKey(key)) { _ = try await store.head(key) }
        }
    }

    @Test func addressesEachStyleAndPort() throws {
        let cases: [(String, S3Bucket.Addressing, String, String)] = [
            (
                "https://s3.us-west-2.amazonaws.com", .virtualHosted, "https://roaming.s3.us-west-2.amazonaws.com/a/b",
                "roaming.s3.us-west-2.amazonaws.com"
            ),
            (
                "https://ACCOUNT.r2.cloudflarestorage.com:443/", .path,
                "https://account.r2.cloudflarestorage.com/roaming/a/b", "account.r2.cloudflarestorage.com"
            ),
            ("http://127.0.0.1:9000", .path, "http://127.0.0.1:9000/roaming/a/b", "127.0.0.1:9000"),
            ("http://[::1]:9000", .path, "http://[::1]:9000/roaming/a/b", "[::1]:9000"),
        ]
        for (endpoint, addressing, url, host) in cases {
            let bucket = S3Bucket(
                endpoint: try #require(URL(string: endpoint)), region: "auto", name: "roaming", addressing: addressing)
            try bucket.check()
            let target = try bucket.target(for: "a/b", query: [])
            #expect(target.url.absoluteString == url)
            #expect(target.host == host)
        }
    }

    @Test func sendsAndSignsASessionsToken() async throws {
        let fake = FakeS3()
        let temporary = S3Credential(accessKeyID: "ASIAEXAMPLE", secret: "secret", sessionToken: "FwoGZXIvYXdzE/token=")
        _ = try await client(fake, credential: temporary).head(Self.pointer)

        let request = try #require(fake.requests.first)
        #expect(request.headers["x-amz-security-token"] == "FwoGZXIvYXdzE/token=")
        #expect(request.headers["authorization"]?.contains("x-amz-security-token") == true)
        #expect(Self.isSigned(request, by: temporary))
        #expect(!Self.isSigned(request))
    }

    @Test func aCredentialNeverPrintsItsSecret() {
        let credential = S3Credential(accessKeyID: "AKIDEXAMPLE", secret: "wJalrXUtnFEMI", sessionToken: "FwoGZXIvYXdz")
        for text in [String(describing: credential), String(reflecting: credential), "\(credential)"] {
            #expect(!text.contains("wJalrXUtnFEMI") && !text.contains("FwoGZXIvYXdz"))
        }
    }
}
