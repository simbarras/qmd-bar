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

let home = FileManager.default.homeDirectoryForCurrentUser.path
let indexLog = "\(home)/Library/Logs/QMD Bar/index.log"
