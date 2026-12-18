import Foundation

// What a PUT with If-None-Match: * did. Every answer but `written` left the store as it was.
enum S3Create: Hashable, Sendable {
    case written(etag: String)
    // 412: an object is there.
    case exists
    // 409 on every attempt: concurrent requests on the key kept conflicting.
    case conflict
}

// What a PUT with If-Match did. Every answer but `written` left the object as it was.
enum S3Replace: Hashable, Sendable {
    case written(etag: String)
    // 412: the object has another ETag.
    case preconditionFailed
    // 404: no object there, also when a delete removed it during the write.
    case missing
    // 409 on every attempt: concurrent requests on the key kept conflicting.
    case conflict
}

enum S3Read: Hashable, Sendable {
    case found(S3Object)
    case missing
    // 412: the object's ETag is not the one asked for.
    case preconditionFailed
}

struct S3Object: Hashable, Sendable {
    var data: Data
    var etag: String
}

struct S3ObjectInfo: Hashable, Sendable {
    var etag: String
    var size: UInt64
}

struct S3ListPage: Hashable, Sendable {
    var objects: [S3ListedObject]
    // The continuation token of the next page; nil on the last.
    var next: String?
}

struct S3ListedObject: Hashable, Sendable {
    var key: String
    var etag: String
    var size: UInt64
    var lastModified: Date
}

enum S3Error: Error, Hashable, Sendable, CustomStringConvertible {
    // The store's status, with its error's code and message; both empty where the answer had no body, as a HEAD's.
    case refused(status: Int, code: String, message: String)
    case unreachable(String)
    case unexpectedAnswer(status: Int, reason: String)
    // Plain HTTP away from this Mac, which would carry every object and request in the clear.
    case insecure(endpoint: String)
    case invalidBucket(String)
    case invalidKey(String)

    var description: String {
        switch self {
        case .refused(let status, let code, let message):
            ["The store answered \(status)", code, message].filter { !$0.isEmpty }.joined(separator: ": ") + "."
        case .unreachable(let reason):
            "The store can't be reached: \(reason)."
        case .unexpectedAnswer(let status, let reason):
            "The store's answer, \(status), can't be used: \(reason)."
        case .insecure(let endpoint):
            "\(endpoint) is plain HTTP away from this Mac."
        case .invalidBucket(let reason):
            "The bucket can't be used: \(reason)."
        case .invalidKey(let key):
            "\(key) can't be an object's key."
        }
    }
}
