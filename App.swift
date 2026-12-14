import AppKit
import Carbon.HIToolbox
import ServiceManagement
import UserNotifications

/// The menu bar icon's state. Precedence: server down > indexing > warning.
enum Health { case ok, indexing, warning, down }

/// State, refresh loop, watcher, server and actions. The icon and menu are in Menu.swift.
final class App: NSObject, NSApplicationDelegate, NSMenuDelegate, NSSearchFieldDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var snap = Snapshot()                     // latest probe result
    var busy = false                          // a probe is running: don't start another
    var fullPending = false                   // a full probe was asked for while busy: run it next
    var menuOpen = false
    var ticks = 0                             // 5 s timer ticks; every 12th checks /health, every 120th runs a full probe
    var started = false                       // the first probe is done and the launch pass has started

    // Server: kept up while `serverEnabled`; a failed start is retried at most every 30 s.
    var serverError: String?                  // last failed server command, shown in the menu
    var lastStart = Date.distantPast

    // Auto re-index
    var stream: FSEventStreamRef?
    var watched: [String] = []
    var extensions: Set<String> = ["md"]      // the file extensions that trigger a pass (`IndexInfo.extensions`)
    var pending: DispatchWorkItem?
    var pendingAt: Date? { didSet { showWaiting() } }   // when the scheduled pass will run
    var lastChange = Date.distantPast         // the quiet window starts here
    var changes: [String: Int] = [:]          // the files changed since the last pass, with their score (`score`)
    var known: Set<String> = []               // the files there are, to tell a new one from an edit
    var folderChanged = false                 // a folder too: how many files that is is unknown
    var curveWindow: CurveWindow?             // Re-index Delay… (Watching row), made on first use and reused
    var recent: [(path: String, time: Date)] = []   // the latest changed paths, newest first
    var indexing = false
    var dirty = false                         // changes arrived during a pass: run another one after it
    var cleanupNext = false                   // the next pass ends with `qmd cleanup` (Re-index and Clean Up, Last index row)
    var lastIndex: (time: Date, exit: Int32, secs: Double)?
    var embedModel: String?                   // what the last pass's `qmd embed` named; kept when a pass skips embed
    var orphans: Int?                         // what `qmd cleanup` would remove, counted after each pass; nil: not yet, or the dry run failed
    var progress: (step: String, percent: Int)?   // the running pass's qmd step and how far it is
    var spin: Timer?                          // turns the icon while indexing
    var spinFrame = 0

    // Search: a field at the top of the menu, kept across rebuilds so typing survives them
    let searchItem = NSMenuItem(title: "Search", action: nil, keyEquivalent: "")
    let field = NSSearchField()
    let pills = NSSegmentedControl()          // a toggle per collection, above the field
    var ticked: [String]?                     // collections ticked; nil: the default ones
    let rerankBox = NSButton(checkboxWithTitle: "Rerank", target: nil, action: nil)   // right of the pills
    let modes = NSSegmentedControl()          // Keyword / Semantic / Hybrid (searchTypes), between the pills and the box
    var reranking: Bool?                      // the box; nil: rerankDefault
    var rerank: Bool { reranking ?? rerankDefault }
    var query = ""                            // the search whose results are shown
    var hits: [Hit] = []
    var searching = false
    var searchError: String?
    var searchTime: Double?                   // how long the shown results took, in seconds
    var hotKeyRef: EventHotKeyRef?            // the registered global hotkey (`hotKey`)
    var hotKeyHandler: EventHandlerRef?
    var contextsWindow: ContextsWindow?       // Contexts… (Index row), made on first use and reused

    var health: Health {
        if !snap.serverUp { return .down }
        if indexing { return .indexing }
        if !autoIndex || (lastIndex?.exit ?? 0) != 0 || snap.index.error != nil { return .warning }
        return .ok
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        item.button?.imagePosition = .imageLeft
        item.button?.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        UNUserNotificationCenter.current().delegate = self
        // Low Power Mode defers embedding (Probe.indexPass): catch up when it ends; a pass with nothing to do is cheap.
        NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            if autoIndex && !ProcessInfo.processInfo.isLowPowerModeEnabled { self.reindex() }
            self.rebuildIfOpen()
        }
        updateIcon()
        registerHotKey()
        refresh(full: true)
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.ticks += 1
            // the port every 5 s, /health every minute, qmd status every 10 min (and on menu open, after each pass)
            self.refresh(full: self.ticks % 120 == 0, health: self.ticks % 12 == 0)
        }
        timer.tolerance = 1   // let macOS batch this wakeup with others
        RunLoop.main.add(timer, forMode: .common)   // .common: keep ticking (and the countdown moving) while the menu is open
    }

    func refresh(full: Bool, health: Bool = false) {
        guard !busy else { fullPending = fullPending || full; return }
        busy = true
        let previous = snap
        DispatchQueue.global(qos: .utility).async {
            let s = Probe.snapshot(full: full, health: health, previous: previous)
            DispatchQueue.main.async {
                self.snap = s
                self.busy = false
                if full && s.index.error == nil {   // a failed status keeps the watcher and the Contexts window as they were
                    self.watch(s.index)
                    let names = s.index.collections.map(\.name)   // a collection added or removed: the open Contexts window follows
                    if let w = self.contextsWindow, w.window?.isVisible == true, w.collections != names { w.load(names) }
                }
                if !self.started {                    // first probe done: start what should run
                    self.started = true
                    if autoIndex { self.reindex() }   // catch up on changes made while we were not running
                }
                // Down on two probes in a row (or at launch): one slow /health must not kill a working server.
                if serverEnabled && !s.serverUp && !previous.serverUp && Date().timeIntervalSince(self.lastStart) > 30 {
                    self.startServer()
                }
                self.updateIcon()
                self.rebuildIfOpen()
                if self.fullPending { self.fullPending = false; self.refresh(full: true) }
            }
        }
    }

    // MARK: Hotkey

    /// (Re-)register the global hotkey (`hotKey`), or only unregister it when none: Carbon's, so no Accessibility permission. A taken combo is logged, not fatal.
    func registerHotKey() {
        if hotKeyHandler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, me in
                Unmanaged<App>.fromOpaque(me!).takeUnretainedValue().openSearch()
                return noErr
            }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        }
        if let r = hotKeyRef { UnregisterEventHotKey(r); hotKeyRef = nil }
        let (code, mods) = hotKey
        if code < 0 { return }   // Search Hotkey: None
        let err = RegisterEventHotKey(UInt32(code), UInt32(mods), EventHotKeyID(signature: 0x71626172 /* qbar */, id: 1),
                                      GetApplicationEventTarget(), 0, &hotKeyRef)
        if err != noErr { NSLog("QMD Bar: hotkey \(hotKeyLabel) not registered (error \(err)), taken by another app?") }
    }

    /// The hotkey: open the menu as a click on the icon does; `menuWillOpen` focuses the search field.
    @objc func openSearch() {
        if !menuOpen { item.button?.performClick(nil) }
    }

    // MARK: Watcher

    func watch(_ ix: IndexInfo) {
        let paths = ix.paths
        guard paths != watched || ix.extensions != extensions else { return }
        extensions = ix.extensions
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
        watched = paths
        known = Probe.files(paths, extensions: extensions)
        guard !paths.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            let app = Unmanaged<App>.fromOpaque(info!).takeUnretainedValue()
            let changed = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            let hits = (0..<min(count, changed.count)).filter { App.triggers(changed[$0], flags[$0], roots: app.watched, extensions: app.extensions) }
            if !hits.isEmpty {
                app.changed(hits.map { changed[$0] }, folder: hits.contains { flags[$0] & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile) == 0 })
            }
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, paths as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 2,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    /// Does this FSEvents event change what qmd indexes? A content change (created, modified, renamed,
    /// removed; not xattr/metadata-only, which iCloud and Spotlight do all the time) to a file with one of the
    /// watched patterns' `extensions` ("*": any), or to a folder (a folder moved in, or deleted to the Trash, sends
    /// no events for its files), or a rescan after dropped events. Never inside hidden folders (.git, .obsidian, .trash…).
    /// shortcut: matches the patterns' extensions, not their whole glob; a stray pass is a cheap no-op for qmd.
    static func triggers(_ path: String, _ f: FSEventStreamEventFlags, roots: [String], extensions: Set<String> = ["md"]) -> Bool {
        let root = roots.first { path.hasPrefix($0) } ?? ""
        guard !path.dropFirst(root.count).contains("/.") else { return false }
        if f & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 { return true }
        let content = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
            | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemModified)
        guard f & content != 0 else { return false }
        if f & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir) != 0 { return true }
        guard f & FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsFile) != 0 else { return false }
        return extensions.contains("*") || extensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// `folder`: one of them is a folder (moved, deleted…), or a rescan: its files send no events of their own.
    func changed(_ paths: [String], folder: Bool) {
        for p in paths {
            recent.removeAll { $0.path == p }
            recent.insert((p, Date()), at: 0)
        }
        recent = Array(recent.prefix(5))
        lastChange = Date()
        for p in Set(paths) {
            let exists = FileManager.default.fileExists(atPath: p)
            changes[p] = App.score(changes[p] ?? 0, exists: exists, known: known.contains(p), scores)
            if exists { known.insert(p) } else { known.remove(p) }
        }
        if folder { folderChanged = true }   // `known` is listed again by the next pass: until then the score is unknown
        schedule()
    }

    /// A file's score after one more event (at most one per file in each 2 s batch): a new file or a deleted one sets it,
    /// an edit adds to it. From the disk and `known`, not the event's flags: "created" stays on later edits, and is also
    /// what an editor that saves by replacing the file sends (checked by `--selftest`).
    static func score(_ before: Int, exists: Bool, known: Bool, _ scores: [Int]) -> Int {
        !exists ? scores[2] : known ? before + scores[1] : scores[0]
    }

    /// The score of the changes since the last pass, all files together; nil: unknown, a folder changed.
    var score: Int? { folderChanged ? nil : changes.values.reduce(0, +) }
    /// The waiting changes, as the Watching row and the curve window name them.
    var changedText: String {
        folderChanged ? "Folder changed" : "\(changes.count) file\(changes.count == 1 ? "" : "s") changed (score \(score ?? 0))"
    }
    /// The quiet time the waiting changes need.
    var delay: Double { quiet(score, delayCurve) }

    /// (Re)start the quiet window: the pass runs `delay` seconds after the last change.
    func schedule() {
        guard autoIndex else { return }
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.reindex() }
        pending = w
        let wait = max(0, (lastChange + delay).timeIntervalSinceNow)
        pendingAt = Date() + wait
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + wait, execute: w)   // wall: `deadline` stops while the Mac sleeps
        updateIcon()
        rebuildIfOpen()
    }

    /// Re-index Delay… (Watching row): the delay curve's window.
    @objc func showCurve() {
        if curveWindow == nil {
            curveWindow = CurveWindow { [weak self] in
                guard let self else { return }
                if self.pendingAt != nil { self.schedule() }
            }
        }
        showWaiting()
        curveWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)   // an LSUIElement app's window opens behind the front app otherwise
    }

    func showWaiting() { curveWindow?.show(waiting: pendingAt == nil ? nil : (changedText, score, delay)) }

    // MARK: Server

    /// Run qmd server commands in order, stopping at the first failure; keep the error for the menu
    /// (alert it unless `quiet`), then refresh to see the new server state.
    func serverCommand(_ steps: [[String]], quiet: Bool = false) {
        let work = { () -> String? in
            for step in steps {
                let r = Probe.qmd(step)
                if r.status != 0 { return "qmd \(step.joined(separator: " ")): \(Probe.lastLine(r.out))" }
            }
            return nil
        }
        if Self.cli { let err = work(); print(err ?? "ok"); if err != nil { Self.cliFailed = true }; return }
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

    // Stops first: a hung server (port open, /health failing) makes qmd refuse to start; `qmd mcp stop` exits 0 when none runs.
    func startServer(quiet: Bool = true) {
        lastStart = Date()
        serverCommand([["mcp", "stop"], startCommand], quiet: quiet)
    }

    // MARK: Actions (menu items; `--do` calls the same methods)

    @objc func reindex() {
        pending?.cancel()
        pendingAt = nil
        if Self.cli {
            let status = Probe.indexPass(cleanup: cleanupNext).result.status
            print("index done (exit \(status)), log: \(indexLog)")
            if status != 0 { Self.cliFailed = true }
            return
        }
        guard !indexing else { dirty = true; return }
        indexing = true
        changes = [:]   // this pass takes them
        if folderChanged { known = Probe.files(watched, extensions: extensions) }
        folderChanged = false
        let cleanup = cleanupNext
        cleanupNext = false
        updateIcon()
        rebuildIfOpen()
        DispatchQueue.global(qos: .utility).async {
            let t0 = Date()
            let (r, model) = Probe.indexPass(cleanup: cleanup) { step, pct in
                DispatchQueue.main.async {
                    if let p = self.progress, p == (step, pct) { return }
                    self.progress = (step, pct)
                    self.updateIcon()
                    self.rebuildIfOpen()
                }
            }
            let secs = Date().timeIntervalSince(t0)
            let orphans = Probe.orphanCount()
            DispatchQueue.main.async {
                self.orphans = orphans
                if let model { self.embedModel = model }
                if r.status != 0 && (self.lastIndex?.exit ?? 0) == 0 {   // only when it starts failing, not on every pass
                    let line = Probe.lastLine(r.out)
                    self.notify("qmd re-index failed", line.isEmpty ? "exit \(r.status)" : line)
                }
                self.indexing = false
                self.progress = nil
                self.lastIndex = (Date(), r.status, secs)
                if self.dirty { self.dirty = false; self.reindex() }
                else { self.updateIcon(); self.refresh(full: true) }
            }
        }
    }

    /// Re-index and Clean Up (the Last index row's submenu): a re-index pass that ends with `qmd cleanup`.
    @objc func cleanUp() {
        cleanupNext = true
        reindex()
    }

    var serverURL: String { "http://localhost:\(port)/mcp" }

    func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    /// Copy URL (the server row's submenu).
    @objc func copyServerURL() { copy(serverURL) }

    @objc func restartServer() {
        serverEnabled = true
        startServer(quiet: false)
    }

    /// Watching row: tick or untick a collection for the watcher.
    @objc func toggleWatch(_ sender: NSMenuItem) {
        guard let c = sender.representedObject as? String else { return }
        unwatchedCollections = unwatchedCollections.contains(c) ? unwatchedCollections.filter { $0 != c } : unwatchedCollections + [c]
        watch(snap.index)
    }

    /// Add Folder… (Index row): a folder becomes a collection, named after it, with qmd's default **/*.md pattern.
    @objc func addFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.prompt = "Add"
        p.message = "Choose a folder of notes to make searchable"
        NSApp.activate(ignoringOtherApps: true)   // an LSUIElement app's panel opens behind the front app otherwise
        guard p.runModal() == .OK, let url = p.url else { return }
        collectionCommand(["collection", "add", url.path, "--name", Probe.collectionName(url.path, taken: snap.index.collections.map(\.name))])
    }

    /// Contexts… (Index row): the collections as folder trees, with the context each folder or file has.
    @objc func showContexts() {
        if contextsWindow == nil { contextsWindow = ContextsWindow() }
        contextsWindow?.show(snap.index.collections.map(\.name))
    }

    /// Remove <name>… (Option on a collection in the Index row): drops its documents from the index, not its files.
    @objc func removeCollection(_ sender: NSMenuItem) {
        guard let c = sender.representedObject as? String else { return }
        let a = NSAlert()
        a.messageText = "Remove the collection “\(c)”?"
        a.informativeText = "qmd drops its documents from the index, so search no longer finds them. The folder and its files stay."
        a.addButton(withTitle: "Remove").hasDestructiveAction = true
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        collectionCommand(["collection", "remove", c])
    }

    /// A qmd collection command off the main thread; its error goes to an alert. Then the status (the watcher follows it) and a pass.
    func collectionCommand(_ args: [String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Probe.qmd(args)
            DispatchQueue.main.async {
                if r.status != 0 {
                    let out = r.out.split(separator: "\n").suffix(5).joined(separator: "\n")   // qmd's message, not a whole stack trace
                    self.alert("qmd collection \(args[1]) failed", out.isEmpty ? "exit \(r.status)" : out)
                }
                self.refresh(full: true)
                self.reindex()
            }
        }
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
            serverCommand([["mcp", "stop"]])
        } else {
            serverEnabled = true
            startServer()
        }
    }

    /// The collections the search covers: the ticked ones, in qmd's order.
    var searchIn: [String] {
        let on = ticked ?? snap.index.searchDefault
        return snap.index.collections.map(\.name).filter(on.contains)
    }

    /// A collection pill above the search field: the shown search runs again.
    @objc func tick(_ sender: NSSegmentedControl) {
        ticked = (0..<sender.segmentCount).filter(sender.isSelected).compactMap(sender.label)
        search(field)
    }

    /// The Rerank box by the search field: the shown search runs again.
    @objc func toggleRerank(_ sender: NSButton) {
        reranking = sender.state == .on
        search(field)
    }

    /// Keyword / Semantic / Hybrid by the search field: remembered, the shown search runs again.
    @objc func setMode(_ sender: NSSegmentedControl) {
        searchTypes = searchModes[sender.selectedSegment].value
        search(field)
    }

    /// Search Hotkey (Settings): saved and registered at once.
    @objc func setHotKey(_ sender: NSMenuItem) {
        guard let k = sender.representedObject as? [Int] else { return }
        hotKey = (k[0], k[1])
        registerHotKey()
    }

    /// Rerank by Default (Settings): the box follows.
    @objc func toggleRerankDefault() {
        rerankDefault.toggle()
        reranking = nil
        search(field)
    }

    /// Minimum Score (Settings): search again with it.
    @objc func setMinScore(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? Double else { return }
        minScore = s
        search(field)
    }

    /// Default Search: toggle a collection, or back to qmd's default ones; the pills follow.
    @objc func setDefaultCollection(_ sender: NSMenuItem) {
        if let c = sender.representedObject as? String {
            let d = snap.index.searchDefault
            defaultCollections = d.contains(c) ? d.filter { $0 != c } : d + [c]
        } else {
            defaultCollections = nil
        }
        ticked = nil
        search(field)
    }

    /// Typing in the search field (or clearing it): run the search, show the results under the field.
    @objc func search(_ sender: NSSearchField) {
        query = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        hits = []
        searchError = nil
        let cols = searchIn
        if !query.isEmpty && cols.isEmpty && !snap.index.collections.isEmpty { searchError = "Tick a collection to search" }
        searching = !query.isEmpty && searchError == nil
        rebuildIfOpen(force: true)
        guard searching else { return }
        let q = query, roots = snap.index.roots, rr = rerank, ty = searchTypes, ms = minScore
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = Date()
            let r = Probe.search(q, types: ty, in: cols, rerank: rr, minScore: ms, roots: roots)
            let secs = Date().timeIntervalSince(t0)
            DispatchQueue.main.async {
                guard q == self.query && cols == self.searchIn && rr == self.rerank && ty == searchTypes && ms == minScore else { return }   // a newer search replaced this one
                self.searching = false
                self.searchTime = secs
                (self.hits, self.searchError) = r
                self.rebuildIfOpen(force: true)
            }
        }
    }

    /// Return in the search field opens the top result and closes the menu; before results arrive it just searches.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        // The field sends its search after a pause: text typed since then still has the old query's hits.
        guard sel == #selector(NSResponder.insertNewline(_:)),
              field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) == query, let p = hits.first?.path,
              FileManager.default.fileExists(atPath: p) else { return false }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
        menu.cancelTracking()
        return true
    }

    @objc func openPath(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: p))
    }

    @objc func revealPath(_ sender: NSMenuItem) {
        guard let p = sender.representedObject as? String else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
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

    // MARK: Notifications

    func notify(_ title: String, _ body: String) {
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            let n = UNMutableNotificationContent()
            n.title = title
            n.body = body
            c.add(UNNotificationRequest(identifier: "index-failed", content: n, trigger: nil))
        }
    }

    /// Clicking the notification opens the index log.
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async { self.openIndexLog(); done() }
    }

    // MARK: CLI mode

    static var cli = false                    // `--do`: run actions synchronously and print instead of alerting
    static var cliFailed = false              // `--do`: an action failed, exit 1

    func alert(_ title: String, _ text: String) {
        if Self.cli { print("\(title): \(text)"); return }
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
