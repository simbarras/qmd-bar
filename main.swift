// QMD Bar: a menu bar app that keeps qmd running for you.
//   - the MCP server: `qmd mcp --http --daemon` on localhost (port 8181 by default), restarted if it dies
//   - auto re-index: watches every collection folder and runs `qmd update` + `qmd embed` once changes settle
//   - the index numbers from `qmd status`
// Only requirement: qmd on your login shell's PATH. Build and install: ./build.sh

import AppKit
import ServiceManagement

// MARK: - Configuration (`defaults write com.simbarras.qmd-bar <key> <value>`)

let prefs = UserDefaults.standard
let port = prefs.integer(forKey: "port") > 0 ? prefs.integer(forKey: "port") : 8181
var settle: Double { prefs.double(forKey: "settleSeconds") > 0 ? prefs.double(forKey: "settleSeconds") : 30 }
let delays: [Double] = [10, 30, 60, 120, 300, 600]   // choices in the Re-index Delay menu
let home = FileManager.default.homeDirectoryForCurrentUser.path
let indexLog = "\(home)/Library/Logs/QMD Bar/index.log"

// MARK: - Model

struct IndexInfo {
    var docs: Int?
    var vectors: Int?
    var size: String?
    var updated: String?
    var notes: [String] = []                  // "Metadata: 3 need extraction", …
    var collections: [(String, Int)] = []
    var paths: [String] = []                  // collection folders, for the watcher
    var error: String?
}

struct Snapshot {
    var portOpen = false
    var index = IndexInfo()
}

enum Health { case ok, indexing, warning, down }

// MARK: - Probing (off the main thread)

enum Probe {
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
    static func run(_ exe: String, _ args: [String], env: [String: String]? = Probe.env) -> (status: Int32, out: String) {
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

    static func qmd(_ args: [String]) -> (status: Int32, out: String) {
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
        let out = r.out
        var info = IndexInfo()
        guard r.status == 0 else {
            info.error = lastLine(out).isEmpty ? "qmd status failed (\(r.status))" : lastLine(out)
            return info
        }
        info.docs = match(#"Total:\s+(\d+)"#, out).flatMap { Int($0[1]) }
        info.vectors = match(#"Vectors:\s+(\d+)"#, out).flatMap { Int($0[1]) }
        info.size = match(#"^Size:\s+(.+)$"#, out)?[1]
        info.updated = match(#"^\s+Updated:\s+(.+)$"#, out)?[1]
        // Anything in the Documents block that asks for work ("3 need extraction", "12 need embedding", …)
        for line in out.split(separator: "\n") where line.contains(" need ") {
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
        // Folders to watch: "  Path:     /Users/…/notes" from `qmd collection show <name>`
        let paths = info.collections.compactMap { name, _ in
            match(#"^\s+Path:\s+(.+)$"#, qmd(["collection", "show", name]).out).map { ($0[1] as NSString).resolvingSymlinksInPath }
        }
        info.paths = Array(Set(paths)).sorted()   // collections often share a folder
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

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var snap = Snapshot()
    var busy = false
    var fullPending = false
    var menuOpen = false
    var ticks = 0
    var started = false

    // Server: kept up while enabled; a failed start is retried at most every 30 s.
    var serverEnabled: Bool {
        get { prefs.object(forKey: "serverEnabled") as? Bool ?? true }
        set { prefs.set(newValue, forKey: "serverEnabled") }
    }
    var serverError: String?
    var lastStart = Date.distantPast

    // Auto re-index
    var autoIndex: Bool {
        get { prefs.object(forKey: "autoIndex") as? Bool ?? true }
        set { prefs.set(newValue, forKey: "autoIndex") }
    }
    var stream: FSEventStreamRef?
    var watched: [String] = []
    var pending: DispatchWorkItem?
    var pendingAt: Date?                      // when the scheduled pass will run
    var lastChange: (path: String, time: Date)?
    var indexing = false
    var dirty = false                         // changes arrived during a pass: run another one after it
    var lastIndex: (time: Date, exit: Int32)?

    var health: Health {
        if !snap.portOpen { return .down }
        if indexing { return .indexing }
        if !autoIndex || (lastIndex?.exit ?? 0) != 0 || snap.index.error != nil { return .warning }
        return .ok
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        updateIcon()
        refresh(full: true)
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ticks += 1
            self.refresh(full: self.ticks % 12 == 0)   // qmd status once a minute, the port check every 5 s
        }
    }

    func refresh(full: Bool) {
        guard !busy else { fullPending = fullPending || full; return }
        busy = true
        let previous = snap
        DispatchQueue.global(qos: .utility).async {
            let s = Probe.snapshot(full: full, previous: previous)
            DispatchQueue.main.async {
                self.snap = s
                self.busy = false
                if full { self.watch(s.index.paths) }
                if !self.started {                    // first probe done: start what should run
                    self.started = true
                    if self.autoIndex { self.reindex() }   // catch up on changes made while we were not running
                }
                if self.serverEnabled && !s.portOpen && Date().timeIntervalSince(self.lastStart) > 30 {
                    self.startServer()
                }
                self.updateIcon()
                if self.menuOpen { self.build() }
                if self.fullPending { self.fullPending = false; self.refresh(full: true) }
            }
        }
    }

    // MARK: Watcher

    func watch(_ paths: [String]) {
        guard paths != watched else { return }
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
        watched = paths
        guard !paths.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            let app = Unmanaged<App>.fromOpaque(info!).takeUnretainedValue()
            let changed = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            // Only content changes to files: iCloud and Spotlight touch xattrs/metadata of .md files all the time.
            let content = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified)
            let file = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile)
            let hits = (0..<min(count, changed.count)).filter {
                flags[$0] & file != 0 && flags[$0] & content != 0 && app.relevant(changed[$0])
            }
            if let i = hits.last { app.changed(changed[i]) }
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, paths as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    /// A markdown file outside hidden folders (.git, .obsidian, .trash…).
    /// shortcut: ignores each collection's glob pattern; a stray pass is a cheap no-op for qmd.
    func relevant(_ path: String) -> Bool {
        guard path.lowercased().hasSuffix(".md") else { return false }
        let root = watched.first { path.hasPrefix($0) } ?? ""
        return !path.dropFirst(root.count).contains("/.")
    }

    func changed(_ path: String) {
        lastChange = (path, Date())
        schedule()
    }

    /// (Re)start the quiet window: the pass runs `settle` seconds after the last change.
    func schedule() {
        guard autoIndex else { return }
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.reindex() }
        pending = w
        pendingAt = Date() + settle
        DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: w)
        updateIcon()
        if menuOpen { build() }
    }

    static func duration(_ s: Double) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.allowedUnits = [.hour, .minute, .second]
        return f.string(from: s) ?? "\(Int(s)) s"
    }

    // MARK: Icon

    func updateIcon() {
        let (symbol, tip): (String, String) = {
            switch health {
            case .ok: return ("doc.text.magnifyingglass", "qmd: up, index current")
            case .indexing: return ("arrow.triangle.2.circlepath", "qmd: indexing…")
            case .warning: return ("exclamationmark.magnifyingglass", "qmd: needs attention")
            case .down: return ("exclamationmark.triangle", "qmd: server down")
            }
        }()
        let waiting = health == .ok && pendingAt != nil   // a change was seen, its pass is counting down
        let img = waiting ? Self.pendingIcon : NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        img?.isTemplate = true
        img?.accessibilityDescription = tip
        item.button?.image = img
        item.button?.toolTip = waiting ? "qmd: change detected, re-index soon" : tip
    }

    /// A page with a reload badge, shown while a re-index is scheduled: no single SF Symbol draws both.
    static let pendingIcon: NSImage? = {
        guard let doc = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .regular)),
              let badge = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 8, weight: .bold)) else { return nil }
        let size = NSSize(width: doc.size.width + 4, height: doc.size.height)
        return NSImage(size: size, flipped: false) { _ in
            doc.draw(in: NSRect(origin: .zero, size: doc.size))
            let r = NSRect(x: size.width - badge.size.width, y: 0, width: badge.size.width, height: badge.size.height)
            NSGraphicsContext.current?.compositingOperation = .destinationOut   // clear a halo so the badge reads
            NSBezierPath(ovalIn: r.insetBy(dx: -1.5, dy: -1.5)).fill()
            NSGraphicsContext.current?.compositingOperation = .sourceOver
            badge.draw(in: r)
            return true
        }
    }()

    // MARK: Menu

    func menuWillOpen(_ menu: NSMenu) {
        menuOpen = true
        build()
        refresh(full: true)
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    func dot(_ color: NSColor) -> NSImage? {
        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .regular)
            .applying(.init(paletteColors: [color]))
        return NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
    }

    @discardableResult
    func add(_ title: String, _ action: Selector? = nil, key: String = "", dot color: NSColor? = nil,
             enabled: Bool = true, indent: Int = 0, to m: NSMenu? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        i.isEnabled = enabled
        i.indentationLevel = indent
        if let color { i.image = dot(color) }
        (m ?? menu).addItem(i)
        return i
    }

    func build() {
        menu.removeAllItems()
        let s = snap
        let ix = s.index

        // Header
        let header = NSMenuItem()
        var title = "qmd"
        if let d = ix.docs { title += "  ·  \(d) docs" }
        if let v = ix.vectors { title += "  ·  \(v) vectors" }
        if let z = ix.size { title += "  ·  \(z)" }
        header.attributedTitle = NSAttributedString(string: title,
            attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
        header.isEnabled = false
        menu.addItem(header)

        // Services
        let server: (String, NSColor) =
            s.portOpen ? ("Server: up on http://localhost:\(port)/mcp", .systemGreen)
            : !serverEnabled ? ("Server: stopped", .systemRed)
            : serverError.map { ("Server: down · \($0)", .systemRed) } ?? ("Server: starting…", .systemOrange)
        add(server.0, dot: server.1)

        let watcher: (String, NSColor) =
            indexing ? ("Auto re-index: indexing…", .systemBlue)
            : !autoIndex ? ("Auto re-index: paused", .systemOrange)
            : watched.isEmpty ? ("Auto re-index: no collection to watch", .systemOrange)
            : ("Auto re-index: watching \(watched.count) folder\(watched.count == 1 ? "" : "s")", .systemGreen)
        add(watcher.0, dot: watcher.1)
        for p in watched {
            add((p as NSString).lastPathComponent, #selector(openFolder(_:)), indent: 1).representedObject = p
        }

        if autoIndex, !indexing {
            add(pendingAt.map { "Change detected · re-index in \(Self.duration(max(0, $0.timeIntervalSinceNow.rounded())))" }
                ?? "No change detected", indent: 0)
        }

        if let last = lastIndex {
            let ok = last.exit == 0
            add("Last index: \(Self.shortTime(last.time))" + (ok ? "" : " · failed (exit \(last.exit))"),
                dot: ok ? nil : .systemRed, indent: 0)
        }
        // A change seen by the watcher is newer than qmd's "Updated:", which only moves after a pass.
        if let c = lastChange {
            add("Last content change: \((c.path as NSString).lastPathComponent) · \(Self.shortTime(c.time, seconds: true))", indent: 1)
        } else if let u = ix.updated {
            add("Last content change \(u)", indent: 0)
        }
        if !ix.collections.isEmpty {
            add(ix.collections.map { "\($0.0) \($0.1)" }.joined(separator: " · "), indent: 0)
        }
        for n in ix.notes { add(n, dot: .systemYellow, indent: 1) }
        if let e = ix.error { add("qmd status: \(e)", dot: .systemRed, indent: 0) }

        // Actions and Settings submenus; the status above stays in the top-level menu.
        menu.addItem(.separator())
        let actions = NSMenu()
        add("Actions").submenu = actions
        add(indexing ? "Indexing…" : "Re-index Now", #selector(reindex), key: "r", enabled: !indexing, to: actions)
        add("Restart Server", #selector(restartServer), to: actions)
        add("Restart All", #selector(restartAll), to: actions)
        add(autoIndex ? "Pause Auto Re-index" : "Resume Auto Re-index", #selector(toggleAutoIndex), to: actions)
        add(serverEnabled ? "Stop Server" : "Start Server", #selector(toggleServer), to: actions)
        let delayMenu = NSMenu()
        for d in delays {
            let i = add(Self.duration(d), #selector(setDelay(_:)), to: delayMenu)
            i.representedObject = d
            i.state = d == settle ? .on : .off
        }
        add("Re-index Delay: \(Self.duration(settle))", to: actions).submenu = delayMenu

        let settings = NSMenu()
        add("Settings").submenu = settings
        add("Open Index Log", #selector(openIndexLog), to: settings)
        add("Open Server Log", #selector(openServerLog), to: settings)
        settings.addItem(.separator())
        let login = add("Launch at Login", #selector(toggleLogin), to: settings)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        add("Quit QMD Bar", #selector(NSApplication.terminate(_:)), key: "q", to: settings).target = NSApp
    }

    static func shortTime(_ d: Date, seconds: Bool = false) -> String {
        let f = DateFormatter()
        f.dateFormat = (Calendar.current.isDateInToday(d) ? "" : "EEE d MMM, ") + (seconds ? "HH:mm:ss" : "HH:mm")
        return f.string(from: d)
    }

    // MARK: Actions

    /// Run qmd commands in order, stopping at the first failure; then refresh.
    func act(_ steps: [[String]], quiet: Bool = false) {
        let work = { () -> String? in
            for step in steps {
                let r = Probe.qmd(step)
                if r.status != 0 { return "qmd \(step.joined(separator: " ")): \(Probe.lastLine(r.out))" }
            }
            return nil
        }
        if Self.cli { print(work() ?? "ok"); return }
        DispatchQueue.global(qos: .userInitiated).async {
            let err = work()
            DispatchQueue.main.async {
                self.serverError = err
                if let err, !quiet { self.alert("qmd failed", err) }
                for delay in [1.0, 4.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.refresh(full: true) }
                }
            }
        }
    }

    let startCommand = ["mcp", "--http", "--daemon", "--port", "\(port)"]

    func startServer() {
        lastStart = Date()
        act([startCommand], quiet: true)
    }

    @objc func reindex() {
        pending?.cancel()
        pendingAt = nil
        if Self.cli { print("index done (exit \(Probe.indexPass())), log: \(indexLog)"); return }
        guard !indexing else { dirty = true; return }
        indexing = true
        updateIcon()
        if menuOpen { build() }
        DispatchQueue.global(qos: .utility).async {
            let status = Probe.indexPass()
            DispatchQueue.main.async {
                self.indexing = false
                self.lastIndex = (Date(), status)
                if self.dirty { self.dirty = false; self.reindex() }
                else { self.updateIcon(); self.refresh(full: true) }
            }
        }
    }

    @objc func restartServer() {
        serverEnabled = true
        lastStart = Date()
        act([["mcp", "stop"], startCommand])
    }

    @objc func restartAll() {
        restartServer()
        reindex()
    }

    @objc func toggleAutoIndex() {
        autoIndex.toggle()
        if autoIndex { reindex() } else { pending?.cancel(); pendingAt = nil }
        updateIcon()
    }

    @objc func toggleServer() {
        if serverEnabled {
            let a = NSAlert()
            a.messageText = "Stop the qmd server?"
            a.informativeText = "MCP clients lose qmd search until you start it again."
            a.addButton(withTitle: "Stop")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
            serverEnabled = false
            act([["mcp", "stop"]])
        } else {
            serverEnabled = true
            startServer()
        }
    }

    @objc func setDelay(_ sender: NSMenuItem) {
        guard let d = sender.representedObject as? Double else { return }
        prefs.set(d, forKey: "settleSeconds")
        if pendingAt != nil { schedule() }   // a waiting pass now uses the new delay
    }

    @objc func openFolder(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc func openIndexLog() { open(indexLog) }
    @objc func openServerLog() { open(Probe.serverLog) }

    func open(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return alert("No log yet", path) }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            alert("Launch at Login failed", error.localizedDescription)
        }
    }

    static var cli = false

    func alert(_ title: String, _ text: String) {
        if Self.cli { print("\(title): \(text)"); return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}

let usage = """
    QMD Bar: keeps qmd running (MCP server + auto re-index). Run without arguments to start the menu bar app.

    usage: QMDBar [--print | --do <action> | --help]
      --print                 probe once and print the menu as text
      --do reindex            run one re-index pass (qmd update + qmd embed), wait for it, log to \(indexLog)
      --do restart-server     stop and start the qmd MCP server on port \(port)
      --do restart-all        restart-server, then reindex
      --help, -h              show this help

    settings: defaults write com.simbarras.qmd-bar port -int <port>          (default 8181)
              defaults write com.simbarras.qmd-bar settleSeconds -int <s>    (default 30, also in the menu)
    """

if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
    print(usage)
    exit(0)
}

// `QMDBar --print`: probe once and print the menu as text (a check without clicking the menu bar).
if CommandLine.arguments.contains("--print") {
    let a = App()
    a.snap = Probe.snapshot(full: true, previous: Snapshot())
    a.watched = a.snap.index.paths
    a.build()
    print("icon: \(a.health)")
    func dump(_ m: NSMenu, _ depth: Int) {
        for i in m.items {
            let mark = i.image != nil ? "● " : i.state == .on ? "✓ " : ""
            print(String(repeating: "  ", count: depth) + (i.isSeparatorItem ? "—"
                  : String(repeating: "  ", count: i.indentationLevel) + mark + i.title
                  + (i.submenu != nil ? " ▸" : "") + (i.isEnabled ? "" : "  [disabled]")))
            if let sub = i.submenu { dump(sub, depth + 1) }
        }
    }
    dump(a.menu, 0)
    NSStatusBar.system.removeStatusItem(a.item)
    exit(0)
}

// `QMDBar --do reindex|restart-server|restart-all`: run one menu action from the shell, same code path.
if let i = CommandLine.arguments.firstIndex(of: "--do") {
    App.cli = true
    let a = App()
    switch i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : "" {
    case "reindex": a.reindex()
    case "restart-server": a.restartServer()
    case "restart-all": a.restartAll()
    default: print(usage); exit(2)
    }
    NSStatusBar.system.removeStatusItem(a.item)
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
