import Foundation

// MARK: - Model

struct IndexInfo {
    var docs: Int?
    var vectors: Int?
    var size: String?
    var updated: String?
    var notes: [String] = []                  // "Metadata: 3 need extraction", …
    var collections: [(name: String, files: Int)] = []
    var paths: [String] = []                  // collection folders, for the watcher
    var error: String?
}

struct Snapshot {
    var portOpen = false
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
        let r = run(shell, ["-ilc", "echo \(mark); /usr/bin/env"], env: nil)
        guard let tail = r.out.components(separatedBy: mark + "\n").last, r.status == 0 else {
            return ProcessInfo.processInfo.environment
        }
        var e: [String: String] = [:]
        for line in tail.split(separator: "\n") {   // shortcut: multi-line env values are dropped, fine for PATH & co.
            guard let eq = line.firstIndex(of: "=") else { continue }
            e[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return e["PATH"] == nil ? ProcessInfo.processInfo.environment : e
    }()

    static var serverLog: String {
        "\(env["XDG_CACHE_HOME"] ?? "\(home)/.cache")/qmd/mcp.log"
    }

    @discardableResult
    static func run(_ exe: String, _ args: [String], env: [String: String]? = Probe.env) -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        if let env { p.environment = env }
        let pipe = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let out = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
        return (p.terminationStatus, out)
    }

    static func qmd(_ args: [String]) -> Output {
        let r = run("/usr/bin/env", ["qmd"] + args)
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

    static func indexInfo() -> IndexInfo {
        let r = qmd(["status"])
        guard r.status == 0 else {
            var info = IndexInfo()
            info.error = lastLine(r.out).isEmpty ? "qmd status failed (\(r.status))" : lastLine(r.out)
            return info
        }
        var info = parse(r.out)
        // Folders to watch: "  Path:     /Users/…/notes" from `qmd collection show <name>`
        let paths = info.collections.compactMap { name, _ in
            match(#"^\s+Path:\s+(.+)$"#, qmd(["collection", "show", name]).out).map { ($0[1] as NSString).resolvingSymlinksInPath }
        }
        info.paths = Array(Set(paths)).sorted()   // collections often share a folder
        return info
    }

    /// The numbers in `qmd status` output (checked by `--selftest`).
    static func parse(_ out: String) -> IndexInfo {
        var info = IndexInfo()
        info.docs = match(#"Total:\s+(\d+)"#, out).flatMap { Int($0[1]) }
        info.vectors = match(#"Vectors:\s+(\d+)"#, out).flatMap { Int($0[1]) }
        info.size = match(#"^Size:\s+(.+)$"#, out)?[1]
        info.updated = match(#"^\s+Updated:\s+(.+)$"#, out)?[1]
        // Anything before the Collections block that asks for work ("3 need extraction", "12 need embedding", …);
        // not after it, where the user's own context descriptions live.
        let head = out.components(separatedBy: "\nCollections").first ?? out
        for line in head.split(separator: "\n") where line.contains(" need ") {
            info.notes.append(line.trimmingCharacters(in: .whitespaces)
                .replacingOccurrences(of: #"\s*\(.*\)$"#, with: "", options: .regularExpression))
        }
        // Collections:   "  wiki (qmd://wiki/)" … "    Files:    610 (updated …)"
        var current: String?
        for line in out.split(separator: "\n").map(String.init) {
            if let m = match(#"^  ([\w.-]+) \(qmd://"#, line) { current = m[1] }
            else if let c = current, let m = match(#"^\s+Files:\s+(\d+)"#, line) {
                info.collections.append((c, Int(m[1]) ?? 0)); current = nil
            }
        }
        return info
    }

    static func snapshot(full: Bool, previous: Snapshot) -> Snapshot {
        var s = previous
        s.portOpen = run("/usr/bin/nc", ["-z", "-G", "1", "localhost", "\(port)"], env: nil).status == 0
        if full { s.index = indexInfo() }
        return s
    }

    /// One re-index pass, appended to the index log. Returns the exit status of the first failing step.
    static func indexPass() -> Int32 {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (indexLog as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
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
        var status: Int32 = 0
        for step in [["update"], ["embed"]] {
            log("\(stamp()) qmd \(step.joined(separator: " "))\n")
            let r = qmd(step)
            log(r.out.hasSuffix("\n") || r.out.isEmpty ? r.out : r.out + "\n")
            status = r.status
            if status != 0 { break }
        }
        log("\(stamp()) index done (exit \(status))\n")
        return status
    }
}
