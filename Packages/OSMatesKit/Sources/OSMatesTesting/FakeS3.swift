import CryptoKit
import Foundation
import OSMatesDomain
import Synchronization

// An S3 bucket in the test process, reached through URLSession by a URLProtocol: PutObject with If-Match or
// If-None-Match: *, GetObject with If-Match, HeadObject, DeleteObject and ListObjectsV2, with S3's XML errors and the
// statuses its conditional writes document. Each bucket answers on hosts of its own, path-style and virtual-hosted, so
// tests run side by side (ADR-0260).
public final class FakeS3: Sendable {
    public struct Request: Sendable, Hashable {
        public var method: String
        public var host: String
        // Percent-encoded, as the request carried them.
        public var path: String
        public var query: String
        // By lowercased name.
        public var headers: [String: String]
        public var body: Data
    }

    // What the next requests meet before the bucket looks at them.
    public enum Failure: Sendable, Hashable {
        // An error with S3's code for the status.
        case status(Int)
        // The connection fails once the bucket applied the request, or before it did.
        case lostAnswer(committed: Bool)
        // The connection fails, and the bucket applies the request just before the next one, as R2 may commit a write
        // or a delete after its timeout.
        case lostAnswerCommittingLater
    }

    // What another client does to a key just before the bucket serves a request to it.
    public enum Interference: Sendable, Hashable {
        case put(Data)
        case delete
    }

    struct Aimed<Value> {
        var method: String
        var key: String
        var value: Value
    }

    // What the bucket makes of a conditional header.
    public enum Conditions: Sendable, Hashable {
        case checked
        // Taken and ignored, as a store without conditional writes does.
        case ignored
        // Answered with this status, as a store that doesn't implement the header does.
        case refused(Int)
    }

    struct Object {
        var data: Data
        var etag: String
        var modified: Date
    }

    enum Answer {
        case response(status: Int, headers: [String: String], body: Data)
        case redirect(URL)
        case lost
    }

    struct Deferred {
        var method: String
        var url: URL
        var asked: String
        var headers: [String: String]
        var body: Data
    }

    struct State {
        var objects: [String: Object] = [:]
        var deferred: [Deferred] = []
        var aimedFailures: [Aimed<Failure>] = []
        var interferences: [Aimed<Interference>] = []
        var hooks: [Aimed<@Sendable () -> Void>] = []
        var conditions = Conditions.checked
        var requests: [Request] = []
        var failures: [Failure] = []
        var pageSize = 1000
        var redirectTo: String?
        var isPublic = false
    }

    public let host: String
    public let bucket: String
    private let state = Mutex(State())

    public init(bucket: String = "roaming") {
        host = "s3-\(UUID().uuidString.lowercased().prefix(12)).test"
        self.bucket = bucket
        Self.served.withLock { served in
            served[host] = self
            served["\(bucket).\(host)"] = self
        }
    }

    public var endpoint: URL {
        URL(string: "https://\(host)") ?? URL(filePath: "/")
    }

    // What a URLSession reaches every fake bucket through.
    public static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FakeS3Protocol.self]
        return configuration
    }

    static let served = Mutex<[String: FakeS3]>([:])

    // MARK: - What a test sets and reads

    public func failNext(_ failures: [Failure]) {
        state.withLock { $0.failures += failures }
    }

    // Failures for the next requests of `method` to `key` alone, in order.
    public func failNext(_ failures: [Failure], method: String, at key: String) {
        state.withLock { $0.aimedFailures += failures.map { Aimed(method: method, key: key, value: $0) } }
    }

    // Applied once, just before the next request of `method` to `key`.
    public func interfere(before method: String, at key: String, _ interference: Interference) {
        state.withLock { $0.interferences.append(Aimed(method: method, key: key, value: interference)) }
    }

    // Run once, outside the bucket's lock, just before the next request of `method` to `key`: what another client or
    // the clock does meanwhile.
    public func before(_ method: String, at key: String, run: @escaping @Sendable () -> Void) {
        state.withLock { $0.hooks.append(Aimed(method: method, key: key, value: run)) }
    }

    // ListObjectsV2 answers at most this many keys a page, as `max-keys` does.
    public func pageKeys(by count: Int) {
        state.withLock { $0.pageSize = count }
    }

    // Every request answers 307 to this host, as S3 does while a new bucket's DNS settles.
    public func redirect(to host: String) {
        state.withLock { $0.redirectTo = host }
    }

    public func takeConditions(_ conditions: Conditions) {
        state.withLock { $0.conditions = conditions }
    }

    // Anyone may read, as a bucket policy that grants s3:GetObject to "*" allows.
    public func makePublic() {
        state.withLock { $0.isPublic = true }
    }

    public func put(_ data: Data, at key: String) {
        state.withLock { $0.objects[key] = Object(data: data, etag: Self.etag(of: data), modified: .now) }
    }

    public func object(at key: String) -> Data? {
        state.withLock { $0.objects[key]?.data }
    }

    public func delete(at key: String) {
        _ = state.withLock { $0.objects.removeValue(forKey: key) }
    }

    public var keys: [String] {
        state.withLock { $0.objects.keys.sorted() }
    }

    public func etag(at key: String) -> String? {
        state.withLock { $0.objects[key]?.etag }
    }

    public var requests: [Request] {
        state.withLock(\.requests)
    }

    // S3's ETag of an object written in one PUT: the MD5 of its bytes, quoted.
    public static func etag(of data: Data) -> String {
        "\"\(Insecure.MD5.hash(data: data).hexText)\""
    }

    // MARK: - Answers

    func respond(method: String, url: URL, headers: [String: String], body: Data) -> Answer {
        let asked = url.host() ?? host
        let fields = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { $1 })
        let key = self.key(of: url, asked: asked)
        let hook = state.withLock { state -> (@Sendable () -> Void)? in
            guard let index = state.hooks.firstIndex(where: { $0.method == method && $0.key == key }) else {
                return nil
            }
            return state.hooks.remove(at: index).value
        }
        hook?()
        return state.withLock { state in
            for deferred in state.deferred {
                _ = serve(
                    &state, method: deferred.method, url: deferred.url, asked: deferred.asked,
                    headers: deferred.headers, body: deferred.body)
            }
            state.deferred = []
            state.requests.append(
                Request(
                    method: method, host: asked, path: url.path(percentEncoded: true),
                    query: url.query(percentEncoded: true) ?? "", headers: fields, body: body))
            if let other = state.redirectTo,
                let target = URL(string: "https://\(other)\(url.path(percentEncoded: true))")
            {
                return .redirect(target)
            }
            guard fields["authorization"] != nil || (state.isPublic && method == "GET") else {
                return Self.error(403, "AccessDenied", "Access Denied", method)
            }
            let key = self.key(of: url, asked: asked)
            if let index = state.interferences.firstIndex(where: { $0.method == method && $0.key == key }) {
                switch state.interferences.remove(at: index).value {
                case .put(let data): state.objects[key] = Object(data: data, etag: Self.etag(of: data), modified: .now)
                case .delete: state.objects[key] = nil
                }
            }
            var failure: Failure?
            if let index = state.aimedFailures.firstIndex(where: { $0.method == method && $0.key == key }) {
                failure = state.aimedFailures.remove(at: index).value
            } else if !state.failures.isEmpty {
                failure = state.failures.removeFirst()
            }
            if let failure {
                switch failure {
                case .status(let status):
                    return Self.error(status, Self.code(for: status), "the fake bucket was told to fail", method)
                case .lostAnswer(let committed):
                    if committed {
                        _ = serve(&state, method: method, url: url, asked: asked, headers: fields, body: body)
                    }
                    return .lost
                case .lostAnswerCommittingLater:
                    state.deferred.append(
                        Deferred(method: method, url: url, asked: asked, headers: fields, body: body))
                    return .lost
                }
            }
            return serve(&state, method: method, url: url, asked: asked, headers: fields, body: body)
        }
    }

    // The key a request names, empty for the bucket itself or another bucket.
    private func key(of url: URL, asked: String) -> String {
        let path = url.path(percentEncoded: false)
        guard asked == host else { return String(path.dropFirst()) }
        let parts = path.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        return parts.first.map(String.init) == bucket && parts.count > 1 ? String(parts[1]) : ""
    }

    private func serve(
        _ state: inout State, method: String, url: URL, asked: String, headers: [String: String], body: Data
    ) -> Answer {
        let path = url.path(percentEncoded: false)
        let key: String
        if asked == host {
            let parts = path.dropFirst().split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.first.map(String.init) == bucket else {
                return Self.error(404, "NoSuchBucket", "The specified bucket does not exist", method)
            }
            key = parts.count > 1 ? String(parts[1]) : ""
        } else {
            key = String(path.dropFirst())
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if key.isEmpty {
            guard method == "GET", items.contains(where: { $0.name == "list-type" && $0.value == "2" }) else {
                return Self.error(405, "MethodNotAllowed", "The specified method is not allowed", method)
            }
            return Self.list(state, items: items)
        }
        let stored = state.objects[key]
        let conditional = headers["if-match"] != nil || headers["if-none-match"] != nil
        if conditional, method == "PUT", case .refused(let status) = state.conditions {
            return Self.error(
                status, Self.code(for: status), "A header you provided implies functionality that is not implemented",
                method)
        }
        let checked = state.conditions == .checked || method != "PUT"
        let ifMatch = checked ? headers["if-match"] : nil
        if let ifMatch {
            guard let stored else { return Self.error(404, "NoSuchKey", "The specified key does not exist.", method) }
            guard Self.unquoted(ifMatch) == Self.unquoted(stored.etag) else {
                return Self.error(
                    412, "PreconditionFailed", "At least one of the pre-conditions you specified did not hold", method)
            }
        }
        switch method {
        case "PUT":
            if checked, headers["if-none-match"] == "*", stored != nil {
                return Self.error(
                    412, "PreconditionFailed", "At least one of the pre-conditions you specified did not hold", method)
            }
            let object = Object(data: body, etag: Self.etag(of: body), modified: .now)
            state.objects[key] = object
            return .response(status: 200, headers: ["ETag": object.etag], body: Data())
        case "GET", "HEAD":
            guard let stored else { return Self.error(404, "NoSuchKey", "The specified key does not exist.", method) }
            return .response(
                status: 200,
                headers: [
                    "ETag": stored.etag, "Content-Length": String(stored.data.count),
                    "Content-Type": "application/octet-stream",
                ],
                body: method == "HEAD" ? Data() : stored.data)
        case "DELETE":
            state.objects[key] = nil
            return .response(status: 204, headers: [:], body: Data())
        default:
            return Self.error(405, "MethodNotAllowed", "The specified method is not allowed", method)
        }
    }

    // UTF-8 order, `prefix`, `max-keys` and `continuation-token`, whose value here is the last key given, in base64.
    private static func list(_ state: State, items: [URLQueryItem]) -> Answer {
        func item(_ name: String) -> String? {
            items.first { $0.name == name }?.value
        }
        let prefix = item("prefix") ?? ""
        let after = item("continuation-token").flatMap { Data(base64Encoded: $0) }.map {
            String(decoding: $0, as: UTF8.self)
        }
        let count = min(item("max-keys").flatMap(Int.init) ?? 1000, state.pageSize)
        let keys = state.objects.keys.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }.filter { key in
            key.hasPrefix(prefix) && (after.map { $0.utf8.lexicographicallyPrecedes(key.utf8) } ?? true)
        }
        let page = Array(keys.prefix(count))
        let truncated = page.count < keys.count
        var xml = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        xml += "<ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">"
        xml += "<Name>fake</Name><Prefix>\(escaped(prefix))</Prefix><KeyCount>\(page.count)</KeyCount>"
        xml += "<MaxKeys>\(count)</MaxKeys><IsTruncated>\(truncated)</IsTruncated>"
        for key in page {
            guard let object = state.objects[key] else { continue }
            let modified = object.modified.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            xml += "<Contents><Key>\(escaped(key))</Key><LastModified>\(modified)</LastModified>"
            xml += "<ETag>\(escaped(object.etag))</ETag><Size>\(object.data.count)</Size>"
            xml += "<StorageClass>STANDARD</StorageClass></Contents>"
        }
        if truncated, let last = page.last {
            xml += "<NextContinuationToken>\(Data(last.utf8).base64EncodedString())</NextContinuationToken>"
        }
        xml += "</ListBucketResult>"
        return .response(status: 200, headers: ["Content-Type": "application/xml"], body: Data(xml.utf8))
    }

    private static func code(for status: Int) -> String {
        switch status {
        case 403: "AccessDenied"
        case 409: "ConditionalRequestConflict"
        case 412: "PreconditionFailed"
        case 429: "TooManyRequests"
        case 501: "NotImplemented"
        case 503: "SlowDown"
        default: "InternalError"
        }
    }

    // S3's `<Error>`; a HEAD's error has no body.
    private static func error(_ status: Int, _ code: String, _ message: String, _ method: String) -> Answer {
        let xml =
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Error><Code>\(code)</Code>"
            + "<Message>\(escaped(message))</Message><RequestId>4442587FB7D0A2F9</RequestId></Error>"
        return .response(
            status: status, headers: ["Content-Type": "application/xml"],
            body: method == "HEAD" ? Data() : Data(xml.utf8))
    }

    private static func unquoted(_ etag: String) -> String {
        etag.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// Hands a request for a fake bucket's host to it, and its answer back to URLSession. It takes every request, so none
// of a test leaves the process: a host no fake bucket serves isn't found.
final class FakeS3Protocol: URLProtocol, @unchecked Sendable {
    // Unchecked: URLProtocol is used by one loading thread at a time, and nothing here is kept after startLoading.

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host(), let bucket = FakeS3.served.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let answer = bucket.respond(
            method: request.httpMethod ?? "GET", url: url, headers: request.allHTTPHeaderFields ?? [:],
            body: request.httpBody ?? Self.read(request.httpBodyStream))
        switch answer {
        case .lost:
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
        case .redirect(let target):
            guard
                let response = HTTPURLResponse(
                    url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                    headerFields: ["Location": target.absoluteString])
            else { return }
            var redirected = request
            redirected.url = target
            client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
            // A session that refuses the redirect takes the 307 itself as the answer.
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
        case .response(let status, let headers, let body):
            guard
                let response = HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)
            else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream?) -> Data {
        guard let stream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
