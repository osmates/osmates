import Foundation
import OSMatesApplication
import OSMatesDomain

// A refusal in the words and codes the SDK takes: `{"code","message","source"}`, one source for each half of the API.
struct SandboxAPIError: Error, Hashable {
    enum Source: String, Encodable {
        case api = "DAYTONA_API"
        case toolbox = "DAYTONA_DAEMON"
    }

    var status: Int
    var code: String
    var message: String

    static func badRequest(_ message: String) -> SandboxAPIError {
        SandboxAPIError(status: 400, code: "BAD_REQUEST", message: message)
    }

    static func unsupported(_ message: String) -> SandboxAPIError {
        SandboxAPIError(status: 400, code: "UNSUPPORTED_OPERATION", message: message)
    }

    static func notFound(_ message: String) -> SandboxAPIError {
        SandboxAPIError(status: 404, code: "NOT_FOUND", message: message)
    }

    static let unauthorized = SandboxAPIError(
        status: 401, code: "UNAUTHORIZED", message: "OSMates does not know this token.")

    static func notEnabled(_ message: String) -> SandboxAPIError {
        SandboxAPIError(status: 403, code: "FEATURE_NOT_ENABLED", message: message)
    }

    static func notImplemented(_ head: HTTPHead) -> SandboxAPIError {
        SandboxAPIError(
            status: 501, code: "NOT_IMPLEMENTED", message: "OSMates does not serve \(head.method) \(head.path).")
    }

    func answer(from source: Source) -> HTTPAnswer {
        struct Body: Encodable {
            var code: String
            var message: String
            var source: Source
        }
        var answer = HTTPAnswer.json(status, Body(code: code, message: message, source: source))
        switch status {
        case 401: answer.fields.append(HTTPField("WWW-Authenticate", #"Bearer realm="OSMates""#))
        case 429, 503: answer.fields.append(HTTPField("Retry-After", "1"))
        default: break
        }
        return answer
    }

    static func answer(for error: any Error, from source: Source) -> HTTPAnswer {
        Self(error).answer(from: source)
    }

    init(status: Int, code: String, message: String) {
        self.status = status
        self.code = code
        self.message = message
    }

    init(_ error: any Error) {
        switch error {
        case let error as SandboxAPIError: self = error
        case SandboxError.noSuchSandbox(let id): self = .notFound("There is no sandbox \(id.uuidString.lowercased()).")
        case SandboxError.noSuchProcess(let id): self = .notFound("There is no process \(id).")
        case SandboxError.keyReused(let id):
            self.init(
                status: 409, code: "IDEMPOTENCY_KEY_REUSED",
                message: "Sandbox \(id.uuidString.lowercased()) was asked for with this key and another request.")
        case SandboxError.notRunning(let sandbox):
            let reason =
                sandbox.state == .waiting
                ? "waits for an answer to OSMates' question on the Mac." : "is not running."
            self.init(status: 409, code: "SANDBOX_NOT_RUNNING", message: "Sandbox \(sandbox.name) \(reason)")
        case is SandboxRecordError, is GuestRequestError: self = .badRequest(String(describing: error))
        case ServiceError.remoteTokenRefused: self = .unauthorized
        case RemoteSessionRefusal.busy:
            self.init(status: 429, code: "RATE_LIMITED", message: "Too many new tokens at once; try again.")
        case RemoteSessionRefusal.draining:
            self.init(status: 503, code: "SERVICE_UNAVAILABLE", message: "OSMates is restarting; try again.")
        case ServiceError.notPermitted, ServiceError.approvalRefused, ServiceError.approvalPending:
            self.init(status: 403, code: "FORBIDDEN", message: (error as? ServiceError)?.explanation.description ?? "")
        case let failure as ServiceFailure:
            self.init(status: 409, code: "CONFLICT", message: failure.description)
        case let error as ServiceError:
            self.init(status: 400, code: "BAD_REQUEST", message: error.explanation.description)
        default: self.init(status: 500, code: "INTERNAL_SERVER_ERROR", message: "OSMates could not do this.")
        }
    }
}

extension HTTPAnswer {
    static func json(_ status: Int, _ body: some Encodable) -> HTTPAnswer {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(body)) ?? Data()
        return HTTPAnswer(status: status, fields: [HTTPField("Content-Type", "application/json")], body: data)
    }
}
