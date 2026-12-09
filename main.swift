// QMD Bar: a menu bar app for the qmd services of the Obsidian vault.
// It reads and drives what already exists, nothing more:
//   launchd jobs com.simbarras.qmd-mcp (MCP server on :8181) and com.simbarras.qmd-watch (re-index watcher)
//   ~/.qmd-service.sh status   (qmd status with the right PATH)
//   ~/.cache/qmd/watch.log     (the watcher's "[time] index done (exit N)" stamps)
// Build and install: ./build.sh

import AppKit
import ServiceManagement

// MARK: - Configuration

let home = FileManager.default.homeDirectoryForCurrentUser.path
let serviceScript = "\(home)/.qmd-service.sh"
let watchLog = "\(home)/.cache/qmd/watch.log"
let serverLog = "\(home)/.cache/qmd/mcp.log"
let launchAgents = "\(home)/Library/LaunchAgents"
let port = 8181
let domain = "gui/\(getuid())"

enum Service: String {
    case server = "com.simbarras.qmd-mcp"
    case watcher = "com.simbarras.qmd-watch"
    var plist: String { "\(launchAgents)/\(rawValue).plist" }
    var target: String { "\(domain)/\(rawValue)" }
}

// MARK: - Model

struct Job {
    var loaded = false
    var pid: Int?
    var running: Bool { pid != nil }
}

struct IndexInfo {
    var docs: Int?
    var vectors: Int?
    var size: String?
    var updated: String?
    var notes: [String] = []                  // "Metadata: 3 need extraction", …
    var collections: [(String, Int)] = []
    var error: String?
}

struct Snapshot {
    var server = Job()
    var watcher = Job()
    var portOpen = false
    var indexing = false
    var lastIndex: (time: String, exit: Int)?
    var index = IndexInfo()

    enum Health { case ok, indexing, warning, down }
    var health: Health {
        if !server.running || !portOpen { return .down }
        if indexing { return .indexing }
        if !watcher.running || (lastIndex?.exit ?? 0) != 0 || index.error != nil { return .warning }
        return .ok
    }
}

// MARK: - Probing (off the main thread)

enum Probe {
    @discardableResult
    static func run(_ exe: String, _ args: [String]) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    static func match(_ pattern: String, _ s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            Range(m.range(at: i), in: s).map { String(s[$0]) } ?? ""
        }
    }

    static func jobs() -> [String: Job] {
        var jobs: [String: Job] = [:]
        for line in run("/bin/launchctl", ["list"]).out.split(separator: "\n") {
            let f = line.split(separator: "\t")
            guard f.count == 3, f[2].hasPrefix("com.simbarras.qmd") else { continue }
            jobs[String(f[2])] = Job(loaded: true, pid: Int(f[0]))
        }
        return jobs
    }

    static func tail(_ path: String, bytes: UInt64 = 32_768) -> [Substring] {
        guard let fh = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? fh.close() }
        let end = fh.seekToEndOfFile()
        fh.seek(toFileOffset: end > bytes ? end - bytes : 0)
        return String(decoding: fh.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
    }

    /// From the watcher's stamps: is a pass under way, and how did the last one end.
    static func watchLogState() -> (inProgress: Bool, last: (String, Int)?) {
        var latest: String?
        var last: (String, Int)?
        for line in tail(watchLog).reversed() {
            guard let m = match(#"^\[(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)\] (.*)$"#, String(line)) else { continue }
            if latest == nil { latest = m[2] }
            if let d = match(#"index done \(exit (\d+)\)"#, m[2]) {
                last = (m[1], Int(d[1]) ?? -1)
                break
            }
        }
        let inProgress = latest.map { $0.contains("re-indexing") || $0.hasPrefix("watcher started") } ?? false
        return (inProgress, last)
    }

    static func indexInfo() -> IndexInfo {
        let r = run("/bin/zsh", [serviceScript, "status"])
        let out = r.out.replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[A-Za-z]", with: "", options: .regularExpression)
        var info = IndexInfo()
        guard r.status == 0 else {
            info.error = out.split(separator: "\n").last.map(String.init) ?? "qmd status failed (\(r.status))"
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
        return info
    }

    static func snapshot(full: Bool, previous: Snapshot) -> Snapshot {
        var s = previous
        let jobs = jobs()
        s.server = jobs[Service.server.rawValue] ?? Job()
        s.watcher = jobs[Service.watcher.rawValue] ?? Job()
        s.portOpen = run("/usr/bin/nc", ["-z", "-G", "1", "localhost", "\(port)"]).status == 0
        let log = watchLogState()
        let qmdBusy = run("/usr/bin/pgrep", ["-f", "bin/qmd (update|cleanup|embed)"]).status == 0
        s.indexing = qmdBusy || (s.watcher.running && log.inProgress)
        s.lastIndex = log.last.map { (time: $0.0, exit: $0.1) }
        if full { s.index = indexInfo() }
        return s
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var snap = Snapshot()
    var busy = false
    var menuOpen = false
    var ticks = 0

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        updateIcon()
        refresh(full: true)
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ticks += 1
            self.refresh(full: self.ticks % 12 == 0)   // qmd status once a minute, the cheap checks every 5 s
        }
    }

    func refresh(full: Bool) {
        guard !busy else { return }
        busy = true
        let previous = snap
        DispatchQueue.global(qos: .utility).async {
            var s = Probe.snapshot(full: full, previous: previous)
            if !full && previous.indexing && !s.indexing {   // a pass just ended: fresh numbers
                s.index = Probe.indexInfo()
            }
            DispatchQueue.main.async {
                self.snap = s
                self.busy = false
                self.updateIcon()
                if self.menuOpen { self.build() }
            }
        }
    }

    // MARK: Icon

    func updateIcon() {
        let (symbol, tip): (String, String) = {
            switch snap.health {
            case .ok: return ("doc.text.magnifyingglass", "qmd: up, index current")
            case .indexing: return ("arrow.triangle.2.circlepath", "qmd: indexing…")
            case .warning: return ("exclamationmark.magnifyingglass", "qmd: needs attention")
            case .down: return ("exclamationmark.triangle", "qmd: server down")
            }
        }()
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        img?.isTemplate = true
        item.button?.image = img
        item.button?.toolTip = tip
    }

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
        header.attributedTitle = NSAttributedString(string: title,
            attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])
        header.isEnabled = false
        menu.addItem(header)

        // Services
        let server: (String, NSColor) =
            s.server.running && s.portOpen ? ("Server: up on :\(port)", .systemGreen)
            : s.server.running ? ("Server: running, port \(port) closed", .systemOrange)
            : s.server.loaded ? ("Server: crashed, launchd restarting it", .systemRed)
            : ("Server: stopped", .systemRed)
        add(server.0, dot: server.1)

        let watcher: (String, NSColor) =
            s.indexing ? ("Watcher: indexing…", .systemBlue)
            : s.watcher.running ? ("Watcher: watching for changes", .systemGreen)
            : s.watcher.loaded ? ("Watcher: crashed, launchd restarting it", .systemRed)
            : ("Watcher: paused (no auto re-index)", .systemOrange)
        add(watcher.0, dot: watcher.1)

        if let last = s.lastIndex {
            let ok = last.exit == 0
            add("Last index: \(Self.shortTime(last.time))" + (ok ? "" : " · failed (exit \(last.exit))"),
                dot: ok ? nil : .systemRed, indent: 1)
        }
        if let u = ix.updated {
            add("Last content change \(u)" + (ix.size.map { " · \($0)" } ?? ""), indent: 1)
        }
        if !ix.collections.isEmpty {
            add(ix.collections.map { "\($0.0) \($0.1)" }.joined(separator: " · "), indent: 1)
        }
        for n in ix.notes { add(n, dot: .systemYellow, indent: 1) }
        if let e = ix.error { add("qmd status: \(e)", dot: .systemRed, indent: 1) }

        // Actions
        menu.addItem(.separator())
        add(s.indexing ? "Indexing…" : "Re-index Now", #selector(reindex), key: "r", enabled: !s.indexing)
        add("Restart Server", #selector(restartServer))
        add("Restart All", #selector(restartAll))
        add(s.watcher.loaded ? "Pause Auto Re-index" : "Resume Auto Re-index", #selector(toggleWatcher))
        add(s.server.loaded ? "Stop Server" : "Start Server", #selector(toggleServer))

        menu.addItem(.separator())
        add("Open Watcher Log", #selector(openWatchLog))
        add("Open Server Log", #selector(openServerLog))

        menu.addItem(.separator())
        let login = add("Launch at Login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        add("Quit QMD Bar", #selector(NSApplication.terminate(_:)), key: "q").target = NSApp
    }

    static func shortTime(_ stamp: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let d = f.date(from: stamp) else { return stamp }
        let out = DateFormatter()
        out.dateFormat = Calendar.current.isDateInToday(d) ? "HH:mm" : "EEE d MMM, HH:mm"
        return out.string(from: d)
    }

    // MARK: Actions

    func launchctl(_ args: [String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Probe.run("/bin/launchctl", args)
            DispatchQueue.main.async {
                if r.status != 0 { self.alert("launchctl \(args.joined(separator: " ")) failed", r.out) }
                for delay in [1.0, 4.0] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.refresh(full: true) }
                }
            }
        }
    }

    /// The watcher indexes on start (catching up on everything), so a re-index is a watcher (re)start:
    /// one indexer at a time, and its output lands in watch.log like every other pass.
    @objc func reindex() {
        if snap.watcher.loaded { launchctl(["kickstart", "-k", Service.watcher.target]) }
        else { launchctl(["bootstrap", domain, Service.watcher.plist]) }
    }

    @objc func restartServer() { launchctl(["kickstart", "-k", Service.server.target]) }

    @objc func restartAll() {
        restartServer()
        reindex()
    }

    @objc func toggleWatcher() {
        if snap.watcher.loaded { launchctl(["bootout", Service.watcher.target]) }
        else { launchctl(["bootstrap", domain, Service.watcher.plist]) }
    }

    @objc func toggleServer() {
        if snap.server.loaded {
            let a = NSAlert()
            a.messageText = "Stop the qmd server?"
            a.informativeText = "Claude loses vault search until you start it again (or until next login)."
            a.addButton(withTitle: "Stop")
            a.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertFirstButtonReturn else { return }
            launchctl(["bootout", Service.server.target])
        } else {
            launchctl(["bootstrap", domain, Service.server.plist])
        }
    }

    @objc func openWatchLog() { NSWorkspace.shared.open(URL(fileURLWithPath: watchLog)) }
    @objc func openServerLog() { NSWorkspace.shared.open(URL(fileURLWithPath: serverLog)) }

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

// `QMDBar --print`: probe once and print the menu as text (a check without clicking the menu bar).
if CommandLine.arguments.contains("--print") {
    let a = App()
    a.snap = Probe.snapshot(full: true, previous: Snapshot())
    a.build()
    print("icon: \(a.snap.health)")
    for i in a.menu.items {
        let mark = i.image != nil ? "● " : i.state == .on ? "✓ " : ""
        print(i.isSeparatorItem ? "—" : String(repeating: "  ", count: i.indentationLevel) + mark + i.title
              + (i.isEnabled ? "" : "  [disabled]"))
    }
    NSStatusBar.system.removeStatusItem(a.item)
    exit(0)
}

// `QMDBar --do reindex|restart-server|restart-all`: run one menu action from the shell, same code path.
if let i = CommandLine.arguments.firstIndex(of: "--do"), i + 1 < CommandLine.arguments.count {
    App.cli = true
    let a = App()
    a.snap = Probe.snapshot(full: false, previous: Snapshot())
    switch CommandLine.arguments[i + 1] {
    case "reindex": a.reindex()
    case "restart-server": a.restartServer()
    case "restart-all": a.restartAll()
    default: print("usage: QMDBar --do reindex|restart-server|restart-all"); exit(2)
    }
    RunLoop.main.run(until: Date() + 2)   // let launchctl return
    NSStatusBar.system.removeStatusItem(a.item)
    exit(0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
