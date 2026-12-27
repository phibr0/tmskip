import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("tmskip: \(message)\n".utf8))
    exit(1)
}

struct Rule {
    let negate: Bool, dirOnly: Bool, segments: [String]

    init?(_ line: String) {
        var pattern = line
        while pattern.last?.isWhitespace == true { pattern.removeLast() }
        if pattern.hasPrefix("#") { return nil }
        negate = pattern.hasPrefix("!")
        if negate { pattern.removeFirst() }
        dirOnly = pattern.hasSuffix("/")
        while pattern.hasSuffix("/") { pattern.removeLast() }
        var parts = pattern.split(separator: "/").map(String.init)
        if parts.isEmpty { return nil }
        if !pattern.contains("/") { parts.insert("**", at: 0) }  // a bare name matches at any depth
        if parts.last == "**" { parts.append("*") }  // foo/** is everything in foo, not foo itself
        segments = parts
    }

    var root: String { segments.prefix { $0.rangeOfCharacter(from: ["*", "?", "[", "\\"]) == nil }.joined(separator: "/") }

    // Compares from the end, because the last name rules out most folders right away.
    static func match(_ pattern: ArraySlice<String>, _ path: ArraySlice<String>) -> Bool {
        guard let segment = pattern.last else { return path.isEmpty }
        if segment == "**" { return (0...path.count).contains { match(pattern.dropLast(), path.dropLast($0)) } }
        guard let name = path.last, fnmatch(segment, name, 0) == 0 else { return false }
        return match(pattern.dropLast(), path.dropLast())
    }
}

func isMatch(_ path: String, isDir: Bool) -> Bool {
    let parts = path.split(separator: "/").map(String.init)
    return rules.last { (isDir || !$0.dirOnly) && Rule.match($0.segments[...], parts[...]) }?.negate == false
}

func scan() -> (found: Set<String>, unreadable: [String]) {
    var found: Set<String> = [], unreadable: [String] = []
    let roots = Set(rules.filter { !$0.negate }.map(\.root))
    let starts = roots.filter { root in !roots.contains { $0 != root && ($0.isEmpty || root.hasPrefix($0 + "/")) } }
    if starts.isEmpty { return (found, unreadable) }
    let paths = starts.map { strdup($0.isEmpty ? "." : $0) } + [nil]
    guard let tree = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_NOSTAT_TYPE, nil) else { fail("can't scan") }
    while let entry = fts_read(tree) {
        let type = Int32(entry.pointee.fts_info)
        guard [FTS_D, FTS_F, FTS_DNR].contains(type) else { continue }
        var path = String(cString: entry.pointee.fts_path)
        if path.hasPrefix("./") { path.removeFirst(2) }
        if type == FTS_DNR {
            unreadable.append(path)
        } else if path == ".git" || path.hasSuffix("/.git") {
            fts_set(tree, entry, FTS_SKIP)
        } else if isMatch(path, isDir: type == FTS_D) {
            found.insert(path)
            fts_set(tree, entry, FTS_SKIP)
        }
    }
    return (found, unreadable)
}

func exists(_ path: String) -> Bool {
    var info = stat()
    return lstat(path, &info) == 0
}

func repo(of path: String) -> String? {
    var folder = path
    while !exists(folder + "/.git") {
        guard let slash = folder.lastIndex(of: "/") else { return nil }
        folder = String(folder[..<slash])
    }
    return folder
}

// check-ignore never lists a folder that holds committed files.
func ignored(in repo: String, _ paths: [String]) -> Set<String>? {
    let git = Process(), input = Pipe(), output = Pipe()
    git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    git.arguments = ["-C", repo, "check-ignore", "-z", "--stdin"]
    git.standardInput = input
    git.standardOutput = output
    git.standardError = FileHandle.nullDevice
    do { try git.run() } catch { return nil }
    Thread.detachNewThread {  // from another thread, so a full pipe can't block us
        try? input.fileHandleForWriting.write(contentsOf: Data(paths.map { "\(home)/\($0)\0" }.joined().utf8))
        try? input.fileHandleForWriting.close()
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    git.waitUntilExit()
    guard git.terminationStatus <= 1 else { return nil }  // 1: none of them are ignored
    return Set(data.split(separator: 0).map { String(decoding: $0.dropFirst(home.utf8.count + 1), as: UTF8.self) })
}

func isExcluded(_ path: String) -> Bool {
    getxattr(path, "com.apple.metadata:com_apple_backup_excludeItem", nil, 0, 0, XATTR_NOFOLLOW) >= 0
}

func setExcluded(_ path: String, _ excluded: Bool) -> Bool {
    var url = URL(fileURLWithPath: path), values = URLResourceValues()
    values.isExcludedFromBackup = excluded
    try? url.setResourceValues(values)
    return isExcluded(path) == excluded || !exists(path)
}

let args = Set(CommandLine.arguments.dropFirst())
if !args.isSubset(of: ["--apply", "-v", "-q"]) { fail("usage: tmskip [--apply] [-v] [-q]") }
let apply = args.contains("--apply")

signal(SIGPIPE, SIG_IGN)
let program = URL(fileURLWithPath: Bundle.main.executablePath!).resolvingSymlinksInPath()
if flock(open(program.path, O_RDONLY), LOCK_EX | LOCK_NB) != 0 { fail("already running") }
let configFile = program.deletingLastPathComponent().appendingPathComponent(".tmskip")
let stateFile = program.deletingLastPathComponent().appendingPathComponent("state.txt")

// All paths from here on are relative to the home folder.
guard let homeVariable = getenv("HOME"), chdir(homeVariable) == 0 else { fail("can't open the home folder") }
let home = FileManager.default.currentDirectoryPath

guard let config = try? String(contentsOf: configFile, encoding: .utf8) else { fail("can't read \(configFile.path)") }
let rules = config.components(separatedBy: .newlines).compactMap(Rule.init)
var ours: Set<String> = []
if exists(stateFile.path) {
    guard let text = try? String(contentsOf: stateFile, encoding: .utf8) else { fail("can't read \(stateFile.path)") }
    ours = Set(text.split(separator: "\n").map(String.init))
}

let (found, unreadable) = scan()
var kept: Set<String> = [], unsure: Set<String> = []
let repos = Array(Dictionary(grouping: found, by: repo(of:))), lock = NSLock()
DispatchQueue.concurrentPerform(iterations: repos.count) { i in  // one repo at a time is much slower
    let paths = Set(repos[i].value)
    guard let repo = repos[i].key else { return }  // outside git repos, .tmskip alone decides
    let ignored = ignored(in: repo, repos[i].value)
    lock.withLock {
        if let ignored { kept.formUnion(paths.subtracting(ignored)) }
        else { unsure.formUnion(paths) }  // git failed: leave these exactly as they are
    }
}
let wanted = found.subtracting(kept).subtracting(unsure)
let already = wanted.filter(isExcluded)
let add = wanted.subtracting(already)
let remove = ours.subtracting(wanted).subtracting(unsure).filter(isExcluded)

var failed: [String] = []
if apply {
    // Saved before changing anything, in case we get interrupted.
    let state = ours.filter(isExcluded).union(add)
    if state != ours {
        do { try state.sorted().map { $0 + "\n" }.joined().write(to: stateFile, atomically: true, encoding: .utf8) }
        catch { fail("can't write \(stateFile.path): \(error.localizedDescription)") }
    }
    failed = add.filter { !setExcluded($0, true) } + remove.filter { !setExcluded($0, false) }
}
if args.contains("-q") && add.isEmpty && remove.isEmpty { exit(0) }

print(Date().formatted(date: .abbreviated, time: .standard), apply ? "applied" : "DRY RUN, nothing changed")
for (label, paths) in [("exclude", add), ("already", already), ("include", remove), ("keep", kept), ("unsure", unsure)] {
    print("  \(label): \(paths.count)")
    if args.contains("-v") { for path in paths.sorted() { print("    ~/\(path)") } }
}
for path in unreadable { print("  WARNING: can't read ~/\(path)") }
for path in failed { print("  FAILED to change ~/\(path)") }
exit(failed.isEmpty ? 0 : 1)
