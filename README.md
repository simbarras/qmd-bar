# QMD Bar

A macOS menu bar app that keeps [qmd](https://github.com/tobi/qmd) running for you:

- **MCP server**: starts `qmd mcp --http --daemon` at launch (`http://localhost:8181/mcp`) and starts it again if it stops.
- **Auto re-index**: watches the folder of every qmd collection and runs `qmd update` then `qmd embed` once markdown changes have settled (30 s by default, pick 10 s to 10 min under **Actions › Re-index Delay**). The menu shows the watched folders (click to open), the last changed file and a countdown to the next pass. It also runs one pass at launch to catch up.
- **Status**: docs, vectors, collections and pending work from `qmd status`.

Requirements: macOS 13+, and `qmd` on your login shell's PATH (the app reads your shell's environment, so Homebrew, nvm and bun installs all work). Add your folders with `qmd collection add` first.

| Icon | Meaning |
|---|---|
| doc + magnifier | server up, auto re-index on, last pass ok |
| circular arrows | a re-index pass is running |
| magnifier + ! | auto re-index paused, last pass failed, or `qmd status` failed |
| triangle + ! | server down |

Menu: the status on top, then two submenus. **Actions**: **Re-index Now** (⌘R), **Restart Server**, **Restart All**, **Pause/Resume Auto Re-index**, **Stop/Start Server**, **Re-index Delay**. **Settings**: **Open Index Log** (`~/Library/Logs/QMD Bar/index.log`), **Open Server Log** (qmd's `~/.cache/qmd/mcp.log`), **Launch at Login**, **Quit**. The server is a qmd daemon, so it keeps serving after you quit the app.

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
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --print                 # print the menu as text
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --do reindex            # reindex | restart-server | restart-all
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --selftest              # check the status parser and the file watcher filter
~/Applications/QMD\ Bar.app/Contents/MacOS/QMDBar --help                  # all options
```

## License

MIT, see [LICENSE](LICENSE).
