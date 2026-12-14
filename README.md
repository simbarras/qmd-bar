<div align="center">

# QMD Bar

**Your notes, one keystroke away.**
Local search and an always-on MCP server for [qmd](https://github.com/tobi/qmd), right in the macOS menu bar.

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple) ![Swift](https://img.shields.io/badge/Swift-AppKit-orange?logo=swift) ![License: MIT](https://img.shields.io/badge/license-MIT-blue)

<img src="docs/demo.gif" alt="QMD Bar demo: searching notes from the menu bar, results with their score, then the server, watcher and index status" width="560">

</div>

## Why QMD Bar

qmd turns your markdown folders into a hybrid keyword + semantic search engine that Claude and other MCP clients can query. QMD Bar keeps it running, keeps it fresh, and puts it under your fingertips: no terminal, no launchd jobs, no scripts.

- **⌃⌥Space to search, from anywhere.** Keyword, semantic or hybrid search across the collections you pick, optional reranking, results as you type. Return opens the top hit; Option-click reveals it in Finder.
- **An MCP server that stays up.** Starts qmd's HTTP server at launch and replaces it if it stops or hangs. One click copies the setup for Claude Code or Claude Desktop.
- **An index that is never stale.** Watches your collection folders and re-indexes once edits settle (after 10 s to 10 min of quiet, by a curve you draw: the more changed, the sooner), with the latest changed files and a countdown in the menu. Runs on efficiency cores, skips embedding in Low Power Mode, and notifies you only when something fails.
- **Health at a glance.** Server, watcher, last pass, docs, vectors and orphans, with every action one submenu away.
- **Contexts made visible.** A window to see and edit the context qmd sends with each hit, folder by folder, and spot the folders that have none.

## Get started

Requirements: macOS 14+, and `qmd` on your login shell's PATH (Homebrew, nvm and bun installs all work: the app reads your shell's environment).

```bash
./build.sh   # builds build/QMD Bar.app, installs it in ~/Applications and launches it
```

Then add your folders with **Add Folder…** in the Index row's submenu (or `qmd collection add`), and point your MCP client at `http://localhost:8181/mcp` (**Copy for Claude Code** / **Copy for Claude Desktop** in the server row's submenu).

The server is a qmd daemon: it keeps serving after you quit the app.

## The menu

| Icon | Meaning |
|---|---|
| doc + magnifier | server up, auto re-index on, last pass ok |
| circular arrows | a re-index pass is running |
| magnifier + ! | auto re-index paused, last pass failed, or `qmd status` failed |
| triangle + ! | server down |

<details>
<summary>Every row and action</summary>

Menu: search on top (⌃⌥Space, or the one picked in **Settings › Search Hotkey**, opens the menu from any app, the search field focused), then the status rows, each with its actions in a submenu. **Server** row: **Copy URL**, **Copy for Claude Code** (the `claude mcp add` command), **Copy for Claude Desktop** (the `qmd` entry to paste under `mcpServers` in `claude_desktop_config.json`), **Restart Server**, **Stop/Start Server**, **Open Server Log** (qmd's `~/.cache/qmd/mcp.log`). **Watching** row: **Pause/Resume Auto Re-index**, **Re-index Delay…** (a window where you drag how long to wait at a score of 1, 10, 100 and 1000, with the waiting changes as a dot on it, and set what a new file (5), each edit (1) and a deleted file (1) count), a tick per collection to watch or skip. **Index** row: a collection's folder opens in Finder; hold Option for **Remove <name>…** (after a confirm, `qmd collection remove`: its documents leave the index, its files stay); **Add Folder…** makes a folder a collection (`qmd collection add`, named after the folder, every `.md` in it), then re-indexes; **Contexts…** opens a window with a first row **All collections** (the global context, sent with every hit), then each collection as a folder tree (the folders holding indexed notes, from `qmd ls`) and the context each folder or file has (`qmd context list`), or, greyed, the one it inherits: qmd sends every hit the global context and every context set on a folder above it (or on any path its path starts with), general first; hover a row to see each piece and where it comes from; a folder with no context at all (none of its own, none inherited) shows an orange folder and **No context**, a collapsed row says how many it hides, and the window's subtitle counts them; double-click a row (or press Return) to write or change its context, empty text removes it, Escape cancels; while it is open, a change to qmd's config (`qmd context add` in a terminal, a hand edit of `index.yml`) shows up in it within a second. **Last index** row: **Re-index Now** (⌘R; while indexing it queues one more pass), **Re-index and Clean Up**, **Open Index Log** (`~/Library/Logs/QMD Bar/index.log`). Then **Settings**: **Default Search** (the collections search starts with), **Rerank by Default**, **Minimum Score** (hide results below a relevance of 10–70%, or None), **Search Hotkey** (⌃⌥Space, ⌥Space, ⇧⌘Space, ⌃⌥Q or None; ⌘Space and ⌃Space are left out: Spotlight and input-source switching), **Launch at Login**. Then **Quit** (⌘Q) at the bottom. The server is a qmd daemon, so it keeps serving after you quit the app.

</details>

## What it runs

Every command runs as `qmd …` with your login shell's environment. Nothing else is installed or scheduled.

| When | Command |
|---|---|
| Every 10 min, on menu open, after each pass | `qmd status` (docs, vectors, size, pending work), `qmd --version` (shown in the server row), then `qmd collection show <name>` per collection (folder to watch, default search collections) |
| Every 5 s | `nc -z localhost <port>`: is the port open? (not qmd) |
| Every minute (every 5 s while the server is down), on menu open, after each server command | `GET http://localhost:<port>/health`: is it qmd's server, and does it answer? |
| At launch, and when the server is down on two checks in a row (at most every 30 s) | `qmd mcp stop`, then `qmd mcp --http --daemon --port <port>` (a hung server is replaced) |
| **Restart Server** | `qmd mcp stop`, then `qmd mcp --http --daemon --port <port>` |
| **Stop Server** | `qmd mcp stop` |
| **Re-index Now** (⌘R), `--do reindex` | A re-index: `qmd update` (scan the collection folders for new, changed and removed files), then `qmd embed` (compute vectors for what changed; skipped in Low Power Mode). Output goes to the index log |
| After each pass | `qmd cleanup --dry-run`, which changes nothing: when it would remove orphans (records of deleted files, orphaned content hashes and embedding chunks), Status shows their count next to the last index time (0 when there are none; no count when the dry run fails) |
| **Re-index and Clean Up** (Last index row), `--do cleanup` | A re-index, then `qmd cleanup` (drop the orphans, clear qmd's cache of LLM responses, compact and vacuum the database) |
| At launch | A re-index, to catch up on changes made while the app was not running |
| A file the collection's pattern takes (`.md` by default) or a folder changes in a watched folder | A re-index, once changes have settled for the Re-index Delay. It depends on the score of the changes since the last pass, read from the file events alone (no `qmd` call): a new file counts 5, each edit adds 1 (at most one every 2 s per file), a deleted file counts 1 whatever it had; a renamed file is a deleted and a new one; a changed folder uses the curve's last point |
| **Resume Auto Re-index**, leaving Low Power Mode | A re-index |
| **Contexts…** (Index row) | `qmd context list`, then `qmd ls <name>` per collection; an edited context: `qmd context add -- qmd://<name>/<path> "<text>"` (replaces), or `qmd context rm -- qmd://<name>/<path>` when emptied; the All collections row: `qmd context add -- / "<text>"` / `qmd context rm -- /` |
| Typing in the search field | `POST http://localhost:<port>/query` on the running server: keyword + semantic search of the text, reranked when the Rerank box is ticked (default from **Settings › Rerank by Default**; the same search as the MCP `query` tool); Return opens the top result, Option-click a result or a recent change to reveal it in Finder |

## Settings

```bash
defaults write com.simbarras.qmd-bar port -int 9000             # server port (default 8181)
defaults write com.simbarras.qmd-bar delayCurve -array 600 300 60 10   # seconds of quiet before a re-index at a change score of 1, 10, 100 and 1000 (the default, also in the menu)
defaults write com.simbarras.qmd-bar changeScores -array 5 1 1   # what a new file, each edit and a deleted file add to that score (the default, also in the menu)
defaults write com.simbarras.qmd-bar defaultSearchCollections -array wiki ops   # collections ticked for search (default: qmd's default ones, also in the menu)
defaults write com.simbarras.qmd-bar rerankSearch -bool true    # rerank search results (default false, also in the menu)
defaults write com.simbarras.qmd-bar minScore -float 0.5        # hide results scoring below 0.5 (default 0, also in the menu)
defaults write com.simbarras.qmd-bar hotKeyCode -int 49; defaults write com.simbarras.qmd-bar hotKeyModifiers -int 6144   # global hotkey: Carbon key code and modifiers (default 49 + 6144: ⌃⌥Space; code -1: none; also in the menu)
```

`port` is read at launch: restart the app after changing it; a hotkey set with `defaults write` also needs a restart (one picked in the menu applies at once). The others apply at once.

## Command line

```bash
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --do reindex            # reindex | cleanup | restart-server; exits 1 when it fails
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --selftest              # check the status parser and the file watcher filter
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --help                  # all options
```

## License

MIT, see [LICENSE](LICENSE).
