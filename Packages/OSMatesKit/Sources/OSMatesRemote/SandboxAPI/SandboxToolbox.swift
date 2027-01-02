import Foundation
import OSMatesApplication
import OSMatesDomain

// The half of the API a sandbox's own token reaches: its programs and its files. `target` is the path below the
// sandbox's id; what it throws becomes an answer of `SandboxAPIError.Source.toolbox`.
struct SandboxToolbox: Sendable {
    let sandboxes: Sandboxes
    private let launches = SandboxLaunches()

    init(sandboxes: Sandboxes) {
        self.sandboxes = sandboxes
    }

    static func takesStream(_ head: HTTPHead, _ target: SandboxRequestTarget) -> Bool {
        head.method == "POST" && SandboxFiles.uploads.contains(target.path)
    }

    func respond(
        to head: HTTPHead, _ target: SandboxRequestTarget, body: Data, in sandbox: UUID, for link: any RemoteSessionLink
    ) async throws -> HTTPReply {
        switch target.path.first {
        case "processes":
            let processes = SandboxProcesses(sandboxes: sandboxes, launches: launches, sandbox: sandbox, link: link)
            return try await processes.respond(to: head, target, body: body)
        case "files":
            let files = SandboxFiles(sandboxes: sandboxes, sandbox: sandbox, link: link)
            return try await files.respond(to: head, target, body: body)
        default: throw SandboxAPIError.notImplemented(head)
        }
    }

    func respond(
        to head: HTTPHead, _ target: SandboxRequestTarget, streaming body: any HTTPBodySource, in sandbox: UUID,
        for link: any RemoteSessionLink
    ) async throws -> HTTPReply {
        guard Self.takesStream(head, target) else { throw SandboxAPIError.notImplemented(head) }
        let files = SandboxFiles(sandboxes: sandboxes, sandbox: sandbox, link: link)
        return .answer(try await files.upload(head, target, body))
    }
}

// A JSON body of the toolbox, where every field that isn't known is refused: the SDK can't tell that one was ignored.
enum SandboxToolboxBody {
    private struct Name: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }

        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    static func read<Body: Decodable>(_ type: Body.Type, from data: Data) throws -> Body {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let error as SandboxAPIError {
            throw error
        } catch DecodingError.dataCorrupted(let context) where context.codingPath.isEmpty {
            throw SandboxAPIError.badRequest("The body is not JSON.")
        } catch DecodingError.keyNotFound(let key, _) {
            throw unprocessable("\(key.stringValue) is required.")
        } catch DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context),
            DecodingError.dataCorrupted(let context)
        {
            let field = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }
            throw unprocessable(
                "\(field.isEmpty ? "The body" : field.joined(separator: ".")) has a value of another type.")
        }
    }

    static func refuseFields<Known: CodingKey & CaseIterable>(of decoder: any Decoder, besides known: Known.Type) throws
    {
        let names = Set(known.allCases.map(\.stringValue))
        let others = try decoder.container(keyedBy: Name.self).allKeys.map(\.stringValue).filter { !names.contains($0) }
        if let other = others.min() {
            throw SandboxAPIError.unsupported("OSMates does not know the field \(other).")
        }
    }

    private static func unprocessable(_ message: String) -> SandboxAPIError {
        SandboxAPIError(status: 422, code: "UNPROCESSABLE_ENTITY", message: message)
    }
}
