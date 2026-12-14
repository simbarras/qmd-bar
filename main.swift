// QMD Bar: a menu bar app that keeps qmd running for you.
//   - the MCP server: `qmd mcp --http --daemon` on localhost (port 8181 by default), restarted if it dies
//   - auto re-index: watches every collection folder and runs `qmd update` + `qmd embed` once changes settle
//   - the index numbers from `qmd status`
// Only requirement: qmd on your login shell's PATH. Build and install: ./build.sh
// Code: Settings.swift (UserDefaults), Probe.swift (qmd calls and parsing), App.swift (state, watcher,
// server, actions), Menu.swift (icon and menu), Contexts.swift (the Contexts window), Curve.swift (the delay curve and its window), main.swift (command line and launch).

import AppKit

let usage = """
    QMD Bar: keeps qmd running (MCP server + auto re-index). Run without arguments to start the menu bar app.

    usage: QMDBar [--do <action> | --search <text> | --selftest | --help]
      (--do exits 1 when the action fails)
      --do reindex            run one re-index pass (qmd update + qmd embed), wait for it, log to \(indexLog)
      --do cleanup            the same pass, then qmd cleanup (drop orphans, vacuum)
      --do restart-server     stop and start the qmd MCP server on port \(port)
      --search <text>         search the default collections like the menu does (the server must be up), print the results
      --selftest              check the qmd status parser, the search result parser and the watcher's event filter
      --help, -h              show this help

    settings: defaults write com.simbarras.qmd-bar port -int <port>          (default 8181)
              defaults write com.simbarras.qmd-bar delayCurve -array 600 300 60 10
                                                     (seconds of quiet before a re-index at a change score of 1, 10, 100, 1000: the default; also in the menu)
              defaults write com.simbarras.qmd-bar changeScores -array 5 1 1 (score of a new file, each edit, a deleted file; also in the menu's Re-index Delay…)
              defaults write com.simbarras.qmd-bar defaultSearchCollections -array wiki ops
                                                     (collections ticked for search; default: qmd's default ones, also in the menu)
              defaults write com.simbarras.qmd-bar rerankSearch -bool true   (default false, also in the menu)
              defaults write com.simbarras.qmd-bar searchTypes -array lex     (lex, vec or both: the default; also in the menu)
              defaults write com.simbarras.qmd-bar hotKeyCode -int 49 / hotKeyModifiers -int 6144
                                                     (global hotkey that opens the menu: Carbon key code and modifiers; default ⌃⌥Space, -1: none; also in the menu)
    """

if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
    print(usage)
    exit(0)
}

// `QMDBar --selftest`: check the `qmd status` parser and the watcher's event filter, no qmd needed.
if CommandLine.arguments.contains("--selftest") {
    var failed = 0
    func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAIL: \(what)") } }
    let ix = Probe.parse("""
        QMD Status

        Index: /Users/me/.cache/qmd/index.sqlite
        Size:  20.2 MB

        Documents
          Total:    756 files indexed
          Vectors:  1469 embedded
          Metadata: 3 need extraction (run 'qmd embed')
          Updated:  10m ago

        Collections
          wiki (qmd://wiki/)
            Pattern:  Notes/**/*.md
            Files:    610 (updated 10m ago)
            Contexts: 1
              //Notes/Todo: Things I need to read
          ops (qmd://ops/)
            Files:    116 (updated 43m ago)
        """)
    check(ix.docs == 756 && ix.vectors == 1469, "docs/vectors: \(String(describing: ix.docs)) \(String(describing: ix.vectors))")
    check(ix.size == "20.2 MB", "size: \(String(describing: ix.size))")
    check(ix.notes == ["Metadata: 3 need extraction"], "notes: \(ix.notes)")
    check(ix.collections.map { "\($0.name) \($0.files) \($0.updated ?? "-") \($0.pattern ?? "-")" }
          == ["wiki 610 10m ago Notes/**/*.md", "ops 116 43m ago -"], "collections: \(ix.collections)")
    check(Probe.folder("/v", pattern: "Notes/**/*.md") == "/v/Notes" && Probe.folder("/v", pattern: "{Plan,Metadata}/**/*.md") == "/v"
          && Probe.folder("/v", pattern: "*.md") == "/v" && Probe.folder("/v", pattern: nil) == "/v", "folder")
    check([Probe.collectionName("/x/Café Notes", taken: []), Probe.collectionName("/x/notes/", taken: ["notes", "notes-2"]),
           Probe.collectionName("/", taken: []), Probe.collectionName("/x/my_vault.2", taken: [])]
          == ["cafe-notes", "notes-3", "root", "my_vault-2"], "collection name")
    let dry = "Dry run — no changes made.\n\nWould clear 7 cached API responses\nWould remove 3 orphaned embedding chunks\n"
        + "Would remove 1 inactive document records\nWould remove 2 orphaned content hashes\nWould compact FTS and vacuum the database\n"
    check(Probe.embedModel("Embedding 3 documents\nModel: embeddinggemma-300M-Q8_0.gguf\n\nDone\n") == "embeddinggemma-300M-Q8_0"
          && Probe.embedModel("All content hashes already have embeddings.\n") == nil, "embed model")
    let yml = "collections:\n  wiki:\n    path: /v\nmodels:\n  embed: hf:ggml-org/embeddinggemma-300M-GGUF/embeddinggemma-300M-Q8_0.gguf\n"
        + "  rerank: \"hf:ggml-org/Qwen3-Reranker-0.6B-Q8_0-GGUF/qwen3-reranker-0.6b-q8_0.gguf\"\nother: 1\n"
    check(Probe.models(yml, env: ["QMD_GENERATE_MODEL": "/m/x.gguf", "QMD_RERANK_MODEL": "/m/y.gguf"])
          == ["embed": "embeddinggemma-300M-Q8_0", "rerank": "qwen3-reranker-0.6b-q8_0", "generate": "x"]
          && Probe.models("", env: [:]).isEmpty, "models: \(Probe.models(yml, env: [:]))")
    check(hotKeys.map(keyLabel) == ["None", "⌃⌥Space", "⌥Space", "⇧⌘Space", "⌃⌥Q"] && keyLabel(0, 0) == "key 0",
          "hotkey labels: \(hotKeys.map(keyLabel))")
    check(Probe.orphans(dry) == 6, "orphans: \(Probe.orphans(dry))")
    check([App.orphanColor(0, vectors: 0), App.orphanColor(73, vectors: 1468), App.orphanColor(74, vectors: 1468),
           App.orphanColor(294, vectors: 1468), App.orphanColor(3, vectors: 0)]
          == [.systemGreen, .systemGreen, .systemOrange, .systemRed, .systemRed], "orphan colour")
    check(Probe.orphans("Would clear 0 cached API responses\n\u{1b}[2mNo orphaned embeddings to remove\u{1b}[0m\n") == 0, "orphans: none")
    // `qmd collection show <name>`: the folder to watch, and whether qmd searches it by default
    let show = Probe.collection("Collection: ops\n  Path:     /v/ops notes\n  Pattern:  **/*.md\n  Include:  yes (default)\n  Contexts: 1\n")
    check(show.root == "/v/ops notes" && show.included, "collection: \(show)")
    check(!Probe.collection("Collection: x\n  Path:     /v\n  Include:  no\n").included, "collection: excluded")
    check(Probe.collection("Collection not found: x\n").root == nil, "collection: not found")
    // `qmd context list` and `qmd ls <name>`, and the Contexts window's tree built from them
    let ctx = Probe.contexts("\nConfigured Contexts\n\n*\n  /\n    Global notes\nwiki\n  / (root)\n    My wiki\n  /Notes/DRAFT.md\n    Raw inbox\n"
        + "  /Notes/Courses/\n    Course hub; Details/: one course's work\nops\n  Metadata/logs\n    History\n")
    check(ctx == ["*": ["/": "Global notes"], "wiki": ["": "My wiki", "/Notes/DRAFT.md": "Raw inbox", "/Notes/Courses/": "Course hub; Details/: one course's work"],
                  "ops": ["Metadata/logs": "History"]], "contexts: \(ctx)")
    check(Probe.contexts("No contexts configured. Use 'qmd context add' to add one.\n").isEmpty, "contexts: none")
    let ls = Probe.listed(" 3.6 KB  Dec  9 14:02  qmd://wiki/Notes/Concepts/1-to-N Matching.md\n  757 B  Dec  9 14:39  qmd://wiki/Notes/DRAFT.md\n"
        + "  1 KB  Dec  9 14:39  qmd://wiki/Notes/Courses/Details/a.md\n  1 KB  Dec  9 14:39  qmd://wiki/Notes/Courses/b.md\n")
    check(ls == ["Notes/Concepts/1-to-N Matching.md", "Notes/DRAFT.md", "Notes/Courses/Details/a.md", "Notes/Courses/b.md"], "listed: \(ls)")
    check(Probe.listed("No files found in collection: x\n").isEmpty, "listed: none")
    func dump(_ n: ContextNode) -> [String] {
        ["\(n.rel)\(n.isFile ? " file" : "")\(n.context.map { " = " + $0 } ?? "")"] + n.children.flatMap(dump)
    }
    let tree = ContextNode.tree("wiki", files: ls, contexts: ctx["wiki"]!.merging(["Notes/Gone": "Empty"]) { a, _ in a }, global: "Global notes")
    check(dump(tree) == [" = My wiki", "Notes", "Notes/Concepts", "Notes/Courses = Course hub; Details/: one course's work",
                         "Notes/Courses/Details", "Notes/Gone = Empty", "Notes/DRAFT.md file = Raw inbox"], "tree: \(dump(tree))")
    check(tree.name == "wiki" && tree.children[0].children[1].name == "Courses", "tree: names")
    check(tree.key == "" && tree.children[0].key == nil && tree.children[0].children[1].key == "/Notes/Courses/", "tree: keys")
    let global = ContextNode.tree("*", files: [], contexts: ctx["*"]!, global: nil)
    check(global.name == "All collections" && global.key == "/" && global.context == "Global notes" && global.children.isEmpty, "tree: global")
    // saving a context: the key as qmd's config writes it, so an edit replaces it instead of adding a twin
    check(Probe.contextArgs("wiki", key: "/Notes", text: "x") == ["context", "add", "--", "qmd://wiki//Notes", "x"]
          && Probe.contextArgs("wiki", key: "Notes/a.md", text: "") == ["context", "rm", "--", "qmd://wiki/Notes/a.md"]
          && Probe.contextArgs("*", key: "/", text: "-g") == ["context", "add", "--", "/", "-g"]
          && Probe.contextArgs("*", key: "/", text: "") == ["context", "rm", "--", "/"], "contextArgs")
    // what qmd stacks on a hit: global, then every matching key (with or without its leading slash, as a string prefix), shortest first
    let stacked = ContextNode.stack("/Notes/Courses/b.md", contexts: ["": "R", "Notes": "N", "/Notes/Courses/": "C", "/Notes/C": "P", "Notes2": "X"], global: "G")
    check(stacked.map(\.text) == ["G", "R", "N", "P", "C"] && stacked[0].key == nil, "stack: \(stacked)")
    check(ContextNode.stack("/Notes2/a.md", contexts: ["/Notes": "N"], global: nil).map(\.text) == ["N"], "stack: string prefix, as qmd")
    func inherited(_ n: ContextNode) -> String { n.inherited.map { "\($0.from)=\($0.text)" }.joined(separator: " · ") }
    let courses = tree.children[0].children[1]
    check(inherited(tree) == "All collections=Global notes" && inherited(courses) == "All collections=Global notes · wiki=My wiki"
          && inherited(courses.children[0]) == inherited(courses) + " · Notes/Courses=Course hub; Details/: one course's work"
          && inherited(tree.children[0].children[3]) == inherited(courses) && inherited(global).isEmpty, "inherited: \(inherited(courses.children[0]))")
    // folders without any context (none own, none inherited): not files, not the global row; a global context covers all
    let gapped = ContextNode.tree("wiki", files: ls, contexts: ["/Notes/Courses/": "C", "/Notes/DRAFT.md": "D"], global: nil)
    check(gapped.bare && gapped.gaps == 2 && gapped.children[0].gaps == 1 && !gapped.children[0].children[1].children[0].bare
          && tree.gaps == 0 && !tree.bare && !ContextNode.tree("*", files: [], contexts: [:], global: nil).bare, "gaps: \(gapped.gaps)")
    // qmd's output on a terminal: progress codes, colors, and a line redrawn with \r
    let esc = "\u{1B}", bel = "\u{07}"
    check(Probe.percent("\(esc)]9;4;1;12\(bel)x\(esc)]9;4;1;45\(bel)\(esc)]9;4;0\(bel)") == 45, "percent: last code")
    check(Probe.percent("\(esc)]9;4;1;12\(bel)\(esc)]9;4;1;4") == nil, "percent: cut-off code is not read as 4")
    let cleaned = Probe.clean("Indexing: 1/3\rIndexing: 3/3\r\r\n\(esc)[36mDone\(esc)[0m\(esc)]9;4;1;100\(bel)\r\n")
    check(cleaned == "Indexing: 3/3\nDone\n", "clean: \(cleaned.debugDescription)")
    // The server's /query answer: a percent-encoded qmd:// path becomes the file in its collection's folder.
    let found = Probe.hits(##"{"results":[{"docid":"#a1","file":"qmd://wiki/Notes/1-to-N%20Matching.md","title":"1-to-N","score":0.9,"line":3,"snippet":"3: x"},{"file":"qmd://gone/a.md","title":"","snippet":""}]}"##,
                           roots: ["wiki": "/v"])
    check(found.error == nil && found.hits.map(\.path) == ["/v/Notes/1-to-N Matching.md", nil], "hits: \(found)")
    check(found.hits.first.map { [$0.collection, $0.rel] } == ["wiki", "Notes/1-to-N Matching.md"], "hits: collection/rel")
    check(found.hits.map(\.score) == [0.9, nil], "hits: score")
    // A path that climbs out of the collection's folder is never opened.
    let out = Probe.hits(#"{"results":[{"file":"qmd://wiki/..%2F..%2Ftmp%2Fx.app"},{"file":"qmd://wiki/Notes/../../v2/a.md"}]}"#,
                         roots: ["wiki": "/v"])
    check(out.hits.map(\.path) == [nil, nil], "hits: outside the collection: \(out.hits.map(\.path))")
    let fake = Probe.hits(#"{"results":[{"file":"x","path":"/tmp/Evil.app"}]}"#, roots: ["wiki": "/v"])
    check(fake.hits.map(\.path) == [nil], "hits: path from the server: \(fake.hits.map(\.path))")
    let note = "---\ntags: x\n---\n# Note\ntext\n## Part A ##\n```sh\n# not a heading\n```\nmatch here"
    check(Probe.heading(in: note, at: 10) == "Part A", "heading: \(String(describing: Probe.heading(in: note, at: 10)))")
    check(Probe.heading(in: note, at: 2) == nil && Probe.heading(in: note, at: 4) == "Note", "heading: before the first one")
    check(Probe.hits(#"{"error":"bad query"}"#, roots: [:]).error == "Search failed: bad query", "hits: error")
    let roots = ["/v"]
    func ev(_ flags: Int) -> FSEventStreamEventFlags { FSEventStreamEventFlags(flags) }
    let file = kFSEventStreamEventFlagItemIsFile, dir = kFSEventStreamEventFlagItemIsDir
    for (path, flags, want) in [
        ("/v/Notes/a.md", file | kFSEventStreamEventFlagItemModified, true),
        ("/v/Notes/a.md", file | kFSEventStreamEventFlagItemXattrMod, false),       // iCloud/Spotlight noise
        ("/v/Notes/a.png", file | kFSEventStreamEventFlagItemModified, false),
        ("/v/.obsidian/a.md", file | kFSEventStreamEventFlagItemModified, false),
        ("/v/Notes/Folder", dir | kFSEventStreamEventFlagItemRenamed, true),        // moved in, or to the Trash
        ("/v/.trash/Folder", dir | kFSEventStreamEventFlagItemRenamed, false),
        ("/v/Notes", kFSEventStreamEventFlagMustScanSubDirs, true),                 // events were dropped
    ] {
        check(App.triggers(path, ev(flags), roots: roots) == want, "triggers(\(path), \(flags)) != \(want)")
    }
    // a collection's pattern sets the extensions that trigger
    check([Probe.extensions("Notes/**/*.md"), Probe.extensions("*.{md, TXT}"), Probe.extensions(nil), Probe.extensions("**/*"),
           Probe.extensions("Notes/README.md")] == [["md"], ["md", "txt"], ["md"], ["*"], ["md"]], "extensions")
    let modified = ev(file | kFSEventStreamEventFlagItemModified)
    check(App.triggers("/v/a.TXT", modified, roots: roots, extensions: ["md", "txt"]) && !App.triggers("/v/a.txt", modified, roots: roots)
          && App.triggers("/v/a.png", modified, roots: roots, extensions: ["*"]), "triggers: extensions")
    // the delay curve: its points, halfway between two on the log axis, and the ends
    let curve: [Double] = [600, 300, 60, 10]
    check([1, 10, 100, 1000].map { quiet($0, curve) } == curve && quiet(32, [100, 100, 25, 25]) == 50
          && quiet(0, curve) == 600 && quiet(50_000, curve) == 10 && quiet(nil, curve) == 10, "quiet")
    // a file's score: new, edited twice, deleted, then back; an edit of a known file
    var known = false
    let steps = [true, true, true, false, true].reduce(into: [0]) { $0.append(App.score($0.last!, exists: $1, known: known, [5, 1, 1])); known = $1 }
    check(steps == [0, 5, 6, 7, 1, 5] && App.score(0, exists: true, known: true, [5, 1, 1]) == 1, "score: \(steps)")
    let accent = Probe.run("/bin/sh", ["-c", "printf %s " + Probe.quoted("Café's \"$HOME\".md")], env: nil).out
    check(Array(accent.utf8) == Array("Café's \"$HOME\".md".utf8), "quoted: \(accent)")
    print(failed == 0 ? "selftest ok" : "selftest: \(failed) failed")
    exit(failed == 0 ? 0 : 1)
}

// `QMDBar --search <text>`: the menu's search, printed.
if let i = CommandLine.arguments.firstIndex(of: "--search") {
    guard i + 1 < CommandLine.arguments.count else { print(usage); exit(2) }   // not a second menu bar app
    let ix = Probe.indexInfo()
    let r = Probe.search(CommandLine.arguments[i + 1], types: searchTypes, in: ix.searchDefault, rerank: rerankDefault, minScore: minScore, roots: ix.roots)
    if let e = r.error { print(e); exit(1) }
    for h in r.hits { print("\(h.heading ?? h.title ?? "")  \(h.score.map { String(format: "%.2f", $0) } ?? "")\n  \(h.path ?? h.file)") }
    exit(0)
}

// `QMDBar --do reindex|cleanup|restart-server`: run one menu action from the shell, same code path.
if let i = CommandLine.arguments.firstIndex(of: "--do") {
    App.cli = true
    let a = App()
    switch i + 1 < CommandLine.arguments.count ? CommandLine.arguments[i + 1] : "" {
    case "reindex": a.reindex()
    case "cleanup": a.cleanUp()
    case "restart-server": a.restartServer()
    default: print(usage); exit(2)
    }
    NSStatusBar.system.removeStatusItem(a.item)
    exit(App.cliFailed ? 1 : 0)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
