import Foundation

// MARK: - Model

struct IndexInfo {
    var docs: Int?
    var vectors: Int?
    var size: String?
    var notes: [String] = []                  // "Metadata: 3 need extraction", …
    var collections: [(name: String, files: Int, updated: String?, pattern: String?)] = []
    var roots: [String: String] = [:]         // collection name → folder, to open search results
    var included: [String] = []               // collections qmd searches when none are named
    var error: String?
    var version: String?                      // "2.9.0" from `qmd --version`: the installed qmd, the one a restart runs
    var models: [String: String] = [:]        // "embed"/"rerank"/"generate" → short model name, from qmd's config (`Probe.models`)
}

extension IndexInfo {
    /// The collections a search starts with: the Default Search setting, else qmd's own default ones.
    var searchDefault: [String] { collections.map(\.name).filter((defaultCollections ?? included).contains) }
    /// The folders to watch: each ticked collection's pattern folder, so collections sharing a root stay apart.
    /// shortcut: a change in a sub-folder of a ticked one triggers even if only an unticked collection holds it; filter by pattern if that matters.
    var paths: [String] {
        Array(Set(collections.filter { !unwatchedCollections.contains($0.name) }
            .compactMap { c in roots[c.name].map { Probe.folder($0, pattern: c.pattern) } })).sorted()
    }
    /// The file extensions the watched collections' patterns take (`Probe.extensions`), for the watcher.
    var extensions: Set<String> {
        Set(collections.filter { !unwatchedCollections.contains($0.name) }.flatMap { Probe.extensions($0.pattern) })
    }
}

/// A search result as the server's `/query` returns it; `path` (on disk) is filled from the collection roots.
struct Hit: Decodable {
    let file: String                          // qmd://wiki/Notes/A%20note.md
    let title: String?
    let snippet: String?
    let line: Int?                            // the best match, 1-based
    let score: Double?                        // relevance, 0–1
    var collection: String?                   // "wiki", from `file`
    var rel: String?                          // "Notes/A note.md": the path inside the collection, decoded
    var path: String?                         // on disk, only inside the collection's folder
    var heading: String?                      // the section the match is in, read from the file
    private enum CodingKeys: String, CodingKey { case file, title, snippet, line, score }  // never take path & co from the port
}

struct Snapshot {
    var serverUp = false                      // qmd's server answers on the port
    var index = IndexInfo()
}

// MARK: - Probing (off the main thread)

enum Probe {
    typealias Output = (status: Int32, out: String)   // a command's exit status and its stdout + stderr

    /// The login shell's environment: an app starts with a bare PATH, and qmd (and node) usually live
    /// on a Homebrew/nvm/bun path that only the shell sets up.
    static let env: [String: String] = {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        let mark = "__QMDBAR_ENV__"
        guard let out = detached(shell, ["-ilc", "echo \(mark); /usr/bin/env"]),
              let tail = out.components(separatedBy: mark + "\n").last else {
            return ProcessInfo.processInfo.environment
        }
        var e: [String: String] = [:]
        for line in tail.split(separator: "\n") {   // shortcut: multi-line env values are dropped, fine for PATH & co.
            guard let eq = line.firstIndex(of: "=") else { continue }
            e[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return e["PATH"] == nil ? ProcessInfo.processInfo.environment : e
    }()

    /// A command's stdout, or nil if it fails, run in a new session (no controlling terminal): an interactive
    /// shell started from a terminal (`--do` in a shell function) otherwise stops, waiting to be the foreground job.
    static func detached(_ exe: String, _ args: [String]) -> String? {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return nil }
        var fa: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        posix_spawn_file_actions_init(&fa)
        posix_spawnattr_init(&attr)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }
        posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fa, fds[1], 1)
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&fa, fds[0])
        posix_spawn_file_actions_addclose(&fa, fds[1])
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))
        let argv = ([exe] + args).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, exe, &fa, &attr, argv, environ) == 0
        close(fds[1])
        // A startup file that never returns (`exec tmux`…) must not hang every probe: kill its session after 15 s.
        let killer = DispatchWorkItem { kill(-pid, SIGKILL); kill(pid, SIGKILL) }
        if spawned { DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: killer) }
        let data = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true).readDataToEndOfFile()
        guard spawned else { return nil }
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        killer.cancel()   // reaped: its pid may be reused
        return status == 0 ? String(decoding: data, as: UTF8.self) : nil
    }

    static var serverLog: String {
        "\(env["XDG_CACHE_HOME"] ?? "\(home)/.cache")/qmd/mcp.log"
    }

    /// Run a command: its exit status and its stdout + stderr, cleaned of terminal codes. With `progress`,
    /// stderr is a pseudo-terminal: qmd only reports progress to a terminal, as OSC 9;4 percent codes.
    /// After `timeout` seconds it is terminated: a hung probe would hold `App.busy` and stop the server watchdog.
    @discardableResult
    static func run(_ exe: String, _ args: [String], env: [String: String]? = Probe.env, qos: QualityOfService = .default,
                    timeout: Double? = 120, progress: ((Int) -> Void)? = nil) -> Output {
        let p = Process()
        p.qualityOfService = qos
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let env { p.environment = env }
        let pipe = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        var master: Int32 = -1, slave: Int32 = -1
        let tty = progress != nil && openpty(&master, &slave, nil, nil, nil) == 0
            ? FileHandle(fileDescriptor: slave, closeOnDealloc: true) : nil
        defer { if master >= 0 { close(master) } }
        p.standardError = tty ?? pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        try? tty?.close()   // only the child holds the terminal now: the master reads EOF when it exits
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        if let timeout { DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer) }
        defer { killer.cancel() }
        let ttyData = NSMutableData()
        let reader = DispatchGroup()
        if tty != nil, let progress {
            DispatchQueue.global(qos: .utility).async(group: reader) {
                var buf = [UInt8](repeating: 0, count: 4096)
                var tail = Data()   // the last bytes only: a progress code is short, the whole output is not
                while true {
                    let n = read(master, &buf, buf.count)
                    if n < 0 && errno == EINTR { continue }
                    if n <= 0 { break }
                    ttyData.append(buf, length: n)
                    tail = (tail + buf[..<n]).suffix(64)
                    if let pct = percent(String(decoding: tail, as: UTF8.self)) { progress(pct) }
                }
            }
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        reader.wait()
        return (p.terminationStatus, clean(String(decoding: data + (ttyData as Data), as: UTF8.self)))
    }

    /// Terminal output as a log should read it: no color, cursor or progress codes, and of a line
    /// redrawn with \r only its last state (checked by `--selftest`).
    static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]|\u{1B}\\][^\u{07}]*\u{07}", with: "", options: .regularExpression)
            .replacingOccurrences(of: "\r+\n", with: "\n", options: .regularExpression)   // a terminal sends \n as \r\n
            .replacingOccurrences(of: "[^\n]*\r", with: "", options: .regularExpression)
    }

    /// The last complete progress code in `s` ("\e]9;4;1;45\a" → 45), nil if none (checked by `--selftest`).
    static func percent(_ s: String) -> Int? {
        guard let last = s.components(separatedBy: "\u{1B}]9;4;1;").dropFirst().last,
              let end = last.firstIndex(of: "\u{07}") else { return nil }
        return Int(last[..<end])
    }

    /// An argument for sh with every byte escaped ($'\xc3\xa9'): Process decomposes accents (é → e + ´) in arguments and
    /// environment, and qmd compares bytes, so it would not find "Café.md" (checked by `--selftest`).
    static func quoted(_ arg: String) -> String {
        "$'" + arg.utf8.map { String(format: "\\x%02x", $0) }.joined() + "'"
    }

    static func qmd(_ args: [String], qos: QualityOfService = .default, timeout: Double? = 120, progress: ((Int) -> Void)? = nil) -> Output {
        let r = run("/bin/sh", ["-c", "exec qmd " + args.map(quoted).joined(separator: " ")], qos: qos, timeout: timeout, progress: progress)
        return r.status == 127 ? (127, "qmd not found on your login shell's PATH") : r
    }

    static func match(_ pattern: String, _ s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            Range(m.range(at: i), in: s).map { String(s[$0]) } ?? ""
        }
    }

    static func lastLine(_ s: String) -> String {
        s.split(separator: "\n").last.map(String.init) ?? ""
    }

    /// qmd's config (collections, contexts, models), where qmd looks for it.
    static let configFile = (env["QMD_CONFIG_DIR"] ?? env["XDG_CONFIG_HOME"].map { $0 + "/qmd" }
        ?? (env["HOME"] ?? NSHomeDirectory()) + "/.config/qmd") + "/index.yml"

    static func indexInfo() -> IndexInfo {
        let r = qmd(["status"])
        guard r.status == 0 else {
            var info = IndexInfo()
            info.error = lastLine(r.out).isEmpty ? "qmd status failed (\(r.status))" : lastLine(r.out)
            return info
        }
        var info = parse(r.out)
        info.version = match(#"(\d+\.\d+\.\d+\S*)"#, qmd(["--version"]).out)?[1]
        // The models qmd runs: its config's `models:` block, where qmd looks for it (no qmd command prints them without downloading)
        info.models = models((try? String(contentsOfFile: configFile, encoding: .utf8)) ?? "", env: env)
        // Folders to watch: "  Path:     /Users/…/notes" from `qmd collection show <name>`; a failure sets error, so the watcher keeps its folders
        for name in info.collections.map(\.name) {
            let r = qmd(["collection", "show", name])
            if r.status != 0 { info.error = "qmd collection show \(name): \(lastLine(r.out))" }
            let c = collection(r.out)
            info.roots[name] = c.root
            if c.included { info.included.append(name) }
        }
        return info
    }

    /// The models in qmd's config ("models:\n  rerank: hf:…/qwen3-reranker-0.6b-q8_0.gguf" → ["rerank": "qwen3-reranker-0.6b-q8_0"]),
    /// else qmd's `QMD_<KIND>_MODEL` variables, as qmd resolves them; a kind in neither is qmd's built-in default (checked by `--selftest`).
    static func models(_ yml: String, env: [String: String]) -> [String: String] {
        var m: [String: String] = [:]
        for line in (match(#"^models:[^\n]*\n((?:[ \t]+[^\n]*(?:\n|$))*)"#, yml)?[1] ?? "").split(separator: "\n") {
            if let kv = match(#"^\s+(\w+):\s*["']?([^"'\s]+)"#, String(line)) { m[kv[1]] = kv[2] }
        }
        for k in ["embed", "rerank", "generate"] where m[k] == nil { m[k] = env["QMD_\(k.uppercased())_MODEL"] }
        return m.mapValues { ($0.split(separator: "/").last.map(String.init) ?? $0).replacingOccurrences(of: #"\.gguf$"#, with: "", options: .regularExpression) }
    }

    /// What `qmd cleanup` would remove; nil: the dry run failed. Run after each pass, not on a timer.
    static func orphanCount() -> Int? {
        let dry = qmd(["cleanup", "--dry-run"])
        return dry.status == 0 ? orphans(dry.out) : nil
    }

    /// A collection's folder and whether qmd searches it when none are named, from `qmd collection show <name>`
    /// ("  Path:     /Users/…/notes", "  Include:  yes (default)"; checked by `--selftest`).
    static func collection(_ show: String) -> (root: String?, included: Bool) {
        (match(#"^\s+Path:\s+(.+)$"#, show).map { ($0[1] as NSString).resolvingSymlinksInPath },
         match(#"^\s+Include:\s+no"#, show) == nil)
    }

    /// The numbers in `qmd status` output (checked by `--selftest`).
    static func parse(_ out: String) -> IndexInfo {
        var info = IndexInfo()
        info.docs = match(#"Total:\s+(\d+)"#, out).flatMap { Int($0[1]) }
        info.vectors = match(#"Vectors:\s+(\d+)"#, out).flatMap { Int($0[1]) }
        info.size = match(#"^Size:\s+(.+)$"#, out)?[1]
        // Anything before the Collections block that asks for work ("3 need extraction", "12 need embedding", …);
        // not after it, where the user's own context descriptions live.
        let head = out.components(separatedBy: "\nCollections").first ?? out
        for line in head.split(separator: "\n") where line.contains(" need ") {
            info.notes.append(line.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"\s*\(.*\)$"#, with: "", options: .regularExpression))
        }
        // Collections:   "  wiki (qmd://wiki/)", "    Pattern:  Notes/**/*.md", "    Files:    610 (updated 10m ago)"
        var current: String?, pattern: String?
        for line in out.split(separator: "\n").map(String.init) {
            if let m = match(#"^  ([\w.-]+) \(qmd://"#, line) { current = m[1]; pattern = nil }
            else if current != nil, let m = match(#"^\s+Pattern:\s+(.+)$"#, line) { pattern = m[1] }
            else if let c = current, let m = match(#"^\s+Files:\s+(\d+)(?: \(updated (.+)\))?"#, line) {
                info.collections.append((c, Int(m[1]) ?? 0, m[2].isEmpty ? nil : m[2], pattern)); current = nil
            }
        }
        return info
    }

    /// A collection name for a folder (Add Folder…): its name, lowercased and folded to the letters, digits, `-` and `_`
    /// qmd's names allow, with `-2`, `-3`… if taken ("/x/Café Notes" → "cafe-notes"; checked by `--selftest`).
    static func collectionName(_ folder: String, taken: [String]) -> String {
        let n = (folder as NSString).lastPathComponent.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .lowercased().replacingOccurrences(of: "[^a-z0-9_-]+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let base = n.isEmpty ? "root" : n   // qmd's own fallback for "/"
        var name = base, k = 1
        while taken.contains(name) { k += 1; name = "\(base)-\(k)" }
        return name
    }

    /// The folder a collection's pattern names before its first wildcard ("Notes/**/*.md" → root/Notes), else the root:
    /// collections often share a root (checked by `--selftest`).
    static func folder(_ root: String, pattern: String?) -> String {
        let fixed = (pattern ?? "").split(separator: "/").dropLast().prefix { !$0.contains(where: "*?{[".contains) }
        return ([root] + fixed.map(String.init)).joined(separator: "/")
    }

    /// The extensions a pattern's files end in, lowercased: "**/*.md" → md, "*.{md,txt}" → md and txt, no pattern →
    /// qmd's default md, no fixed extension ("**/*") → "*", any file (checked by `--selftest`).
    static func extensions(_ pattern: String?) -> [String] {
        guard let pattern else { return ["md"] }
        guard let m = match(#"\.(?:\{([^{}*/.]+)\}|([^{}*/.]+))$"#, pattern) else { return ["*"] }
        return (m[1].isEmpty ? m[2] : m[1]).lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// The files in these folders that the watcher would react to (`App.triggers`): these extensions, outside hidden folders.
    static func files(_ folders: [String], extensions: Set<String>) -> Set<String> {
        var all: Set<String> = []
        for f in folders {
            for case let url as URL in FileManager.default.enumerator(at: URL(fileURLWithPath: f), includingPropertiesForKeys: nil, options: .skipsHiddenFiles) ?? .init()
            where extensions.contains("*") || extensions.contains(url.pathExtension.lowercased()) { all.insert(url.path) }
        }
        return all
    }

    /// Embedding chunks, records of deleted files and content hashes `qmd cleanup --dry-run` would remove
    /// ("Would remove 3 orphaned embedding chunks"; checked by `--selftest`).
    static func orphans(_ out: String) -> Int {
        out.split(separator: "\n").compactMap { match(#"^Would remove (\d+) "#, String($0)).flatMap { Int($0[1]) } }.reduce(0, +)
    }

    /// The embedding model `qmd embed` names ("Model: embeddinggemma-300M-Q8_0.gguf" → "embeddinggemma-300M-Q8_0"; checked by `--selftest`).
    static func embedModel(_ out: String) -> String? {
        match(#"^Model: (\S+?)(?:\.gguf)?$"#, out)?[1]
    }

    static func snapshot(full: Bool, health: Bool = false, previous: Snapshot) -> Snapshot {
        var s = previous
        // The port is open, and on a full or health probe qmd's /health answers: not another program on the port, not a
        // hung server. /health adds a line to qmd's mcp.log, so every tick only while down (a slow start is seen at once),
        // else once a minute (and after each server command).
        let open = run("/usr/bin/nc", ["-z", "-G", "1", "localhost", "\(port)"], env: nil).status == 0
        s.serverUp = open && (full || health || !previous.serverUp ? run("/usr/bin/curl", ["-sf", "--max-time", "2", "http://localhost:\(port)/health"], env: nil).status == 0
                                   : previous.serverUp)
        if full { s.index = indexInfo() }
        return s
    }

    /// One re-index pass, appended to the index log, reporting (step, percent) as qmd runs. Returns the
    /// first failing step's result, or the last one's, and the model `qmd embed` named. In Low Power Mode it skips `qmd embed` (the heavy
    /// part): keyword search stays current, and the app runs a pass when Low Power Mode ends.
    static func indexPass(cleanup: Bool = false, progress: ((String, Int) -> Void)? = nil) -> (result: Output, model: String?) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (indexLog as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        // One pass at a time across processes: `--do reindex` waits for the menu app's pass, and the other way round.
        let lock = open(indexLog + ".lock", O_CREAT | O_RDWR, 0o644)
        defer { if lock >= 0 { close(lock) } }
        if lock >= 0 { flock(lock, LOCK_EX) }
        if let size = (try? fm.attributesOfItem(atPath: indexLog))?[.size] as? Int, size > 5_000_000 {
            try? fm.removeItem(atPath: indexLog)   // keep the log small; the latest passes are what matter
        }
        func log(_ s: String) {
            if !fm.fileExists(atPath: indexLog) { fm.createFile(atPath: indexLog, contents: nil) }
            guard let fh = FileHandle(forWritingAtPath: indexLog) else { return }
            fh.seekToEndOfFile()
            fh.write(Data(s.utf8))
            try? fh.close()
        }
        let stamp = { () -> String in
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return "[\(f.string(from: Date()))]"
        }
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        var r: Output = (0, "")
        var model: String?
        // cleanup last: drop the orphans, then vacuum what update and embed left. Background QoS: efficiency cores, throttled I/O.
        for step in [["update"]] + (lowPower ? [] : [["embed"]]) + (cleanup ? [["cleanup"]] : []) {
            log("\(stamp()) qmd \(step.joined(separator: " "))\n")
            r = qmd(step, qos: .background, timeout: nil, progress: progress.map { p in { p(step[0], $0) } })
            log(r.out.hasSuffix("\n") || r.out.isEmpty ? r.out : r.out + "\n")
            if step == ["embed"] { model = embedModel(r.out) }
            if r.status != 0 { break }
        }
        if lowPower && r.status == 0 { log("\(stamp()) qmd embed skipped: Low Power Mode\n") }
        log("\(stamp()) index done (exit \(r.status))\n")
        return (r, model)
    }

    // MARK: Contexts

    /// The Contexts window's trees: the global context (a lone root, collection "*"), then each collection's indexed files (`qmd ls <name>`: exactly what its pattern takes, even
    /// when collections share a folder) and the contexts `qmd context list` shows; the error of the first failing command.
    static func contextTrees(_ names: [String]) -> (trees: [ContextNode], error: String?) {
        let list = qmd(["context", "list"])
        guard list.status == 0 else { return ([], "qmd context list: \(lastLine(list.out))") }
        let all = contexts(list.out)
        var error: String?
        let global = all["*"]?["/"]
        let trees = [ContextNode.tree("*", files: [], contexts: all["*"] ?? [:], global: nil)] + names.map { name -> ContextNode in
            let r = qmd(["ls", name])
            if r.status != 0 { error = error ?? "qmd ls \(name): \(lastLine(r.out))" }
            return ContextNode.tree(name, files: listed(r.out), contexts: all[name] ?? [:], global: global)
        }
        return (trees, error)
    }

    /// `qmd context list` as collection → its key in qmd's config, as written there ("/Notes", "Notes/", "/" or "" the
    /// collection itself) → its context; the global context is under "*" (checked by `--selftest`).
    /// shortcut: a context with line breaks keeps its first line (qmd lists the rest unindented); read index.yml if that matters.
    static func contexts(_ out: String) -> [String: [String: String]] {
        var all: [String: [String: String]] = [:], coll: String?, path: String?
        for line in out.split(separator: "\n").map(String.init) {
            if let m = match(#"^    (.+)$"#, line), let c = coll, let p = path { all[c, default: [:]][p] = m[1]; path = nil }
            else if let m = match(#"^  (\S.*)$"#, line) { path = m[1] == "/ (root)" ? "" : m[1] }
            else if let m = match(#"^(\S+)$"#, line) { coll = m[1]; path = nil }
        }
        return all
    }

    /// Set the context of `key` (as `ContextNode.key`) in a collection, replacing its text, or remove it when `text` is
    /// empty; qmd's error if it fails. `qmd://c/<key>` keeps the key as is ("qmd://c//Notes" is "/Notes"), so an edit
    /// replaces the entry instead of adding a twin; `--` lets the text start with "-". The global context (collection "*")
    /// is qmd's `/` form.
    /// shortcut: a "?" in the key is read by qmd as a query string; quote it if a folder name ever has one.
    static func setContext(_ collection: String, key: String, to text: String) -> String? {
        let r = qmd(contextArgs(collection, key: key, text: text))
        return r.status == 0 ? nil : "qmd context \(text.isEmpty ? "rm" : "add"): \(lastLine(r.out))"
    }

    /// The qmd arguments `setContext` runs (checked by `--selftest`: the URL form is what keeps an edit from adding a twin key).
    static func contextArgs(_ collection: String, key: String, text: String) -> [String] {
        let url = collection == "*" ? "/" : "qmd://\(collection)/\(key)"
        return text.isEmpty ? ["context", "rm", "--", url] : ["context", "add", "--", url, text]
    }

    /// The files `qmd ls <name>` lists, as paths in the collection ("757 B  Dec  9 14:39  qmd://wiki/Notes/ACID.md" →
    /// "Notes/ACID.md"; checked by `--selftest`).
    static func listed(_ out: String) -> [String] {
        out.split(separator: "\n").compactMap { match(#"  qmd://[^/]+/(.+)$"#, String($0))?[1] }
    }

    // MARK: Search

    /// The search Claude runs through the MCP `query` tool (`types`: keyword "lex", semantic "vec" or both;
    /// reranked or not: without is about as good on this vault and 5× faster), sent to the running server's REST
    /// `/query`, where the models are already loaded. No collections (not known yet): the server searches its default ones.
    static func search(_ q: String, types: [String], in collections: [String], rerank: Bool, minScore: Double, roots: [String: String]) -> (hits: [Hit], error: String?) {
        var params: [String: Any] = ["searches": types.map { ["type": $0, "query": q] },
                                     "limit": 10, "rerank": rerank, "minScore": minScore]
        if !collections.isEmpty { params["collections"] = collections }
        let body = try! JSONSerialization.data(withJSONObject: params)
        // `quoted`: with its accents decomposed, qmd's keyword search cuts "théorème" into "the ore me" and finds nothing.
        let args = ["-sS", "--max-time", "120", "-H", "Content-Type: application/json",
                    "--data-binary", String(decoding: body, as: UTF8.self), "http://localhost:\(port)/query"]
        let r = run("/bin/sh", ["-c", "exec /usr/bin/curl " + args.map(quoted).joined(separator: " ")], env: nil)
        guard r.status == 0 else { return ([], "Search needs the server: \(lastLine(r.out))") }
        return hits(r.out, roots: roots)
    }

    /// The last Markdown heading at or above `line` (1-based), outside code blocks (checked by `--selftest`).
    static func heading(in text: String, at line: Int) -> String? {
        var found: String?, fenced = false
        for l in text.components(separatedBy: "\n").prefix(line) {
            if l.hasPrefix("```") || l.hasPrefix("~~~") { fenced.toggle() }
            else if !fenced, l.hasPrefix("#"), let m = match(#"^#{1,6}\s+(.+?)[\s#]*$"#, l) { found = m[1] }
        }
        return found
    }

    /// The server's `/query` answer as results with their file on disk, or its error (checked by `--selftest`).
    static func hits(_ json: String, roots: [String: String]) -> (hits: [Hit], error: String?) {
        struct Results: Decodable { let results: [Hit] }
        let data = Data(json.utf8)
        guard let r = try? JSONDecoder().decode(Results.self, from: data) else {
            let e = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            return ([], "Search failed: \(e ?? lastLine(json))")
        }
        return (r.results.map { h in
            var h = h
            // qmd://<collection>/<percent-encoded path in that collection's folder>
            let parts = h.file.replacingOccurrences(of: "qmd://", with: "").split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 2 { h.collection = parts[0]; h.rel = parts[1].removingPercentEncoding }
            if let c = h.collection, let root = roots[c], let rel = h.rel {
                // Whatever answers on the port: a "../" must not open (or launch) something outside the notes.
                let p = (root + "/" + rel as NSString).standardizingPath
                if p.hasPrefix(root + "/") { h.path = p }
            }
            if let p = h.path, let line = h.line, let text = try? String(contentsOfFile: p, encoding: .utf8) {
                h.heading = heading(in: text, at: line)
            }
            return h
        }, nil)
    }
}
