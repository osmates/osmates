import Foundation
import OSMatesApplication

// A request's path below the API's own, split at its slashes and decoded, and its query.
struct SandboxRequestTarget: Hashable {
    static let prefix = "/sandboxes/v2"

    var path: [String]
    private var items: [URLQueryItem]

    // Nil for a path outside the API or one that decodes to nothing valid.
    init?(_ head: HTTPHead) {
        guard var parts = URLComponents(string: head.target), parts.host == nil,
            parts.percentEncodedPath.hasPrefix(Self.prefix + "/")
        else { return nil }
        let names = parts.percentEncodedPath.dropFirst(Self.prefix.count + 1)
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).removingPercentEncoding }
        guard names.allSatisfy({ $0?.isEmpty == false }) else { return nil }
        path = names.compactMap(\.self)
        // A form's query writes a space as +, which the SDKs' encoders do too.
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacing("+", with: "%20")
        items = parts.queryItems ?? []
    }

    private init(path: [String], items: [URLQueryItem]) {
        self.path = path
        self.items = items
    }

    func dropping(_ count: Int) -> SandboxRequestTarget {
        SandboxRequestTarget(path: Array(path.dropFirst(count)), items: items)
    }

    subscript(name: String) -> String? {
        items.first { $0.name == name }?.value
    }

    var names: [String] { items.map(\.name) }

    func flag(_ name: String) throws -> Bool {
        switch self[name] {
        case nil, "false": false
        case "true": true
        case .some(let value): throw SandboxAPIError.badRequest("\(name) is true or false, not \(value).")
        }
    }

    func number(_ name: String, in range: ClosedRange<Int>) throws -> Int? {
        guard let value = self[name] else { return nil }
        guard let number = Int(value), range.contains(number) else {
            throw SandboxAPIError.badRequest("\(name) is from \(range.lowerBound) to \(range.upperBound).")
        }
        return number
    }
}
