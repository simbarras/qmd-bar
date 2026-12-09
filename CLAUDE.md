# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A macOS menu bar app (AppKit, no SwiftUI) that runs qmd for the user: the MCP HTTP server and an auto re-index watcher. The only external requirement is `qmd` on the login shell's PATH. Keep it that way: no helper scripts, launchd jobs, fswatch or user-specific paths.

## Build and check

No Xcode project, no SwiftPM, no tests. Everything is in `main.swift`, compiled directly with `swiftc`.

```bash
./build.sh   # builds build/QMD Bar.app, ad-hoc signs, kills the running QMDBar, replaces ~/Applications/QMD Bar.app and relaunches it
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --print                 # probe once, print the menu as text (the way to verify a change)
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --do reindex            # run an action: reindex|restart-server|restart-all
```

`build.sh` has side effects on the user's live install; `swiftc -O -swift-version 5 -o /tmp/x main.swift` is enough to check it compiles. `--do` really restarts the server / runs a pass. To test end to end without touching the real index, run the binary with `HOME=<scratch>` (qmd keeps its config and index under `$HOME`), a scratch `.zshrc` that puts qmd on PATH, and `-port 18181 -settleSeconds 3` (UserDefaults argument domain).

## Architecture (main.swift)

- **Probe.env**: the login shell's environment (`$SHELL -ilc env`), captured once; every qmd call runs with it via `/usr/bin/env qmd`. That is how a GUI app finds qmd/node installed through Homebrew, nvm or bun.
- **Probe** (static, off the main thread): `nc -z` on the port, and `qmd status` regex-parsed into `IndexInfo` (`Total:`, `Vectors:`, `Size:`, `Updated:`, `  name (qmd://…)` + `Files:` lines, lines containing ` need `), plus `qmd collection show <name>` → `Path:` for the folders to watch. If qmd's output format changes, fix it here.
- **Server**: qmd's own daemon (`qmd mcp --http --daemon --port P`, `qmd mcp stop`), so it outlives the app. While `serverEnabled`, a closed port triggers a start, at most every 30 s.
- **Watcher**: an FSEvents stream on the collection folders (rebuilt when they change); a content change (created, modified, renamed, removed; not xattr/metadata-only) to a `.md` file outside hidden folders schedules a pass after `settleSeconds` of quiet. A pass (`Probe.indexPass`: `qmd update`, `qmd embed`) appends to `~/Library/Logs/QMD Bar/index.log`. Only one pass runs at a time; changes during a pass set `dirty` and run one more. One pass runs at launch.
- **App**: 5 s timer does the port check; full `qmd status` runs every 12th tick, on menu open and after each pass. `busy` prevents overlapping refreshes (`fullPending` keeps a dropped full one). `health` (ok / indexing / warning / down) picks the SF Symbol; precedence: server down > indexing > warning. The menu is rebuilt from scratch (`build()`) on open and on each refresh while open.
- Preferences live in UserDefaults: `port` (user setting), `settleSeconds` (Re-index Delay submenu, read live via the global `settle`), `serverEnabled`, `autoIndex` (menu toggles).
- The `--print` / `--do` CLI paths at the bottom reuse the same `App`/`Probe` code (`App.cli` turns alerts into prints and runs actions synchronously), so keep menu logic in `build()` and actions as `@objc` methods so both paths stay in sync.

`Info.plist` sets `LSUIElement` (no Dock icon) and macOS 13 minimum (needed for `SMAppService` Launch at Login).
