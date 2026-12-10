import AppKit
import ServiceManagement

/// The menu bar icon and the menu, rebuilt from scratch from App's state.
extension App {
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
        let spinning = health == .indexing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if spinning, spin == nil {
            let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self else { return }
                self.spinFrame += 1
                self.item.button?.image = Self.spinFrames[self.spinFrame % Self.spinFrames.count]
            }
            RunLoop.main.add(t, forMode: .common)   // keep turning while the menu is open
            spin = t
        } else if !spinning {
            spin?.invalidate()
            spin = nil
        }
        let img = spinning && !Self.spinFrames.isEmpty ? Self.spinFrames[spinFrame % Self.spinFrames.count]
            : waiting ? Self.pendingIcon : NSImage(systemSymbolName: symbol, accessibilityDescription: tip)
        img?.isTemplate = true
        item.button?.image = img
        item.button?.setAccessibilityLabel(tip)
        item.button?.title = progress.map { " \($0.percent)%" } ?? ""
        item.button?.toolTip = waiting ? "qmd: change detected, re-index soon" : progress != nil ? "qmd: \(progressText)" : tip
    }

    /// "embedding 45%" while a pass reports progress.
    var progressText: String {
        progress.map { "\($0.step == "embed" ? "embedding" : "updating") \($0.percent)%" } ?? "indexing…"
    }

    /// The indexing symbol at 12 angles, clockwise, on a square canvas so turning never clips it.
    static let spinFrames: [NSImage] = {
        guard let s = NSImage(systemSymbolName: "arrow.triangle.2.circlepath", accessibilityDescription: nil) else { return [] }
        let side = max(s.size.width, s.size.height)
        return (0..<12).map { i in
            let img = NSImage(size: NSSize(width: side, height: side), flipped: false) { r in
                let t = NSAffineTransform()
                t.translateX(by: r.midX, yBy: r.midY)
                t.rotate(byDegrees: -30 * CGFloat(i))
                t.translateX(by: -r.midX, yBy: -r.midY)
                t.concat()
                s.draw(in: NSRect(x: (side - s.size.width) / 2, y: (side - s.size.height) / 2,
                                  width: s.size.width, height: s.size.height))
                return true
            }
            img.isTemplate = true
            return img
        }
    }()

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
        // Type right away: focus the search field once the menu's window is up.
        RunLoop.main.perform(inModes: [.eventTracking]) { self.field.window?.makeFirstResponder(self.field) }
    }

    func menuDidClose(_ menu: NSMenu) { menuOpen = false }

    /// Rebuild the open menu, unless an item is highlighted (`force` aside): a rebuild drops the highlight and closes an open submenu.
    func rebuildIfOpen(force: Bool = false) {
        if menuOpen && (force || menu.highlightedItem == nil) { build() }
    }

    @discardableResult
    func add(_ title: String, _ action: Selector? = nil, key: String = "", icon: String? = nil, dot color: NSColor? = nil,
             sub: String? = nil, enabled: Bool = true, indent: Int = 0, to m: NSMenu? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        i.isEnabled = enabled
        i.indentationLevel = indent
        i.subtitle = sub
        i.image = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
        // Icons show on macOS 14–26; macOS 27 menus draw no item images at all, so status is a coloured dot in the title: text.
        if let color {
            let t = NSMutableAttributedString(string: "●  ", attributes: [.foregroundColor: color, .font: NSFont.menuFont(ofSize: 10), .baselineOffset: 1])
            t.append(NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)]))
            i.attributedTitle = t
        }
        (m ?? menu).addItem(i)
        return i
    }

    /// Option-key alternate of a file row `i` (just added): same title, reveals the file in Finder.
    func addReveal(_ i: NSMenuItem) {
        let r = add(i.title, #selector(revealPath(_:)), icon: "folder", sub: "Reveal in Finder", enabled: i.isEnabled)
        r.representedObject = i.representedObject
        r.isAlternate = true
        r.keyEquivalentModifierMask = .option
    }

    func section(_ title: String) { menu.addItem(.sectionHeader(title: title)) }

    func build() {
        for i in menu.items where i !== searchItem { menu.removeItem(i) }   // the field keeps focus and text
        let s = snap
        let ix = s.index

        // Search, as Claude searches through qmd's MCP server; a result opens in the default app for .md.
        if searchItem.view == nil {
            field.target = self
            field.action = #selector(search(_:))
            field.delegate = self   // Return opens the top result
            field.frame = NSRect(x: 14, y: 4, width: 292, height: 22)
            field.autoresizingMask = .width
            pills.trackingMode = .selectAny
            pills.controlSize = .small
            pills.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            pills.target = self
            pills.action = #selector(tick(_:))
            rerankBox.controlSize = .small
            rerankBox.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            rerankBox.target = self
            rerankBox.action = #selector(toggleRerank(_:))
            modes.trackingMode = .selectOne
            modes.controlSize = .small
            modes.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            modes.segmentCount = searchModes.count
            for (k, m) in searchModes.enumerated() { modes.setLabel(m.key, forSegment: k) }
            modes.target = self
            modes.action = #selector(setMode(_:))
            modes.sizeToFit()
            modes.setFrameOrigin(NSPoint(x: 14, y: 31))
            rerankBox.sizeToFit()
            rerankBox.setFrameOrigin(NSPoint(x: modes.frame.maxX + 10, y: 33))
            let v = NSView(frame: NSRect(x: 0, y: 0, width: max(320, rerankBox.frame.maxX + 14), height: 56))
            v.autoresizingMask = .width
            v.addSubview(pills)
            v.addSubview(modes)
            v.addSubview(rerankBox)
            v.addSubview(field)
            searchItem.view = v
        }
        // A control, not menu items: clicking a menu item would close the menu. Rebuilt only when collections change.
        let names = ix.collections.map(\.name)
        if (0..<pills.segmentCount).compactMap(pills.label) != names {
            pills.segmentCount = names.count
            for (k, n) in names.enumerated() { pills.setLabel(n, forSegment: k) }
            pills.sizeToFit()
            pills.setFrameOrigin(NSPoint(x: 14, y: 31))
            modes.setFrameOrigin(NSPoint(x: pills.frame.maxX + 10, y: 31))
            rerankBox.setFrameOrigin(NSPoint(x: modes.frame.maxX + 10, y: modes.frame.midY - rerankBox.frame.height / 2))
            // Many collections widen the menu to fit the pills; the field follows (autoresizingMask .width).
            searchItem.view?.setFrameSize(NSSize(width: max(320, rerankBox.frame.maxX + 14), height: 56))
        }
        let on = searchIn
        for (k, n) in names.enumerated() { pills.setSelected(on.contains(n), forSegment: k) }
        modes.selectedSegment = searchModes.firstIndex { $0.value == searchTypes } ?? -1
        rerankBox.state = rerank ? .on : .off
        field.placeholderString = (on.isEmpty ? "Search notes" : "Search " + on.joined(separator: ", ")) + (hotKey.code < 0 ? "" : "  (\(hotKeyLabel))")
        if searchItem.menu == nil { menu.addItem(searchItem) }
        if searching { add("Searching…", icon: "ellipsis.circle", enabled: false) }
        if let e = searchError { add(e, dot: .systemRed, enabled: false) }
        if !query.isEmpty && !searching && searchError == nil && hits.isEmpty { add("No results", icon: "questionmark.circle", enabled: false) }
        if !hits.isEmpty {   // a new search clears the hits, so `rerank` is the shown one's
            let by = rerank ? " · reranked" + (ix.models["rerank"].map { " by " + $0 } ?? "") : ""
            section("Results" + (searchTime.map { " · " + Self.secs($0) } ?? "") + by)
        }
        for h in hits {
            let rel = h.rel ?? h.file
            let file = ((rel as NSString).lastPathComponent as NSString).deletingPathExtension
            let name = h.heading.map { $0 == file ? file : "\(file) · \($0)" } ?? file   // an H1 repeating the name adds nothing
            // The folder inside its collection ("Notes/Concepts"), or the collection's name for a file at its root.
            let dir = (rel as NSString).deletingLastPathComponent
            let score = h.score.map { "\(Int(($0 * 100).rounded()))%" } ?? ""
            let i = add(name, #selector(openPath(_:)), icon: "doc.text",
                        sub: [dir.isEmpty ? h.collection ?? "" : dir, score].filter { !$0.isEmpty }.joined(separator: " — "),
                        enabled: h.path.map { FileManager.default.fileExists(atPath: $0) } ?? false)
            i.representedObject = h.path
            i.toolTip = h.snippet
            addReveal(i)
        }

        // Status: each row's submenu holds the actions for what it shows (a row with a submenu ignores its own action).
        section("Status")
        let server = NSMenu()
        add("Copy URL", #selector(copyServerURL), icon: "doc.on.doc", to: server)
        add("Restart Server", #selector(restartServer), icon: "arrow.counterclockwise", to: server)
        add(serverEnabled ? "Stop Server" : "Start Server", #selector(toggleServer), icon: serverEnabled ? "stop.circle" : "play.circle", to: server)
        server.addItem(.separator())
        add("Open Server Log", #selector(openServerLog), icon: "terminal", to: server)
        let serverRow: NSMenuItem
        if s.serverUp { serverRow = add("Server running", dot: .systemGreen, sub: [serverURL, s.index.version.map { "qmd \($0)" }].compactMap { $0 }.joined(separator: " · ")) }
        else if !serverEnabled { serverRow = add("Server stopped", dot: .systemRed) }
        else if let e = serverError { serverRow = add("Server down", dot: .systemRed, sub: e) }
        else { serverRow = add("Server starting…", dot: .systemOrange) }
        serverRow.submenu = server

        let pending = pendingAt.map { "Change detected · re-index in \(Self.duration(max(0, $0.timeIntervalSinceNow.rounded())))" }
        let watching = NSMenu()
        add(autoIndex ? "Pause Auto Re-index" : "Resume Auto Re-index", #selector(toggleAutoIndex), icon: autoIndex ? "pause.circle" : "play.circle", to: watching)
        let delayMenu = NSMenu()
        for d in delays {
            let i = add(Self.duration(d), #selector(setDelay(_:)), to: delayMenu)
            i.representedObject = d
            i.state = d == settle ? .on : .off
        }
        add("Re-index Delay: \(Self.duration(settle))", icon: "timer", to: watching).submenu = delayMenu
        // A collection per row, ticked if watched; opening its folder is the Index row's job.
        let cols = ix.collections.filter { ix.roots[$0.name] != nil }
        let watchedCols = cols.filter { !unwatchedCollections.contains($0.name) }
        if !cols.isEmpty { watching.addItem(.separator()) }
        for c in cols {
            let i = add(c.name, #selector(toggleWatch(_:)), to: watching)
            i.representedObject = c.name
            i.state = watchedCols.contains { $0.name == c.name } ? .on : .off
        }
        let watchRow: NSMenuItem
        if !autoIndex { watchRow = add("Auto re-index paused", dot: .systemOrange) }
        else if watched.isEmpty { watchRow = add("No collection to watch", dot: .systemOrange) }
        else {
            watchRow = add("Watching \(watchedCols.count) collection\(watchedCols.count == 1 ? "" : "s")", dot: pending == nil ? .systemGreen : .systemBlue,
                           sub: pending ?? "No change detected")
        }
        watchRow.submenu = watching
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            add("Low Power Mode", dot: .systemOrange, sub: "Embedding waits until it ends", enabled: false)
        }
        // One row: last pass · orphan count (nil: no pass yet, or the dry run failed); worst colour wins.
        let failed = (lastIndex?.exit ?? 0) != 0
        let row = [indexing ? "Indexing" : lastIndex.map { failed ? "Last index failed" : "Last index \(Self.ago($0.time))" },
                   orphans.map { "\($0) orphan\($0 == 1 ? "" : "s")" }].compactMap { $0 }
        let subs = [indexing ? progressText : nil,
                    lastIndex.flatMap { !indexing && failed ? "\(Self.ago($0.time)) · exit \($0.exit)" : nil },
                    indexing ? nil : lastIndex.map { "Took \(Self.secs($0.secs))" }].compactMap { $0 }
        if !row.isEmpty {
            let pass = NSMenu()
            add("Re-index Now", #selector(reindex), key: "r", icon: "arrow.clockwise", to: pass)
            add(indexing ? "Clean Up After This Pass" : "Re-index and Clean Up", #selector(cleanUp), icon: "trash", to: pass)
            pass.addItem(.separator())
            add("Open Index Log", #selector(openIndexLog), icon: "doc.plaintext", to: pass)
            let i = add(row.joined(separator: " · "),
                        dot: indexing ? .systemBlue : failed ? .systemRed : Self.orphanColor(orphans ?? 0, vectors: ix.vectors ?? ix.docs ?? 0),
                        sub: subs.isEmpty ? nil : subs.joined(separator: " · "))
            i.toolTip = lastIndex.map { Self.shortTime($0.time) }
            i.submenu = pass
        }
        for n in ix.notes { add(n, #selector(reindex), dot: .systemYellow, sub: "Click to re-index") }
        if let e = ix.error { add("qmd status failed", dot: .systemRed, sub: e, enabled: false) }

        // Index
        section(embedModel.map { "Indexed by \($0)" } ?? "Index")
        let totals = [ix.docs.map { "\($0) docs" }, ix.vectors.map { "\($0) vectors" }, ix.size].compactMap { $0 }
        let counts = ix.collections.map { "\($0.name) \($0.files)" }
        let collections = NSMenu()   // a collection's folder in Finder, with its own count and update time; Option: remove it
        for c in ix.collections {
            let root = ix.roots[c.name]
            add(c.name, #selector(openPath(_:)), icon: "folder",
                sub: ["\(c.files) files", c.updated.map { "updated \($0)" }, c.pattern].compactMap { $0 }.joined(separator: " · "),
                enabled: root != nil, to: collections).representedObject = root.map { Probe.folder($0, pattern: c.pattern) }
            let r = add("Remove \(c.name)…", #selector(removeCollection(_:)), icon: "trash", sub: "Drop its documents from the index", to: collections)
            r.representedObject = c.name
            r.isAlternate = true
            r.keyEquivalentModifierMask = .option
        }
        if !ix.collections.isEmpty { collections.addItem(.separator()) }
        add("Add Folder…", #selector(addFolder), icon: "folder.badge.plus", to: collections)
        add("Contexts…", #selector(showContexts), icon: "text.bubble", sub: "What each folder holds, sent with its hits", to: collections)
        add(totals.isEmpty ? "No index" : totals.joined(separator: " · "), icon: "books.vertical",
            sub: counts.isEmpty ? nil : counts.joined(separator: " · ")).submenu = collections

        if !recent.isEmpty {
            section("Recent Changes")
            for c in recent {
                let i = add((c.path as NSString).lastPathComponent, #selector(openPath(_:)), icon: "doc.text",
                    sub: Self.ago(c.time),
                    enabled: FileManager.default.fileExists(atPath: c.path))
                i.representedObject = c.path
                i.toolTip = Self.shortTime(c.time, seconds: true)
                addReveal(i)
            }
        }

        // Settings submenu: search defaults and login; the actions live in the status rows' submenus.
        menu.addItem(.separator())
        let settings = NSMenu()
        add("Settings", icon: "gearshape").submenu = settings
        let defaultMenu = NSMenu()
        add("qmd's Default (\(ix.included.joined(separator: ", ")))", #selector(setDefaultCollection(_:)), to: defaultMenu)
            .state = defaultCollections == nil ? .on : .off
        defaultMenu.addItem(.separator())
        for c in ix.collections {
            let i = add(c.name, #selector(setDefaultCollection(_:)), to: defaultMenu)
            i.representedObject = c.name
            i.state = ix.searchDefault.contains(c.name) ? .on : .off
        }
        let d = ix.searchDefault
        add("Default Search: " + (d.isEmpty ? "none" : d.joined(separator: ", ")), icon: "magnifyingglass", to: settings).submenu = defaultMenu
        add("Rerank by Default", #selector(toggleRerankDefault), icon: "arrow.up.arrow.down", to: settings).state = rerankDefault ? .on : .off
        let scoreMenu = NSMenu()
        for s in minScores {
            let i = add(s == 0 ? "None" : "\(Int(s * 100))%", #selector(setMinScore(_:)), to: scoreMenu)
            i.representedObject = s
            i.state = s == minScore ? .on : .off
        }
        add("Minimum Score: " + (minScore == 0 ? "none" : "\(Int((minScore * 100).rounded()))%"), icon: "line.3.horizontal.decrease", to: settings).submenu = scoreMenu
        let keyMenu = NSMenu()
        for (code, mods) in hotKeys {
            let i = add(keyLabel(code, mods), #selector(setHotKey(_:)), to: keyMenu)
            i.representedObject = [code, mods]
            i.state = (code, mods) == hotKey ? .on : .off
        }
        add("Search Hotkey: \(hotKeyLabel)", icon: "keyboard", to: settings).submenu = keyMenu
        settings.addItem(.separator())
        let login = add("Launch at Login", #selector(toggleLogin), to: settings)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        add("Quit QMD Bar", #selector(NSApplication.terminate(_:)), key: "q", icon: "power").target = NSApp
    }

    static func duration(_ s: Double) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.allowedUnits = [.hour, .minute, .second]
        return f.string(from: s) ?? "\(Int(s)) s"
    }

    /// A measured time: tenths under a minute ("0.8s"), else minutes and seconds.
    static func secs(_ s: Double) -> String { s < 60 ? String(format: "%.1fs", s) : duration(s.rounded()) }

    /// Orphans as a share of the vectors: dead rows vector search still scans, and that can crowd out real hits.
    /// Under 5 % fine, under 20 % worth a clean-up, else red.
    static func orphanColor(_ orphans: Int, vectors: Int) -> NSColor {
        let share = Double(orphans) / Double(max(vectors, 1))
        return share < 0.05 ? .systemGreen : share < 0.2 ? .systemOrange : .systemRed
    }

    static func ago(_ d: Date) -> String {
        if Date().timeIntervalSince(d) < 60 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .short
        return f.localizedString(for: d, relativeTo: Date())
    }

    static func shortTime(_ d: Date, seconds: Bool = false) -> String {
        let f = DateFormatter()
        f.dateFormat = (Calendar.current.isDateInToday(d) ? "" : "EEE d MMM, ") + (seconds ? "HH:mm:ss" : "HH:mm")
        return f.string(from: d)
    }
}
