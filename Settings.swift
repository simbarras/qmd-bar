import Foundation

// MARK: - Settings: every UserDefaults key (`defaults write com.simbarras.qmd-bar <key> <value>`)

let prefs = UserDefaults.standard
/// The MCP server's port. Read once: restart the app after changing it.
let port = prefs.integer(forKey: "port") > 0 ? prefs.integer(forKey: "port") : 8181
/// Seconds of quiet after the last change before a re-index pass (Re-index Delay menu).
var settle: Double {
    get { prefs.double(forKey: "settleSeconds") > 0 ? prefs.double(forKey: "settleSeconds") : 30 }
    set { prefs.set(newValue, forKey: "settleSeconds") }
}
let delays: [Double] = [10, 30, 60, 120, 300, 600]   // choices in the Re-index Delay menu
/// Keep the MCP server up (Stop/Start Server).
var serverEnabled: Bool {
    get { prefs.object(forKey: "serverEnabled") as? Bool ?? true }
    set { prefs.set(newValue, forKey: "serverEnabled") }
}
/// Re-index when notes change (Pause/Resume Auto Re-index).
var autoIndex: Bool {
    get { prefs.object(forKey: "autoIndex") as? Bool ?? true }
    set { prefs.set(newValue, forKey: "autoIndex") }
}
/// Collections ticked above the search field when the app starts (Default Search menu); nil: the ones
/// qmd searches when none are named ("Include: yes" in `qmd collection show`), as Claude's searches do.
var defaultCollections: [String]? {
    get { prefs.stringArray(forKey: "defaultSearchCollections") }
    set { prefs.set(newValue, forKey: "defaultSearchCollections") }
}

/// Collections the watcher skips (Watching row's submenu); a new collection is watched.
var unwatchedCollections: [String] {
    get { prefs.stringArray(forKey: "unwatchedCollections") ?? [] }
    set { prefs.set(newValue, forKey: "unwatchedCollections") }
}

/// Search with qmd's reranker when the app starts (Rerank by Default menu; the Rerank box by the search
/// field changes it until relaunch). Off by default: about as good on a small vault and 5× faster.
var rerankDefault: Bool {
    get { prefs.bool(forKey: "rerankSearch") }
    set { prefs.set(newValue, forKey: "rerankSearch") }
}

let home = FileManager.default.homeDirectoryForCurrentUser.path
let indexLog = "\(home)/Library/Logs/QMD Bar/index.log"
