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

    /// Rebuild the open menu, unless a submenu is open: removing its item would close it under the cursor.
    func rebuildIfOpen() {
        if menuOpen && menu.highlightedItem?.submenu == nil { build() }
    }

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
        for i in menu.items where i !== searchItem { menu.removeItem(i) }   // the field keeps focus and text
        let s = snap
        let ix = s.index

        // Search, as Claude searches through qmd's MCP server; a result opens in the default app for .md.
        if searchItem.view == nil {
            field.target = self
            field.action = #selector(search(_:))
            field.frame = NSRect(x: 14, y: 4, width: 292, height: 22)
            field.autoresizingMask = .width
            boxes.frame = NSRect(x: 14, y: 30, width: 292, height: 20)   // shortcut: one row, many collections overflow it
            boxes.autoresizingMask = .width
            let v = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 54))
            v.autoresizingMask = .width
            v.addSubview(boxes)
            v.addSubview(field)
            searchItem.view = v
        }
        // Checkboxes, not menu items: clicking a menu item would close the menu. Rebuilt only when collections change.
        let names = ix.collections.map(\.name)
        if boxes.arrangedSubviews.compactMap({ ($0 as? NSButton)?.title }) != names {
            boxes.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for n in names { boxes.addArrangedSubview(NSButton(checkboxWithTitle: n, target: self, action: #selector(tick(_:)))) }
        }
        let on = searchIn
        for case let b as NSButton in boxes.arrangedSubviews { b.state = on.contains(b.title) ? .on : .off }
        field.placeholderString = on.isEmpty ? "Search notes" : "Search " + on.joined(separator: ", ")
        if searchItem.menu == nil { menu.addItem(searchItem) }
        if searching { add("Searching…", enabled: false) }
        if let e = searchError { add(e, dot: .systemRed) }
        if !query.isEmpty && !searching && searchError == nil && hits.isEmpty { add("No results", enabled: false) }
        for h in hits {
            let loc = (h.file.replacingOccurrences(of: "qmd://", with: "")).removingPercentEncoding ?? h.file
            let file = ((loc as NSString).lastPathComponent as NSString).deletingPathExtension
            let name = h.heading.map { $0 == file ? file : "\(file) · \($0)" } ?? file   // an H1 repeating the name adds nothing
            let i = add(name, #selector(openPath(_:)), enabled: h.path.map { FileManager.default.fileExists(atPath: $0) } ?? false)
            i.representedObject = h.path
            i.toolTip = h.snippet
            let t = NSMutableAttributedString(string: name, attributes: [.font: NSFont.menuFont(ofSize: 0)])
            // The folder inside its collection ("Notes/Concepts"), or the collection's name for a file at its root.
            let parts = loc.split(separator: "/", maxSplits: 1).map(String.init)
            let dir = parts.count == 2 ? (parts[1] as NSString).deletingLastPathComponent : ""
            t.append(NSAttributedString(string: "\n" + (dir.isEmpty ? parts[0] : dir), attributes: [.font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                                                                         .foregroundColor: NSColor.secondaryLabelColor]))
            i.attributedTitle = t
        }
        menu.addItem(.separator())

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
        let server: (title: String, color: NSColor) =
            s.portOpen ? ("Server: up on http://localhost:\(port)/mcp", .systemGreen)
            : !serverEnabled ? ("Server: stopped", .systemRed)
            : serverError.map { ("Server: down · \($0)", .systemRed) } ?? ("Server: starting…", .systemOrange)
        add(server.title, dot: server.color)

        let watcher: (title: String, color: NSColor) =
            indexing ? ("Auto re-index: \(progressText)", .systemBlue)
            : !autoIndex ? ("Auto re-index: paused", .systemOrange)
            : watched.isEmpty ? ("Auto re-index: no collection to watch", .systemOrange)
            : ("Auto re-index: watching \(watched.count) folder\(watched.count == 1 ? "" : "s")", .systemGreen)
        add(watcher.title, dot: watcher.color)
        for p in watched {
            add((p as NSString).lastPathComponent, #selector(openPath(_:)), indent: 1).representedObject = p
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            add("Low Power Mode: embedding waits until it ends", dot: .systemOrange)
        }

        if autoIndex, !indexing {
            add(pendingAt.map { "Change detected · re-index in \(Self.duration(max(0, $0.timeIntervalSinceNow.rounded())))" }
                ?? "No change detected", indent: 0)
        }

        // A change seen by the watcher is newer than qmd's "Updated:", which only moves after a pass.
        if !recent.isEmpty {
            add("Recent changes:")
            for c in recent {
                add("\((c.path as NSString).lastPathComponent) · \(Self.shortTime(c.time, seconds: true))", #selector(openPath(_:)),
                    enabled: FileManager.default.fileExists(atPath: c.path), indent: 1).representedObject = c.path
            }
        } else if let u = ix.updated {
            add("Index updated \(u)", indent: 0)
        }
        if let last = lastIndex {
            let ok = last.exit == 0
            add("Last index: \(Self.shortTime(last.time))" + (ok ? "" : " · failed (exit \(last.exit))"),
                dot: ok ? nil : .systemRed, indent: 0)
        }
        if !ix.collections.isEmpty {
            add(ix.collections.map { "\($0.name) \($0.files)" }.joined(separator: " · "), indent: 0)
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
        add("Default Search: " + (d.isEmpty ? "none" : d.joined(separator: ", ")), to: settings).submenu = defaultMenu
        settings.addItem(.separator())
        let login = add("Launch at Login", #selector(toggleLogin), to: settings)
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        add("Quit QMD Bar", #selector(NSApplication.terminate(_:)), key: "q", to: settings).target = NSApp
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
