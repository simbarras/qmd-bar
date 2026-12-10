import AppKit

/// A row of the Contexts window: the global context (collection "*", as `qmd context list` shows it), a collection, a
/// folder of its indexed notes, or a file with a context of its own.
final class ContextNode: NSObject {
    let collection: String
    let rel: String                           // the path in the collection, without slashes; "" = the collection
    var isFile = false
    var context: String?                      // the context it has of its own
    var key: String?                          // that context's key in qmd's config, as written there ("/Notes" or "Notes")
    var inherited: [(from: String, text: String)] = []   // the other contexts qmd sends with its hits, general first (`stack`)
    var children: [ContextNode] = []
    var name: String { collection == "*" ? "All collections" : rel.isEmpty ? collection : (rel as NSString).lastPathComponent }
    var id: String { collection + "/" + rel }
    /// A folder qmd sends no context with: none of its own, none inherited (the global row is not a folder).
    var bare: Bool { !isFile && collection != "*" && context == nil && inherited.isEmpty }
    /// How many bare folders are below this node, itself left out (checked by `--selftest`).
    var gaps: Int { children.reduce(0) { $0 + ($1.bare ? 1 : 0) + $1.gaps } }

    init(_ collection: String, _ rel: String) {
        self.collection = collection
        self.rel = rel
    }

    /// The contexts qmd sends with a hit at `path` ("/"-led; a folder's ends in "/", for the files in it), as its
    /// getContextForFile stacks them: the global one (key nil), then each of the collection's whose key, "/"-led, starts
    /// the path, shortest first. A plain string prefix, as in qmd: "/Notes" also covers "/Notes2/" (checked by `--selftest`).
    static func stack(_ path: String, contexts: [String: String], global: String?) -> [(key: String?, text: String)] {
        let slashed = { (k: String) in k.hasPrefix("/") ? k : "/" + k }
        let own = contexts.filter { path.hasPrefix(slashed($0.key)) }
            .sorted { (slashed($0.key).count, $0.key) < (slashed($1.key).count, $1.key) }
        return (global.map { [(nil, $0)] } ?? []) + own.map { ($0.key, $0.value) }
    }

    /// A collection's tree: the folders holding its files, the files with a context, and any other path with a context
    /// (`contexts` keyed as qmd's config writes them, `Probe.contexts`); folders first, then by name as Finder sorts them;
    /// each node's `inherited` from `stack` and the `global` context (checked by `--selftest`).
    static func tree(_ collection: String, files: [String], contexts: [String: String], global: String?) -> ContextNode {
        let root = ContextNode(collection, "")
        var nodes = ["": root]
        func node(_ rel: String) -> ContextNode {
            if let n = nodes[rel] { return n }
            let n = ContextNode(collection, rel)
            nodes[rel] = n
            node((rel as NSString).deletingLastPathComponent).children.append(n)
            return n
        }
        for f in files { _ = node((f as NSString).deletingLastPathComponent) }
        let isFile = Set(files)
        for (key, text) in contexts {
            let n = node(key.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
            n.context = text
            n.key = key
            n.isFile = isFile.contains(n.rel)
        }
        for n in nodes.values {
            n.inherited = stack("/" + n.rel + (n.isFile || n.rel.isEmpty ? "" : "/"), contexts: contexts, global: global)
                .filter { $0.key == nil || $0.key != n.key }   // the global one (nil) is never a node's own
                .map { piece in
                    let rel = piece.key?.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    return (rel == nil ? "All collections" : rel!.isEmpty ? collection : rel!, piece.text)
                }
            n.children.sort { $0.isFile != $1.isFile ? !$0.isFile : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return root
    }
}

/// The Contexts… window (Index row): the global context (All collections), then each collection as a folder tree, with
/// the context each node has of its own, else, greyed (the placeholder, so an edit starts empty), what it inherits.
/// One window, reused; reloaded each time it is shown, when it becomes key, and while open when qmd's config changes (a
/// terminal `qmd context add`, a hand edit), never during an edit. Double-click a row or press Return to edit its context: Return or
/// leaving the field saves it (empty removes it), Escape cancels.
final class ContextsWindow: NSWindowController, NSWindowDelegate, NSOutlineViewDataSource, NSOutlineViewDelegate, NSTextFieldDelegate {
    let outline = Outline()
    var roots: [ContextNode] = []
    var collections: [String] = []            // what the last load asked for
    var loaded = Date.distantPast             // when the last load started
    var stream: FSEventStreamRef?             // qmd's config folder, while the window is open
    var configName = ""                       // the config file's name in that folder, symlinks resolved
    var pending: DispatchWorkItem?            // the debounced reload
    /// A Context cell is being edited (its field editor has the focus): a reload would end the edit.
    var editing: Bool { window?.firstResponder is NSTextView }

    init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 520),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "Contexts"
        w.isReleasedWhenClosed = false
        w.center()
        w.setFrameAutosaveName("Contexts")
        super.init(window: w)
        w.delegate = self
        for (id, title, width) in [("name", "Folder", 260.0), ("context", "Context", 420.0)] {
            let c = NSTableColumn(identifier: .init(id))
            c.title = title
            c.width = width
            outline.addTableColumn(c)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.usesAlternatingRowBackgroundColors = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(edit)
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        w.contentView = scroll
    }

    required init?(coder: NSCoder) { fatalError("not from a nib") }

    /// Bring the window forward (an LSUIElement app's window stays behind the front app otherwise) and load the trees.
    func show(_ collections: [String]) {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.subtitle = "Loading…"
        load(collections)
        watchConfig()
    }

    /// Watch the folder of qmd's config, not the file: qmd and editors may replace it (a new file), and a file watch
    /// would go stale. Any event on the file's name reloads, debounced.
    func watchConfig() {
        guard stream == nil else { return }
        let file = URL(fileURLWithPath: Probe.configFile).resolvingSymlinksInPath()   // a dotfiles symlink: watch the real one
        configName = file.lastPathComponent
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                       retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            let me = Unmanaged<ContextsWindow>.fromOpaque(info!).takeUnretainedValue()
            let changed = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String] ?? []
            if changed.contains(where: { ($0 as NSString).lastPathComponent == me.configName }) { me.changed() }
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, [file.deletingLastPathComponent().path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        else { return }
        FSEventStreamSetDispatchQueue(s, .main)
        FSEventStreamStart(s)
        stream = s
    }

    /// Reload 0.5 s after the last change (a burst of writes is one reload); while a cell is edited, wait for it to end.
    func changed() {
        pending?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.editing { self.changed() } else { self.load(self.collections) }
        }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    /// Back from another app (a terminal): reload, unless a load just started (showing the window makes it key).
    func windowDidBecomeKey(_ note: Notification) {
        if Date().timeIntervalSince(loaded) > 1 { changed() }
    }

    func windowWillClose(_ note: Notification) {
        pending?.cancel()
        if let s = stream { FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s); stream = nil }
    }

    /// Load the trees off the main thread, keeping the rows that were expanded and the selection (the collections, at first).
    func load(_ collections: [String]) {
        self.collections = collections
        loaded = Date()
        let rows = (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? ContextNode }
        let open = Set(rows.filter { outline.isItemExpanded($0) }.map(\.id))
        let selected = (outline.item(atRow: outline.selectedRow) as? ContextNode)?.id
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Probe.contextTrees(collections)
            DispatchQueue.main.async {
                guard !self.editing else { return self.changed() }   // an edit began meanwhile: load again once it ends
                self.roots = r.trees
                let gaps = r.trees.reduce(0) { $0 + ($1.bare ? 1 : 0) + $1.gaps }
                self.window?.subtitle = r.error ?? (collections.isEmpty ? "No collections"
                    : gaps == 0 ? "" : "\(gaps) folder\(gaps == 1 ? "" : "s") without context")
                self.outline.reloadData()
                func expand(_ n: ContextNode) {
                    guard open.isEmpty ? n.rel.isEmpty : open.contains(n.id) else { return }
                    self.outline.expandItem(n)
                    n.children.forEach(expand)
                }
                self.roots.forEach(expand)
                let row = (0..<self.outline.numberOfRows).first { (self.outline.item(atRow: $0) as? ContextNode)?.id == selected }
                if let row { self.outline.selectRowIndexes([row], byExtendingSelection: false) }
            }
        }
    }

    /// Double-click or Return: edit the clicked (else selected) row's context.
    @objc func edit() {
        let row = outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow
        guard row >= 0 else { return }
        outline.editColumn(1, row: row, with: nil, select: true)
    }

    /// Escape puts the old text back, so ending the edit changes nothing.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard sel == #selector(NSResponder.cancelOperation(_:)), let n = outline.item(atRow: outline.row(for: control)) as? ContextNode
        else { return false }
        control.abortEditing()
        control.stringValue = n.context ?? ""
        window?.makeFirstResponder(outline)
        return true
    }

    /// The edit ends (Return, Tab or a click elsewhere): save a changed context with qmd off the main thread, then reload;
    /// on failure qmd's error goes in the subtitle and the row shows its old text again.
    func controlTextDidEndEditing(_ note: Notification) {
        guard let field = note.object as? NSTextField, let n = outline.item(atRow: outline.row(for: field)) as? ContextNode else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != (n.context ?? "") else { field.stringValue = n.context ?? ""; return }
        window?.subtitle = "Saving…"
        let collections = roots.map(\.collection).filter { $0 != "*" }
        DispatchQueue.global(qos: .userInitiated).async {
            let error = Probe.setContext(n.collection, key: n.key ?? n.rel, to: text)
            DispatchQueue.main.async {
                if let error {
                    self.window?.subtitle = error
                    let row = self.outline.row(forItem: n)
                    if row >= 0 { self.outline.reloadData(forRowIndexes: [row], columnIndexes: [1]) }
                } else {
                    self.load(collections)
                }
            }
        }
    }

    /// Expanding or collapsing a row changes the bare folders its Folder cell says it hides.
    func outlineViewItemDidExpand(_ note: Notification) { reloadName(note.userInfo?["NSObject"]) }
    func outlineViewItemDidCollapse(_ note: Notification) { reloadName(note.userInfo?["NSObject"]) }
    func reloadName(_ item: Any?) {
        let row = outline.row(forItem: item)
        if row >= 0 { outline.reloadData(forRowIndexes: [row], columnIndexes: [0]) }
    }

    func outlineView(_ ov: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? ContextNode)?.children.count ?? roots.count
    }

    func outlineView(_ ov: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? ContextNode)?.children[index] ?? roots[index]
    }

    func outlineView(_ ov: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? ContextNode)?.children.isEmpty ?? true)
    }

    func outlineView(_ ov: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let n = item as? ContextNode, let column else { return nil }
        let cell = ov.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView ?? Self.cell(column.identifier)
        if column.identifier.rawValue == "name" {
            let hidden = ov.isItemExpanded(n) ? 0 : n.gaps   // a collapsed row names the bare folders it hides
            cell.textField?.stringValue = n.name + (hidden == 0 ? "" : " (\(hidden) without context)")
            cell.imageView?.image = NSImage(systemSymbolName: n.collection == "*" ? "globe" : n.rel.isEmpty ? "books.vertical" : n.isFile ? "doc.text"
                                            : n.bare ? "folder.badge.questionmark" : "folder", accessibilityDescription: n.bare ? "No context" : nil)
            cell.imageView?.contentTintColor = n.bare || hidden > 0 ? .systemOrange : nil
        } else {
            cell.textField?.stringValue = n.context ?? ""
            cell.textField?.placeholderString = n.bare ? "No context" : n.inherited.isEmpty ? nil : n.inherited.map(\.text).joined(separator: " · ")
            cell.textField?.isEditable = true
            cell.textField?.delegate = self
            let stack = n.inherited + (n.context.map { [(n.rel.isEmpty ? n.name : n.rel, $0)] } ?? [])
            cell.toolTip = stack.isEmpty ? nil : stack.map { "\($0.from): \($0.text)" }.joined(separator: "\n")
        }
        return cell
    }

    /// A cell: an icon (the Folder column) and one truncated line of text.
    static func cell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let c = NSTableCellView()
        c.identifier = id
        let t = NSTextField(labelWithString: "")
        t.lineBreakMode = .byTruncatingTail
        t.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(t)
        c.textField = t
        var lead = c.leadingAnchor
        if id.rawValue == "name" {
            let i = NSImageView()
            i.translatesAutoresizingMaskIntoConstraints = false
            c.addSubview(i)
            c.imageView = i
            NSLayoutConstraint.activate([i.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
                                         i.centerYAnchor.constraint(equalTo: c.centerYAnchor),
                                         i.widthAnchor.constraint(equalToConstant: 16)])
            lead = i.trailingAnchor
        }
        NSLayoutConstraint.activate([t.leadingAnchor.constraint(equalTo: lead, constant: 4),
                                     t.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -2),
                                     t.centerYAnchor.constraint(equalTo: c.centerYAnchor)])
        return c
    }
}

/// Return on a row edits its context (an outline view only types to select).
final class Outline: NSOutlineView {
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { sendAction(doubleAction, to: target) } else { super.keyDown(with: event) }
    }
}
