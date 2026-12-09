# QMD Bar

Menu bar app for the vault's qmd services. It drives what already exists:

- launchd jobs `com.simbarras.qmd-mcp` (MCP server, `:8181`) and `com.simbarras.qmd-watch` (re-index watcher)
- `~/.qmd-service.sh status` for the index numbers, `~/.cache/qmd/watch.log` for the last pass

| Icon | Meaning |
|---|---|
| doc + magnifier | server up, watcher idle, last pass ok |
| circular arrows | a pass is running (`qmd update/cleanup/embed`) |
| magnifier + ! | watcher paused or stopped, last pass failed, or `qmd status` failed |
| triangle + ! | server down or port 8181 closed |

Actions: **Re-index Now** (⌘R) restarts the watcher, which indexes on start, so only one indexer ever runs and its output lands in `watch.log`. **Restart Server / Restart All**, **Pause/Resume Auto Re-index** and **Stop/Start Server** (`launchctl bootout/bootstrap`; a stopped job comes back at next login), the two logs, **Launch at Login**.

Refresh: launchd, port and running-process checks every 5 s; `qmd status` every minute, when the menu opens, and when a pass ends.

```bash
./build.sh                                              # build, install to ~/Applications, relaunch
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --print   # print the menu as text
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --do reindex   # run a menu action (reindex|restart-server|restart-all)
```
