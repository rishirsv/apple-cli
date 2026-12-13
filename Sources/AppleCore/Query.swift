import Foundation
import CryptoKit

struct CLIError: Error, CustomStringConvertible {
    let code: String
    let message: String
    init(_ code: String, _ message: String) { self.code = code; self.message = message }
    var description: String { message }
}

func jsonData(_ value: Any) throws -> Data {
    try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])
}

func fingerprint(_ data: Data) -> String {
    SHA256.hash(data: data).prefix(16).map { String(format: "%02x", $0) }.joined()
}

struct Query {
    let provider: String
    let verb: String
    let args: [String]
    let options: [String:String]
    let flags: Set<String>
    let fields: [String]
    let limit: Int
    let offset: Int
    let revision: String?
    private let signature: String
    static let budget = 4096

    init(_ argv: [String]) throws {
        guard argv.count >= 2 else { throw CLIError("usage", "Supply a provider and command. See apple-cli --help.") }
        provider = argv[0]
        verb = argv[1]
        var args = [String](), opts = [String:String](), flags = Set<String>()
        let switches = Set(["favorite","download","completed","confirm"])
        let values = Set(["cursor","fields","limit","folder-id","account-id","list-id","album-id","type","from","before","out","title","due","organization","state"])
        var i = 2, positional = false
        while i < argv.count {
            let word = argv[i]
            i += 1
            if word == "--" && !positional { positional = true; continue }
            guard !positional && word.hasPrefix("--") else { args.append(word); continue }
            let key = String(word.dropFirst(2))
            guard opts[key] == nil && !flags.contains(key) else { throw CLIError("usage", "Repeated option: " + word) }
            if switches.contains(key) { flags.insert(key); continue }
            guard values.contains(key), i < argv.count else { throw CLIError("usage", "Unknown option or missing value: " + word) }
            guard !argv[i].isEmpty else { throw CLIError("usage", "Missing value for " + word) }
            opts[key] = argv[i]
            i += 1
        }
        self.args = args
        options = opts
        self.flags = flags
        let fields = opts["fields"]?.components(separatedBy: ",") ?? []
        guard !fields.contains(""), Set(fields).count == fields.count else { throw CLIError("usage", "Choose distinct, nonempty fields.") }
        self.fields = fields
        guard let limit = Int(opts["limit"] ?? "20"), (1...500).contains(limit) else { throw CLIError("usage", "Use a limit between 1 and 500.") }
        self.limit = limit
        let identity: [String:Any] = ["provider":provider, "verb":verb, "args":args,
            "options":opts.filter { !["cursor","limit"].contains($0.key) }, "flags":flags.sorted()]
        signature = fingerprint(try jsonData(identity))
        if let token = opts["cursor"] {
            let pieces = token.split(separator: ".", omittingEmptySubsequences: false)
            guard (3...4).contains(pieces.count), pieces[0] == "1", pieces[1] == signature,
                  let index = Int(pieces[2]), index >= 0, index < Int.max / 2
            else { throw CLIError("invalid_cursor", "Restart the query with the same filters and fields.") }
            offset = index
            if pieces.count == 4 {
                guard let data = Data(base64Encoded: String(pieces[3])), let s = String(data: data, encoding: .utf8)
                else { throw CLIError("invalid_cursor", "Malformed cursor revision.") }
                revision = s
            } else { revision = nil }
        } else { offset = 0; revision = nil }
    }

    func cursor(_ offset: Int, revision: String? = nil) -> String {
        let base = "1.\(signature).\(offset)"
        return revision.map { base + "." + Data($0.utf8).base64EncodedString() } ?? base
    }

    /// Rows are contiguous and the first has the absolute position 'start'.
    func page(_ rows: [[String:Any]], start: Int = 0, more: Bool = false, extra: [String:Any] = [:]) throws -> [String:Any] {
        let index = offset - start
        guard (0...rows.count).contains(index) else { throw CLIError("invalid_cursor", "The result set changed. Restart the query.") }
        var items = [[String:Any]]()
        func envelope(_ items: [[String:Any]], next: Int?) -> [String:Any] {
            var page = extra
            page["items"] = items
            if let next { page["nextCursor"] = cursor(next) }
            return page
        }
        for i in index..<rows.count {
            var row = rows[i]
            let next = (i + 1 < rows.count || more) ? start + i + 1 : nil
            var candidate = envelope(items + [row], next: next)
            if try jsonData(candidate).count > Self.budget {
                if !items.isEmpty { break }
                guard let id = row["id"] else { throw CLIError("row_too_large", "Narrow the selected fields.") }
                row = ["id":id, "truncated":true]
                candidate = envelope([row], next: next)
                guard try jsonData(candidate).count <= Self.budget else { throw CLIError("row_too_large","Result identifier exceeds the output budget.") }
            }
            items.append(row)
            if items.count == limit { break }
        }
        let end = index + items.count
        if items.isEmpty && more { throw CLIError("invalid_page","Provider did not advance.") }
        return envelope(items, next: end < rows.count || more ? start + end : nil)
    }
}

/// Large detail remains lossless: concatenate fragment values, then parse JSON.
func boundedDetail(_ row: [String:Any], q: Query) throws -> [String:Any] {
    let data = try jsonData(row)
    let revision = fingerprint(data)
    if q.options["cursor"] != nil && q.revision != revision {
        throw CLIError("stale_cursor","Record changed. Fetch the first chunk again.")
    }
    if data.count <= Query.budget && q.offset == 0 { return row }
    let scalars = Array(String(decoding: data, as: UTF8.self).unicodeScalars)
    guard q.offset < scalars.count else { throw CLIError("invalid_cursor","Chunk position exceeds the record length.") }
    func chunk(_ end:Int) -> [String:Any] {
        let text = String(String.UnicodeScalarView(scalars[q.offset..<end]))
        var result: [String:Any] = ["encoding":"json-fragment", "fragment":text]
        if end < scalars.count { result["nextCursor"] = q.cursor(end, revision:revision) }
        return result
    }
    var lower = q.offset + 1, upper = min(scalars.count, q.offset + Query.budget)
    while lower < upper {
        let middle = (lower + upper + 1) / 2
        if try jsonData(chunk(middle)).count <= Query.budget { lower = middle } else { upper = middle - 1 }
    }
    return chunk(lower)
}
