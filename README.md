# QMD Bar

A macOS menu bar app that keeps [qmd](https://github.com/tobi/qmd) running for you:

- **MCP server**: starts `qmd mcp --http --daemon` at launch (`http://localhost:8181/mcp`; click **Server running** to copy it) and starts it again if it stops.
- **Auto re-index**: watches the folder of every qmd collection and runs `qmd update` then `qmd embed` once markdown changes have settled (30 s by default, pick 10 s to 10 min under **Actions › Re-index Delay**). The menu shows the watched folders (click to open), the last changed file and a countdown to the next pass (**Re-index Now** at the top of the watched folders skips it). A failed last pass: click its row to open the index log. It also runs one pass at launch to catch up.
- **Status**: docs, vectors, collections and pending work from `qmd status`.

Requirements: macOS 14+, and `qmd` on your login shell's PATH (the app reads your shell's environment, so Homebrew, nvm and bun installs all work). Add your folders with `qmd collection add` first.

| Icon | Meaning |
|---|---|
| doc + magnifier | server up, auto re-index on, last pass ok |
| circular arrows | a re-index pass is running |
| magnifier + ! | auto re-index paused, last pass failed, or `qmd status` failed |
| triangle + ! | server down |

Menu: the status on top, then two submenus. **Actions**: **Re-index Now** (⌘R), **Restart Server**, **Restart All**, **Pause/Resume Auto Re-index**, **Stop/Start Server**, **Re-index Delay**. **Settings**: **Open Index Log** (`~/Library/Logs/QMD Bar/index.log`), **Open Server Log** (qmd's `~/.cache/qmd/mcp.log`), **Launch at Login**. Then **Quit** (⌘Q) at the bottom. The server is a qmd daemon, so it keeps serving after you quit the app.

## What it runs

Every command runs as `qmd …` with your login shell's environment. Nothing else is installed or scheduled.

| When | Command |
|---|---|
| Every minute, on menu open, after each pass | `qmd status` (docs, vectors, size, pending work), then `qmd collection show <name>` per collection (folder to watch, default search collections) |
| Every 5 s | `nc -z localhost <port>`: is the port open? (not qmd) |
| Every minute, on menu open, after each server command | `GET http://localhost:<port>/health`: is it qmd's server, and does it answer? |
| At launch, and when the port is closed (at most every 30 s) | `qmd mcp --http --daemon --port <port>` |
| **Restart Server** | `qmd mcp stop`, then `qmd mcp --http --daemon --port <port>` |
| **Stop Server** | `qmd mcp stop` |
| **Re-index Now** (⌘R), `--do reindex` | A re-index: `qmd update` (scan the collection folders for new, changed and removed files), then `qmd embed` (compute vectors for what changed; skipped in Low Power Mode). Output goes to the index log |
| Each status check | `qmd cleanup --dry-run`, which changes nothing: when it would remove orphans (records of deleted files, orphaned content hashes and embedding chunks), Status shows their count next to the last index time (0 when there are none; no count when the dry run fails) |
| Clicking the last index row when it shows orphans, `--do cleanup` | A re-index, then `qmd cleanup` (drop the orphans, clear qmd's cache of LLM responses, compact and vacuum the database) |
| At launch | A re-index, to catch up on changes made while the app was not running |
| A `.md` file or folder changes in a watched folder | A re-index, once changes have settled for the Re-index Delay (30 s by default) |
| **Resume Auto Re-index**, leaving Low Power Mode | A re-index |
| **Restart All**, `--do restart-all` | Restart Server, then a re-index |
| Typing in the search field | `POST http://localhost:<port>/query` on the running server: keyword + semantic search of the text, no rerank (the same search as the MCP `query` tool); Return opens the top result, Option-click a result or a recent change to reveal it in Finder |

## Install

```bash
./build.sh   # builds build/QMD Bar.app, installs it in ~/Applications and launches it
```

## Settings

```bash
defaults write com.simbarras.qmd-bar port -int 9000             # server port (default 8181)
defaults write com.simbarras.qmd-bar settleSeconds -int 60      # quiet time before a re-index (default 30)
```

Restart the app after changing them.

## Command line

```bash
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --do reindex            # reindex | cleanup | restart-server | restart-all; exits 1 when it fails
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --selftest              # check the status parser and the file watcher filter
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --help                  # all options
```

## License

MIT, see [LICENSE](LICENSE).
