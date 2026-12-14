import Foundation
import Carbon.HIToolbox

// MARK: - Settings: every UserDefaults key (`defaults write com.simbarras.qmd-bar <key> <value>`)

let prefs = UserDefaults.standard
/// The MCP server's port. Read once: restart the app after changing it.
let port = prefs.integer(forKey: "port") > 0 ? prefs.integer(forKey: "port") : 8181
let delays: [Double] = [10, 30, 60, 120, 300, 600]   // the delay curve's axis: its ends and gridlines
/// The delay curve: seconds of quiet before a re-index pass, at each of `curveScores` (`quiet`; Re-index Delay…).
/// The default lets small edits batch up and big ones go early: a pass takes about as long for 1 file as for 20.
var delayCurve: [Double] {
    get {
        let c = prefs.array(forKey: "delayCurve")?.compactMap { Double("\($0)") } ?? []   // `defaults write -array` stores strings
        if c.count == curveScores.count && c.allSatisfy({ $0 > 0 }) { return c }
        let old = prefs.double(forKey: "settleSeconds")   // the single delay picked before the curve existed: a flat one
        return old > 0 ? curveScores.map { _ in old } : [600, 300, 60, 10]
    }
    set { prefs.set(newValue, forKey: "delayCurve") }
}
let curveScores: [Double] = [1, 10, 100, 1000]   // where the curve has its points; a higher score waits as long as the last one
/// What a new file, each edit and a deleted file add to the score of the waiting changes (`App.score`; the curve window's steppers).
var scores: [Int] {
    get {
        let s = prefs.array(forKey: "changeScores")?.compactMap { Int("\($0)") } ?? []
        return s.count == 3 && s.allSatisfy { $0 >= 0 } ? s : [5, 1, 1]
    }
    set { prefs.set(newValue, forKey: "changeScores") }
}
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

/// The lowest relevance (0–1) a search result needs to be shown, sent as `/query`'s `minScore` (Settings › Minimum
/// Score). 0: every result, as qmd's default.
var minScore: Double {
    get { prefs.double(forKey: "minScore") }
    set { prefs.set(newValue, forKey: "minScore") }
}
let minScores: [Double] = [0, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7]   // choices in the Minimum Score menu

/// What the search runs: qmd's sub-search types sent to `/query` (the Keyword/Semantic/Hybrid control by the
/// search field sets it, remembered). Default Hybrid: keyword (BM25) + semantic (vectors).
var searchTypes: [String] {
    get { prefs.stringArray(forKey: "searchTypes") ?? ["lex", "vec"] }
    set { prefs.set(newValue, forKey: "searchTypes") }
}
let searchModes: KeyValuePairs = ["Keyword": ["lex"], "Semantic": ["vec"], "Hybrid": ["lex", "vec"]]   // the control's choices

/// The global hotkey that opens the menu with the search field focused: a Carbon virtual key code and modifier
/// mask (`cmdKey`, `shiftKey`, `optionKey`, `controlKey`); code -1 = none. Default ⌃⌥Space. Settings › Search Hotkey
/// picks one of `hotKeys` and re-registers at once (`App.registerHotKey`).
var hotKey: (code: Int, mods: Int) {
    get { (prefs.object(forKey: "hotKeyCode") as? Int ?? kVK_Space, prefs.object(forKey: "hotKeyModifiers") as? Int ?? controlKey | optionKey) }
    set { prefs.set(newValue.code, forKey: "hotKeyCode"); prefs.set(newValue.mods, forKey: "hotKeyModifiers") }
}
/// The Search Hotkey choices. Left out: ⌘Space (Spotlight), ⌃Space (next input source), ⌘⌥Space (Finder search).
let hotKeys = [(-1, 0), (kVK_Space, controlKey | optionKey), (kVK_Space, optionKey), (kVK_Space, cmdKey | shiftKey), (kVK_ANSI_Q, controlKey | optionKey)]
/// A hotkey as the menu shows it, e.g. ⌃⌥Space.
func keyLabel(_ code: Int, _ mods: Int) -> String {
    if code < 0 { return "None" }
    let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].filter { mods & $0.0 != 0 }.map(\.1).joined()
    // shortcut: only the presets' keys have names, others (set with `defaults write`) show their code; use UCKeyTranslate if a recorder comes
    return symbols + ([kVK_Space: "Space", kVK_ANSI_Q: "Q"][code] ?? "key \(code)")
}
var hotKeyLabel: String { keyLabel(hotKey.code, hotKey.mods) }

/// $HOME, as qmd reads it (homeDirectoryForCurrentUser ignores it), so a scratch HOME keeps the logs apart too.
let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
let indexLog = "\(home)/Library/Logs/QMD Bar/index.log"
