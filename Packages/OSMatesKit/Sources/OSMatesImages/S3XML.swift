import Foundation

// S3's XML bodies through Foundation's XMLParser, which leaves external entities unresolved: an error's `<Error>`, from
// S3's "Error responses", and a ListObjectsV2 page's `<ListBucketResult>`.
enum S3XML {
    struct ErrorBody: Hashable, Sendable {
        var code: String
        var message: String
    }

    // Nil for a body that is not an error, as a HEAD's empty one.
    static func error(in data: Data) -> ErrorBody? {
        guard let document = XMLFields(data, record: nil), document.root == "Error" else { return nil }
        return ErrorBody(
            code: (document.fields["Code"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            message: String((document.fields["Message"] ?? "").prefix(512)))
    }

    // Every key starts with `prefix`, and a truncated page names the next: a page that breaks either is refused, so a
    // listing never reaches past the prefix it asked for.
    static func listPage(_ data: Data, prefix: String) throws -> S3ListPage {
        guard let document = XMLFields(data, record: "Contents"), document.root == "ListBucketResult" else {
            throw S3Error.unexpectedAnswer(status: 200, reason: "its list is not a ListBucketResult")
        }
        let objects = try document.records.map { fields in
            guard let key = fields["Key"], key.hasPrefix(prefix), let etag = fields["ETag"],
                let size = fields["Size"].flatMap({ UInt64($0.trimmingCharacters(in: .whitespacesAndNewlines)) }),
                let modified = fields["LastModified"].flatMap(date)
            else {
                throw S3Error.unexpectedAnswer(status: 200, reason: "its list holds an object it doesn't describe")
            }
            return S3ListedObject(key: key, etag: etag, size: size, lastModified: modified)
        }
        let truncated = document.fields["IsTruncated"]?.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        let next = document.fields["NextContinuationToken"].flatMap { $0.isEmpty ? nil : $0 }
        guard !truncated || next != nil else {
            throw S3Error.unexpectedAnswer(status: 200, reason: "its list is cut short with no continuation token")
        }
        return S3ListPage(objects: objects, next: truncated ? next : nil)
    }

    // `2009-10-12T17:50:30.000Z`, with or without the fraction.
    private static func date(_ text: String) -> Date? {
        try? Date(
            text.trimmingCharacters(in: .whitespacesAndNewlines),
            strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }
}

// The root's name, the text of each element under the root, and that of each element under every `record` element
// under the root; deeper elements are left out.
private final class XMLFields: NSObject, XMLParserDelegate {
    private(set) var root = ""
    private(set) var fields: [String: String] = [:]
    private(set) var records: [[String: String]] = []
    private let record: String?
    private var depth = 0
    private var text = ""
    private var current: [String: String]?

    init?(_ data: Data, record: String?) {
        self.record = record
        super.init()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.delegate = self
        guard parser.parse() else { return nil }
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        depth += 1
        if depth == 1 {
            root = elementName
        } else if depth == 2, elementName == record {
            current = [:]
        }
        text = ""
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, foundCDATA block: Data) {
        text += String(decoding: block, as: UTF8.self)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if depth == 2, elementName == record, let current {
            records.append(current)
            self.current = nil
        } else if depth == 2 {
            fields[elementName] = text
        } else if depth == 3, current != nil {
            current?[elementName] = text
        }
        depth -= 1
        text = ""
    }
}
