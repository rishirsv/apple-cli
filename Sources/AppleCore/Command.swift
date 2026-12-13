import Foundation

private let usage = """
apple-cli <photos|notes|reminders|contacts> <command> [options]
Use apple-cli <provider> --help for its commands. Results are compact JSON.
find returns a page; count uses the same filters; get reads a record by ID.
"""

private let help = [
    "notes": """
    apple-cli notes create --folder-id ID --title TEXT --confirm
    apple-cli notes accounts | folders
    apple-cli notes find|count [PHRASE] [--folder-id ID]
    apple-cli notes get ID [--fields title,text] [--cursor TOKEN]
    Phrases search titles and readable bodies across the library. skipped counts unavailable bodies.
    """,
    "photos": """
    apple-cli photos update ID --state favorite|unfavorite --confirm
    apple-cli photos albums
    apple-cli photos find|count [--album-id ID] [--type image|video|audio] [--favorite] [--from DATE] [--before DATE]
    apple-cli photos get ID [--fields date,type,duration,width,height,favorite,location,caption,keywords,filename]
    apple-cli photos thumbnail ID --out FILE [--download]
    """,
    "contacts": """
    apple-cli contacts update ID --organization TEXT --confirm
    apple-cli contacts find|count [NAME]
    apple-cli contacts get ID [--fields name,organization,emails,phones]
    Search results can include labeled emails or phones with --fields.
    """,
    "reminders": """
    apple-cli reminders writable-lists
    apple-cli reminders list-items --list-id EVENTKIT_ID
    apple-cli reminders create --list-id EVENTKIT_ID --title TEXT [--due YYYY-MM-DD[THH:mm]] --confirm
    apple-cli reminders update EVENTKIT_ID [--title TEXT] [--due YYYY-MM-DD[THH:mm]] --confirm
    apple-cli reminders complete EVENTKIT_ID --confirm
    apple-cli reminders show EVENTKIT_ID
    apple-cli reminders lists | tags | sections [--list-id ID]
    apple-cli reminders find|count [PHRASE] [--list-id ID] [--completed]
    apple-cli reminders get ID [--fields title,tags,section,notes]
    apple-cli reminders subtasks ID
    Reads the local Reminders store. Use the numeric IDs returned by Apple CLI.
    """
]

typealias Provider = (Query) throws -> [String:Any]

func dispatch(_ argv:[String], providers:[String:Provider]) throws -> Data {
    if argv.isEmpty || argv == ["--help"] || argv == ["-h"] { return Data(usage.utf8) }
    guard let name = argv.first, let provider = providers[name], let description = help[name] else {
        throw CLIError("usage","Unknown provider. See apple-cli --help.")
    }
    if argv.count == 1 || ["--help","-h"].contains(argv[1]) {
        return Data((description + "\nPaged commands take --limit N, --fields NAME,... and --cursor TOKEN.").utf8)
    }
    let q = try Query(argv)
    if ["create","update","complete","writable-lists","list-items","show"].contains(q.verb) {
        try validateNativeCommand(q)
        return try jsonData(provider(q))
    }
    let commands = ["notes":["accounts","folders","find","count","get"],
                    "contacts":["find","count","get"],
                    "reminders":["lists","sections","tags","find","count","get","subtasks"],
                    "photos":["albums","find","count","get","thumbnail"]]
    guard commands[name]?.contains(q.verb) == true else { throw CLIError("usage",description) }
    var allowed = Set<String>()
    switch q.verb {
    case "get": allowed = ["fields","cursor"]
    case "count","thumbnail": break
    default: allowed = ["fields","limit","cursor"]
    }
    if ["find","count"].contains(q.verb) {
        switch name {
        case "photos": allowed.formUnion(["album-id","type","favorite","from","before"])
        case "reminders": allowed.formUnion(["list-id","completed"])
        case "notes": allowed.insert("folder-id")
        default: break
        }
    }
    if q.verb == "sections" { allowed.insert("list-id") }
    if q.verb == "thumbnail" { allowed.formUnion(["out","download"]) }
    if let bad = Set(q.options.keys).union(q.flags).subtracting(allowed).sorted().first {
        throw CLIError("usage","--\(bad) does not apply to \(name) \(q.verb).")
    }
    let expected: ClosedRange<Int>
    switch q.verb {
    case "get","thumbnail","subtasks": expected = 1...1
    case "find","count": expected = name == "photos" ? 0...0 : 0...1
    default: expected = 0...0
    }
    guard expected.contains(q.args.count) else { throw CLIError("usage",description) }
    let result = try jsonData(provider(q))
    guard result.count <= Query.budget else { throw CLIError("result_too_large","Narrow the requested fields.") }
    return result
}

public func runCommand(_ argv:[String]) -> Int32 {
    do {
        let data = try dispatch(argv, providers:["notes":notes,"photos":photos,"reminders":reminders,"contacts":contacts])
        FileHandle.standardOutput.write(data + Data([10]))
        return 0
    } catch {
        let failure = error as? CLIError ?? CLIError("provider_error",error.localizedDescription)
        let data = try? jsonData(["error":failure.code, "message":failure.message])
        FileHandle.standardError.write((data ?? Data(failure.message.utf8)) + Data([10]))
        return failure.code == "usage" ? 2 : 1
    }
}
