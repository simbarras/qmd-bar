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
        item.button?.contentTintColor = [.indexing: NSColor.systemBlue, .warning: .systemOrange, .down: .systemRed][health]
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

    /// Rebuild the open menu, unless a submenu is open: removing its item would close it under the cursor.
    func rebuildIfOpen() {
        if menuOpen && menu.highlightedItem?.submenu == nil { build() }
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
        // Status as a coloured dot in the title: text, because macOS 27 menus draw no item images.
        if let color {
            let t = NSMutableAttributedString(string: "●  ", attributes: [.foregroundColor: color, .font: NSFont.menuFont(ofSize: 10), .baselineOffset: 1])
            t.append(NSAttributedString(string: title, attributes: [.font: NSFont.menuFont(ofSize: 0)]))
            i.attributedTitle = t
        }
        (m ?? menu).addItem(i)
        return i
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
            field.frame = NSRect(x: 14, y: 4, width: 292, height: 22)
            field.autoresizingMask = .width
            pills.trackingMode = .selectAny
            pills.controlSize = .small
            pills.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            pills.target = self
            pills.action = #selector(tick(_:))
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 56))
            v.autoresizingMask = .width
            v.addSubview(pills)
            v.addSubview(field)
            searchItem.view = v
        }
        // A control, not menu items: clicking a menu item would close the menu. Rebuilt only when collections change.
        let names = ix.collections.map(\.name)
        if (0..<pills.segmentCount).compactMap(pills.label) != names {
            pills.segmentCount = names.count
            for (k, n) in names.enumerated() { pills.setLabel(n, forSegment: k) }
            pills.sizeToFit()
            pills.setFrameOrigin(NSPoint(x: 14, y: 31))   // shortcut: one row, many collections overflow it
        }
        let on = searchIn
        for (k, n) in names.enumerated() { pills.setSelected(on.contains(n), forSegment: k) }
        field.placeholderString = on.isEmpty ? "Search notes" : "Search " + on.joined(separator: ", ")
        if searchItem.menu == nil { menu.addItem(searchItem) }
        if searching { add("Searching…", icon: "ellipsis.circle", enabled: false) }
        if let e = searchError { add(e, dot: .systemRed) }
        if !query.isEmpty && !searching && searchError == nil && hits.isEmpty { add("No results", icon: "questionmark.circle", enabled: false) }
        if !hits.isEmpty { section("Results") }
        for h in hits {
            let loc = (h.file.replacingOccurrences(of: "qmd://", with: "")).removingPercentEncoding ?? h.file
            let file = ((loc as NSString).lastPathComponent as NSString).deletingPathExtension
            let name = h.heading.map { $0 == file ? file : "\(file) · \($0)" } ?? file   // an H1 repeating the name adds nothing
            // The folder inside its collection ("Notes/Concepts"), or the collection's name for a file at its root.
            let parts = loc.split(separator: "/", maxSplits: 1).map(String.init)
            let dir = parts.count == 2 ? (parts[1] as NSString).deletingLastPathComponent : ""
            let i = add(name, #selector(openPath(_:)), icon: "doc.text", sub: dir.isEmpty ? parts[0] : dir,
                        enabled: h.path.map { FileManager.default.fileExists(atPath: $0) } ?? false)
            i.representedObject = h.path
            i.toolTip = h.snippet
        }

        // Status
        section("Status")
        if s.portOpen {
            add("Server running", dot: .systemGreen, sub: "http://localhost:\(port)/mcp")
        } else if !serverEnabled {
            add("Server stopped", dot: .systemRed)
        } else if let e = serverError {
            add("Server down", dot: .systemRed, sub: e)
        } else {
            add("Server starting…", dot: .systemOrange)
        }

        let pending = pendingAt.map { "Change detected · re-index in \(Self.duration(max(0, $0.timeIntervalSinceNow.rounded())))" }
        if indexing {
            add("Indexing", dot: .systemBlue, sub: progressText)
        } else if !autoIndex {
            add("Auto re-index paused", dot: .systemOrange)
        } else if watched.isEmpty {
            add("No collection to watch", dot: .systemOrange)
        } else {
            add("Watching \(watched.count) folder\(watched.count == 1 ? "" : "s")", dot: .systemGreen,
                sub: pending ?? "No change detected")
        }
        for p in watched {
            add((p as NSString).lastPathComponent, #selector(openPath(_:)), icon: "folder", indent: 1).representedObject = p
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            add("Low Power Mode", dot: .systemOrange, sub: "Embedding waits until it ends")
        }
        if let last = lastIndex {
            if last.exit == 0 {
                add("Last index \(Self.shortTime(last.time))", dot: .systemGreen)
            } else {
                add("Last index failed", dot: .systemRed,
                    sub: "\(Self.shortTime(last.time)) · exit \(last.exit)")
            }
        }
        for n in ix.notes { add(n, dot: .systemYellow) }
        let orphans = "\(ix.orphans) orphan\(ix.orphans == 1 ? "" : "s") in the index"
        if ix.orphans > 0 {
            add(orphans, #selector(cleanUp), dot: .systemYellow,
                sub: indexing ? "Clean up after this pass" : "Click to re-index and clean up")
        } else if ix.error == nil {   // a failed status knows no count
            add(orphans, dot: .systemGreen)
        }
        if let e = ix.error { add("qmd status failed", dot: .systemRed, sub: e) }

        // Index
        section("Index")
        let totals = [ix.docs.map { "\($0) docs" }, ix.vectors.map { "\($0) vectors" }, ix.size].compactMap { $0 }
        add(totals.isEmpty ? "No index" : totals.joined(separator: " · "), icon: "books.vertical",
            sub: ix.collections.isEmpty ? nil : ix.collections.map { "\($0.name) \($0.files)" }.joined(separator: " · "))
        // A change seen by the watcher is newer than qmd's "Updated:", which only moves after a pass.
        if recent.isEmpty, let u = ix.updated { add("Updated \(u)", icon: "calendar") }

        if !recent.isEmpty {
            section("Recent Changes")
            for c in recent {
                add((c.path as NSString).lastPathComponent, #selector(openPath(_:)), icon: "doc.text",
                    sub: Self.shortTime(c.time, seconds: true),
                    enabled: FileManager.default.fileExists(atPath: c.path)).representedObject = c.path
            }
        }

        // Actions and Settings submenus; the status above stays in the top-level menu.
        menu.addItem(.separator())
        let actions = NSMenu()
        add("Actions", icon: "bolt").submenu = actions
        add(indexing ? "Indexing…" : "Re-index Now", #selector(reindex), key: "r", icon: "arrow.clockwise", enabled: !indexing, to: actions)
        add("Restart Server", #selector(restartServer), icon: "arrow.counterclockwise", to: actions)
        add("Restart All", #selector(restartAll), icon: "arrow.triangle.2.circlepath", to: actions)
        add(autoIndex ? "Pause Auto Re-index" : "Resume Auto Re-index", #selector(toggleAutoIndex), icon: autoIndex ? "pause.circle" : "play.circle", to: actions)
        add(serverEnabled ? "Stop Server" : "Start Server", #selector(toggleServer), icon: serverEnabled ? "stop.circle" : "play.circle", to: actions)
        let delayMenu = NSMenu()
        for d in delays {
            let i = add(Self.duration(d), #selector(setDelay(_:)), to: delayMenu)
            i.representedObject = d
            i.state = d == settle ? .on : .off
        }
        add("Re-index Delay: \(Self.duration(settle))", icon: "timer", to: actions).submenu = delayMenu

        let settings = NSMenu()
        add("Settings", icon: "gearshape").submenu = settings
        add("Open Index Log", #selector(openIndexLog), icon: "doc.plaintext", to: settings)
        add("Open Server Log", #selector(openServerLog), icon: "terminal", to: settings)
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
        settings.addItem(.separator())
        let login = add("Launch at Login", #selector(toggleLogin), to: settings)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        add("Quit QMD Bar", #selector(NSApplication.terminate(_:)), key: "q", icon: "power", to: settings).target = NSApp
    }

    static func duration(_ s: Double) -> String {
        let f = DateComponentsFormatter()
        f.unitsStyle = .short
        f.allowedUnits = [.hour, .minute, .second]
        return f.string(from: s) ?? "\(Int(s)) s"
    }

    static func shortTime(_ d: Date, seconds: Bool = false) -> String {
        let f = DateFormatter()
        f.dateFormat = (Calendar.current.isDateInToday(d) ? "" : "EEE d MMM, ") + (seconds ? "HH:mm:ss" : "HH:mm")
        return f.string(from: d)
    }
}
