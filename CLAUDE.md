# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A macOS menu bar app (AppKit, no SwiftUI) that runs qmd for the user: the MCP HTTP server and an auto re-index watcher. The only external requirement is `qmd` on the login shell's PATH. Keep it that way: no helper scripts, launchd jobs, fswatch or user-specific paths.

## Build and check

No Xcode project, no SwiftPM, no test target: `--selftest` holds the checks. The `*.swift` files at the root are compiled together, directly with `swiftc`; top-level code only in `main.swift`.

```bash
./build.sh   # builds build/QMD Bar.app, ad-hoc signs, kills the running QMDBar, replaces ~/Applications/QMD Bar.app and relaunches it
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --do reindex            # run an action: reindex|cleanup|restart-server|restart-all
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --search "some text"    # the menu's search, printed (server must be up)
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --selftest              # check the status and search parsers and the watcher's event filter
```

`build.sh` has side effects on the user's live install; `swiftc -O -swift-version 5 -o /tmp/x *.swift && /tmp/x --selftest` is enough to check it compiles and parses. `--do` really restarts the server / runs a pass. To test end to end without touching the real index, run the binary with `HOME=<scratch>` (qmd keeps its config and index under `$HOME`), a scratch `.zshrc` that puts qmd on PATH, and `-port 18181 -settleSeconds 3` (UserDefaults argument domain).

## Architecture

One file per job: `Settings.swift` (every UserDefaults key), `Probe.swift` (qmd calls and parsing, off the main thread), `App.swift` (state, refresh loop, watcher, server, actions), `Menu.swift` (`extension App`: icon and menu), `main.swift` (command line modes and launch).

- **Probe.env**: the login shell's environment (`$SHELL -ilc env`), captured once; every qmd call runs with it via `/usr/bin/env qmd`. That is how a GUI app finds qmd/node installed through Homebrew, nvm or bun.
- **Probe** (static, off the main thread): `nc -z` on the port, confirmed on full probes by qmd's `GET /health` (`serverUp`: another program on the port, or a hung server, is down), and `qmd status` regex-parsed into `IndexInfo` (`Total:`, `Vectors:`, `Size:`, `Updated:`, `  name (qmd://…)` + `Files:` lines, lines containing ` need `), `qmd cleanup --dry-run` → `orphans` (`Would remove N …` lines, `Probe.orphans`; nil when the dry run fails), plus `qmd collection show <name>` → `Path:` for the folders to watch and `Include:` (`Probe.collection`). Parsing is the pure `Probe.parse`, `Probe.orphans` and `Probe.collection` (fixture in `--selftest`): if qmd's output format changes, fix it there and update the fixture.
- **Server**: qmd's own daemon (`qmd mcp --http --daemon --port P`, `qmd mcp stop`), so it outlives the app. While `serverEnabled`, a closed port triggers a start, at most every 30 s.
- **Watcher**: an FSEvents stream on the collection folders (rebuilt when they change); `App.triggers` decides: a content change (created, modified, renamed, removed; not xattr/metadata-only) to a `.md` file or a folder (moved folders send no events for their files), or a rescan after dropped events, outside hidden folders, schedules a pass after `settleSeconds` of quiet. A pass (`Probe.indexPass`: `qmd update`, `qmd embed`, and `qmd cleanup` when `cleanupNext` is set by the orphans row, `cleanUp`) appends to `~/Library/Logs/QMD Bar/index.log`. Its qmd steps run with stderr on a pseudo-terminal (`Probe.run(progress:)`): qmd only reports progress to a terminal, as OSC `9;4;1;<percent>` codes (`Probe.percent`); `Probe.clean` strips terminal codes and `\r` redraws for the log. In Low Power Mode a pass skips `qmd embed`; leaving it triggers a pass. A pass that starts failing posts one notification (click: open the log). Only one pass runs at a time; changes during a pass set `dirty` and run one more. One pass runs at launch.
- **Search**: a field at the top of the menu (`searchItem`, kept across `build()` so typing survives rebuilds; focused on open). Typing sends lex + vec of the text, `rerank: false`, to the running server's REST `POST /query`: the search the vault's CLAUDE.md has Claude run with the MCP `query` tool, models already warm. Collections: a multi-select segmented control above the field (`pills`, `ticked`), starting from `IndexInfo.searchDefault`: the `defaultSearchCollections` setting (Settings › Default Search) or else qmd's own default ones (`Include:` in `qmd collection show`); no collection name is hard-coded (`Probe.search`, `curl`). `Probe.hits` splits `qmd://<collection>/<path>` once (`Hit.collection`, `Hit.rel`, used by the menu) and maps it to the file through `IndexInfo.roots`, never outside that folder and reads the heading of the section holding the match (`line`) from the file, shown as `File · Heading` (`Probe.heading`; fixtures in `--selftest`); a click opens it with `NSWorkspace.open`, so in the default app for `.md`.
- **App**: 5 s timer does the port check (in `.common` run-loop mode, so it also ticks while the menu is open); full `qmd status` runs every 12th tick, on menu open and after each pass. A failed status leaves the watcher as it was. `busy` prevents overlapping refreshes (`fullPending` keeps a dropped full one). `health` (ok / indexing / warning / down) picks the SF Symbol (indexing: a turning icon and the percent, still if Reduce Motion is on); precedence: server down > indexing > warning. Menu rows: `add(icon:dot:sub:)`, a template SF Symbol or, for status, a coloured `●` in the title (macOS 27 menus draw no item images), and a subtitle; groups under `section()` headers. The menu is rebuilt from scratch (`build()`) on open and on each refresh while open (`rebuildIfOpen`), except while a submenu is open.
- Preferences live in UserDefaults, all declared in `Settings.swift` as globals: `port` (user setting, read once), `settle` (key `settleSeconds`, Re-index Delay submenu, read live), `serverEnabled`, `autoIndex` (menu toggles), `defaultCollections` (key `defaultSearchCollections`, Default Search submenu, nil = qmd's default). Add a new key there, not as a string elsewhere.
- Server commands go through `serverCommand`, which records `serverError` for the menu. The `--do` / `--search` / `--selftest` CLI paths in `main.swift` reuse the same `App`/`Probe` code (`App.cli` turns alerts into prints and runs actions synchronously; `App.cliFailed` makes `--do` exit 1), so keep menu logic in `build()` and actions as `@objc` methods so both paths stay in sync.

`Info.plist` sets `LSUIElement` (no Dock icon) and macOS 14 minimum (menu section headers and item subtitles; `SMAppService` Launch at Login needs 13).
