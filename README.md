# MacLucent

MacLucent is Lucent for the Mac — the macOS counterpart of the Lucent Hyprland config.

*(Formerly Lucent, and before that mac-lucent. Settings in `~/.config/maclucent` or `~/.config/mac-lucent` are moved to `~/.config/maclucent` automatically.)*

A full-screen, Hyprland-style tiling workspace for macOS, built for software developers.
It runs as a normal macOS app (not a VM). Inside it you get workspaces, tiled
terminal windows running **bash** in a real PTY, and tiled **web browser** windows.

## Build & run

Requires Xcode / Swift 5.9+ and macOS 13+.

```bash
./scripts/build-app.sh          # release build → build/MacLucent.app
open build/MacLucent.app
```

The app opens in macOS full screen — its own Space, so it shows up as a page in Mission
Control (⌃↑) and you can swipe to and from it — and starts with one terminal. Use `--windowed`
for a regular window, or `--borderless` to cover the current Space without a full-screen Space. During development, `swift run lucent --windowed` works too.

## Keybindings (⌘ is the "Super" key)

The modifier is configurable: Settings → General → **Modifier key** switches every MacLucent
shortcut below from ⌘ to ⌥ (standard macOS ones such as copy/paste, ⌘Q and ⌘⌥←/→ stay as they
are). With ⌥, **⌥Tab / ⌥⇧Tab** cycles through the workspaces that have windows (⌘Tab can't be
used — it belongs to macOS). Note that the terminal uses ⌥ as Meta, so ⌥ shortcuts MacLucent
claims (e.g. ⌥B, ⌥F, ⌥D) no longer reach the shell.

| Keys | Action |
|---|---|
| ⌘ ↩ | New terminal (opens in the focused terminal's directory) |
| ⌘ B | New browser |
| ⌘ D | App launcher |
| ⌘ , | Settings |
| ⌘ I | Stats |
| ⌘ E | Files (opens in the focused terminal's directory) |
| ⌘ G | Claude (only when Claude Code is installed) |
| ⌘ ⇧G | Claude Code — the `claude` terminal UI (only when Claude Code is installed) |
| ⌘ ⇧C | Claude Windows — show/hide the popup listing every Claude window |
| ⌘ W | Close window |
| ⌘ ← ↑ ↓ → | Move focus (past the edge: to the next display) |
| ⌘ ⇧ ← ↑ ↓ → | Swap window with neighbour; past the edge, move it to the next display (floating: move it) |
| ⌘ ⌃ ← ↑ ↓ → | Resize split, or drag the gap between windows (floating: resize) |
| ⌘ J | Toggle split direction |
| ⌘ F | Fullscreen the focused window |
| ⌘ ⇧ F | Toggle the current workspace between tiled and floating |
| ⌘ 1–9 | Switch workspace |
| ⌘ ⇧ 1–9 | Move window to workspace |
| ⌘ ⌥ ← / → | Previous / next workspace |
| ⌘ / | Keybinding cheat sheet |
| ⌘ + / ⌘ − / ⌘ 0 | Zoom terminal font / browser page |
| ⌘ K | Clear terminal |
| ⌘ L, ⌘ R, ⌘ [, ⌘ ] | Browser: address bar, reload, back, forward |
| ⌘ T, ⌘ W, ⌘ ⇧ T | Browser: new tab, close tab (last tab closes the tile), reopen closed tab |
| ⌃ Tab / ⌃ ⇧ Tab, ⌘ ⇧ ] / ⌘ ⇧ [ | Browser: next / previous tab |
| ⌃ ⌘ F | Toggle macOS full screen |
| ⌘ Q | Quit |

Browser windows have tabs (all sharing one cookie store, so you stay signed in across them)
and the WebKit inspector (right-click → Inspect Element). `localhost` and plain-http dev
servers load fine. Links that open a new window (`target=_blank`, `window.open`) open as a
new tab; ⌘-click or middle-click opens a link in a background tab. Middle-click a tab or
click its × to close it; double-click empty tab-bar space for a new tab.

**Settings → Browser → Browsing data → Clear…** removes, for a chosen time range (last hour / day /
week / all time): cookies and site data (signs you out), cached files, and back/forward history
plus recently closed tabs (open tabs are rebuilt and reload, since WebKit can't erase a tab's
history in place).

## Architecture

```
Sources/MacLucent/
  main.swift, AppDelegate.swift   app entry, menu, main window, icon
  Core/
    Config.swift        hyprland.conf-like settings (gaps, borders, rounding, animations, colors)
    LayoutTree.swift    dwindle binary tree: insert/remove/swap/resize, geometry, neighbours
    Workspace.swift     a workspace + its view (gap dragging, empty hint)
    TileWindow.swift    window decoration: gradient border, rounding, shadow
    WindowManager.swift workspaces, focus, keybindings, animations
  Apps/
    TileApp.swift       the protocol every app implements + AppRegistry
    TerminalApp.swift   SwiftTerm terminal running bash
    StatsApp.swift      live stats dashboard (SystemStats.swift samples the numbers)
    BrowserApp.swift    tabbed WKWebView browser with address bar
    FilesApp.swift      folder tree with git status, Quick Look, live updates
  UI/
    DesktopView.swift   wallpaper, stage, overlay host
    BarView.swift       waybar-style top bar
    Overlays.swift      launcher + keybinding help
```

### Floating workspaces

Each workspace is either **tiled** (dwindle) or **floating**. Toggle the current one with ⌘ ⇧ F, or pick
them in Settings → Workspaces; the choice is saved. On a floating workspace windows can overlap:

- ⌘-drag moves a window, ⌘-right-drag resizes it, or drag just outside a window's border to resize from that edge
- clicking a window raises it; with focus-follows-mouse, hovering raises it too (turn off
  "Raise on hover" in Settings to focus without raising)
- new windows open centered and cascade

The tiled arrangement is kept while a workspace floats, so switching back restores it, and each
window remembers its floating position for next time.

### Multiple displays

With more than one display, MacLucent opens a window on each, every one in native full screen on
its own Space, with its own bar and **its own workspaces 1–9**. What you do on one display never
changes another:

- ⌘ 1–9 (or clicking a number in a display's bar) switches that display's workspace.
  ⌘ ⇧ 1–9 moves the window to that workspace on the same display. ⌘ Tab cycles the display's own
  workspaces.
- ⌘ ←/→ (and ↑/↓) past the edge of a workspace moves focus to the display next to it.
  ⌘ ⇧ ← → past the edge moves the window there, onto the workspace that display is showing, and
  focus follows. (On a floating workspace those keys move the window around instead.)
- With focus-follows-mouse, moving the pointer onto another display focuses the window under it.
- When you unplug a display, its windows move to the same-numbered workspaces of another display
  and keep running. When you plug it back in, they go back. The session remembers each display's
  windows; if a display is missing at launch, its windows wait on the main display.
- `mlctl monitors`, `mlctl focusmonitor 2|l|r|+1`, `mlctl movetomonitor …`.

Turn it off in Settings → General → **Use all displays** (only the main display gets a window).
Full screen on every display needs macOS's "Displays have separate Spaces" (System Settings →
Desktop & Dock), which is on by default. Floating workspaces (Settings → Workspaces) apply to that
number on every display.

### Scratchpad

⌘ N (or launcher → **Scratchpad**) opens your notes: a sidebar of notes (title = first line,
newest first, with search) and an editor in the terminal font with light Markdown styling —
`#` headings, `-` bullets, `- [ ]` tasks (click the box to tick it; done items are dimmed and struck
through), `**bold**`, `` `code` ``, fenced code blocks, `>` quotes and clickable links. Notes autosave
as you type and are plain `.md` files in `~/.config/maclucent/notes/`, so any editor or sync tool can
use them. **New note** (or ⌘ ⇧ N inside the Scratchpad); hover a note to move it to the Trash.
The open note comes back with session restore.

### Files

⌘ E (or launcher → **Files**) is a folder tree for code: folders first, size and age, file-type icons,
and **git status** — modified files in yellow (`M`), untracked/added in green (`U`/`A`), ignored ones
dimmed, a `•` on folders that contain changes, and the branch (with ↑/↓ ahead/behind) in the bar.
It updates live as files change. It opens in the focused terminal's folder; `xdg-open <folder>` and
`mlctl dispatch launch files <folder>` open one anywhere.

- **Enter** / double-click: go into a folder; open Markdown in the viewer (below) and other text files in `$VISUAL`/`$EDITOR` (nano if unset —
  set it with `env = EDITOR, nvim` in maclucent.conf) in a terminal tile; other files like `xdg-open`
  (web pages, SVG and PDF in a browser tile, the rest in their Mac app). ⇧ Enter: default app.
- **⌫** enclosing folder · **→ / ←** expand/collapse in place · click the breadcrumbs to jump
- **Space** Quick Look · **F2** rename · **⌘ ⌫** or **⌦** move to the Trash · **⌘ ⇧ N** new folder ·
  **⌃ H** show hidden files
- **⌘ C** copies the selected files (paste into a terminal for quoted paths), **⌘ V** pastes copies
  into the selected folder; drag files out to other apps or in from Finder (⌥ copies)
- Right-click: open in editor / default app, Quick Look, terminal here, reveal in Finder, copy
  (relative) path, new file/folder, rename, duplicate, trash

The folder, hidden-files toggle and expanded folders come back with session restore.

### Markdown viewer

`xdg-open README.md` in a terminal, Enter on a `.md` file in Files, or `mlctl launch markdown <file>`
opens a Markdown file rendered GitHub-style in the theme's colours: headings, tables, task lists, code
blocks, images, links and `> [!NOTE]` callouts. From the launcher it opens the current project's README.

- It **re-renders live** when the file changes (keeping its place), so it works as a preview next to
  your editor
- Links to other Markdown files open in the same tile (**⌫** or **⌘ [** goes back, **⌘ ]** forward);
  web links open in a browser tile, other files like `xdg-open`
- **e** opens the file in `$EDITOR` in a terminal tile · **g** / **G** top/bottom · **j** / **k** scroll
- The open file comes back with session restore

### Claude

⌘ G (or launcher → **Claude**) is a chat with **Claude Code** in a tile — no terminal. It's only
offered when the `claude` CLI is installed, and uses your own login, `CLAUDE.md`, settings, tools and
MCP servers. It works in the focused terminal's (or Files tile's) folder; `mlctl dispatch launch
claude <folder>` opens one anywhere.

- Answers stream in as Markdown. Tool calls show as one line each (the command, file or pattern),
  with a diff for edits, the start of new files, the todo list, and a short preview of the output.
- When Claude wants to do something that needs your OK, a bar shows exactly what: **Allow** (1),
  **Always** — for this kind of action, for the rest of the conversation (2) — or **Deny** (3 / esc).
- **esc** stops the current turn; ↩ sends, ⇧↩ adds a line. You can send while Claude is working —
  the message waits for its turn.
- The header picks the model and what Claude may do without asking (ask before changes / accept
  edits / plan only / auto); the pencil starts a new conversation.
- When it finishes or needs you while you're on another workspace or app, you get a notification.
- Session restore brings the conversation back (Claude Code resumes it; the earlier messages are
  read from its own session file).
- The terminal button hands the conversation to a **Claude Code** tile (below) and closes the chat.

### Claude Code

⌘ ⇧G (or launcher → **Claude Code**) runs Claude Code's own terminal interface in a tile. It first
asks where: the focused terminal's or Files tile's folder (selected — just press ↩), your recent
Claude Code projects (↑↓ ↩), a field to filter them or type a path, and **Choose Folder…**. Files' right-click menu has **Open Claude Code Here**, and
`mlctl dispatch launch claude-code <folder>` opens one anywhere. Quitting Claude Code closes the
tile; session restore reopens it in the same folder and resumes the conversation.

### Claude Windows

⌘ ⇧C (or launcher → **Claude Windows**) opens a popup in the middle of the screen that
lists all open Claude and Claude Code windows, the one you used last at the top. Each row shows:

- the **folder** Claude works in (name, then the full path), its **git branch**, and which workspace
  the window is on;
- what it's doing: **Working** (and for how long), **Needs your OK** (outlined in yellow), **Idle**
  (and since when), **Finished · not seen** (Claude finished while you were in another window) or
  **Not started**;
- the conversation's topic (Claude Code's title) and your latest message;
- what Claude did last — a tool call such as `Edit  Sources/App.swift`, or the start of its answer;
- the model and how full its context is (`Opus 5.5 · 123k · 12% context` — yellow from 60 %, red
  from 85 %), and the tokens the whole session has used so far (hover for input / cache / output).

The footer totals today's Claude Code use across every session, open in MacLucent or not:
tokens, prompts you typed and sessions. These are token counts read from Claude Code's own
transcripts, not costs.

Windows that want you come first — "Needs your OK", then "Finished · not seen" — then the rest,
most recently used first.

↑/↓ select a row (the window you used before the current one is preselected); **Enter** or a
**double-click** switches to its workspace, focuses the window and closes the popup. A single click
focuses the window and keeps the popup open. Drag it by its header; Esc, ✕ or ⌘ ⇧C closes it. For Claude Code
windows the state comes from Claude Code's terminal title and its transcript, so "Needs your OK" is
a best guess there (a tool call that hasn't finished while Claude Code is idle).

**Search past conversations:** just start typing while the popup is open. Open windows that match
stay at the top; below them, **Past sessions** lists every Claude Code conversation that matches —
folder, branch, title, when it was last active and the line that matched, with your words
highlighted. It searches your prompts, Claude's replies and the files it changed. With nothing
typed, the five most recent closed conversations are listed. **Enter** (or a double-click) resumes
the selected one in a Claude Code window in its folder (or switches to its window if it's still
open); ⌫ edits the search, Esc clears it, a second Esc closes the popup. Claude Code keeps
conversations for 30 days unless you raise `cleanupPeriodDays` in `~/.claude/settings.json`.

While any Claude window is open, the top bar shows a ✨ next to the layout mode. It shows the number
of windows that want you — **yellow** if one needs your OK, the accent colour if one finished while
you were elsewhere — and is dimmed when nothing is waiting. A pulsing dot means a Claude is working.
Click it to open Claude Windows; hover for the details. The same number appears as a Dock badge.

### Ports

⌘ P (or launcher → **Ports**) lists what's listening on TCP ports — dev servers, databases, local
tools — refreshed every 2 s: port, whether it's localhost-only or open to the network, the process
and its command line, the folder it was started from, and how long it has been running. Per row:
**open** `http://localhost:PORT` in a browser tile (a new tab in an existing browser), **open a
terminal** in its folder, or **stop** it (SIGTERM, with a Force Stop offer if it doesn't quit).
↑/↓ select, Enter or double-click opens. Background app helpers and macOS services are hidden
unless you tick **Show all**. Sockets are found with libproc (no `lsof`); only your own processes
are visible.

### Scripting: mlctl, xdg-open, notify-send

MacLucent's terminals have a few Linux commands on `PATH` (from `MacLucent.app/Contents/Resources/bin`):

- **`mlctl`**, MacLucent's `hyprctl`: `mlctl dispatch workspace 3` (or just `mlctl workspace 3`), `dispatch exec 'npm run dev'`
  (a terminal tile running it, in the current folder), `dispatch launch browser http://localhost:3000`,
  `movefocus l`, `movetoworkspace 2`, `focusmonitor 2`, `killactive`, `fullscreen`, `togglefloating`, …;
  `clients`, `workspaces`, `monitors`, `activewindow` (`-j` for JSON). `mlctl help` lists everything.
- **`xdg-open`**: URLs and HTML/PDF/SVG files open in a browser tile, Markdown in the viewer, folders in a Files tile, other files in
  their Mac app.
- **`notify-send`** (`-u low|normal|critical`, `-t ms`, `-a app`): a notification in MacLucent's top-right
  corner; click it to jump to the terminal it came from. Programs can also notify with the escape
  sequences `OSC 9` and `OSC 777` (Claude Code, build tools, `printf '\e]9;done\a'`).
- **`wl-copy` / `wl-paste`**: the clipboard (programs can also copy with `OSC 52`, e.g. Neovim over ssh).
- Settings → Terminal → **GNU tools first** puts Homebrew's GNU coreutils/sed/grep (`brew install coreutils
  gnu-sed grep findutils`) ahead of the macOS tools in new terminals.

Each MacLucent instance listens on its own socket (`MACLUCENT_SOCKET` in its terminals); from outside
MacLucent, `mlctl` uses the running instance's `default.sock` in the user temp folder.

### Config file: maclucent.conf

`~/.config/maclucent/maclucent.conf` works like `hyprland.conf` for keybindings, startup commands,
window rules and environment. (Look and feel — gaps, borders, theme, fonts — stays in Settings.) It is
created with commented examples on first launch; **Settings → Config file → Edit…** opens it in a
terminal. Saving reloads it; problems show as a notification and in `mlctl reload`.

```ini
$editor = nvim
bind = MOD, G, exec, lazygit                 # MOD = MacLucent's modifier (⌘ or ⌥); also CMD ALT CTRL SHIFT
bind = MOD SHIFT, Z, run, open -a zoom.us    # run = background command, no tile
bind = CTRL ALT, B, launch, browser https://github.com
exec-once = [workspace 2; cwd ~/src/app] npm run dev        # terminal tile running a command
launch-once = [workspace 2 silent] browser http://localhost:3000
run-once = ~/bin/start-agent.sh              # background; output in ~/Library/Logs/MacLucent/run.log
windowrule = workspace 3 silent, app:containers
env = EDITOR, $editor
source = ~/.config/maclucent/local.conf
```

Bind dispatchers are `mlctl dispatch`'s (see `mlctl help`); your bindings take precedence over
MacLucent's own and are listed in the ⌘/ sheet and by `mlctl binds`. `silent` opens on that workspace
without switching to it. Startup lines run once per launch — with "Restore windows on launch" on,
they open in addition to the restored windows.

### Themes

MacLucent uses **the same themes as the Lucent Hyprland config** — the `*.theme` files
from `../lucent/config/hypr/themes`, copied into `Resources/Themes` by `scripts/sync-themes.sh`
(run automatically by the build when the sibling repo is present). Pick one in **Settings → Theme**
(a card per theme) or from the launcher: **⌘ D → Themes…** — type to filter, ↑/↓ previews live,
Enter keeps it, Esc puts the old one back.

A theme recolours everything at once, mapped like on Hyprland: the focused border is the
`mauve → blue` gradient, unfocused borders `border` or `surface0`, highlights `mauve`, and the
terminal's 16 colours, cursor and selection follow foot's mapping. `terminal = <theme>` gives a
theme another theme's terminal (Lucent Light's dark terminal), light themes switch the app to light
appearance and an opaque terminal, and the built-in wallpaper is drawn from the theme. Extra
themes in `~/.config/maclucent/themes/*.theme` are picked up too (same format).

### Session restore

When you quit (and every 15 seconds while running), MacLucent saves your session to
`~/.config/maclucent/session.json`: each workspace's tiling layout (split directions and sizes),
floating window positions, terminal folders, browser tabs (and the selected tab), Settings/Stats
windows, the focused window and the current workspace (with several displays, per display). On launch it's rebuilt exactly. Terminals
reopen in their folder with a fresh shell — running programs can't be restored. Turn it off in
Settings → General → **Restore windows on launch**. (Scripted test runs — `ML_BACKGROUND`,
`--snapshot` — never read or write the session; `ML_SESSION_FILE=<path>` points at another file.)

### Settings

⌘ , (or the launcher) opens the Settings app: floating workspaces, gaps, border size and colors, rounding, shadow,
inactive dimming, window opacity (terminals and every built-in app), terminal font, blur, animation speeds, browser home page and
search URL, and the wallpaper. Changes apply live and are saved to
`~/.config/maclucent/settings.json` (hand-editable; unknown or missing keys are ignored).

### Stats

⌘ I (or launcher → **Stats**) opens a live dashboard, refreshed every second: MacLucent's version,
git commit and uptime; CPU and memory of MacLucent itself and of the shells in its terminals
(including everything they started), with 60-second sparklines (hover for values); system CPU,
memory, disk and load; per-workspace window counts and modes; and per-terminal process counts.
WebKit's web-content processes run outside MacLucent's process tree, so browser page memory
isn't included in the MacLucent figures.

### Adding a new app

An app is **one file plus one registry entry** — no other framework code changes.

1. Create a class conforming to `TileApp` (`Apps/TileApp.swift`): provide `view`, `title`,
   `symbolName`, `focus()` and `shutdown()`. Optional hooks: `handleKey` (app shortcuts),
   `requestClose` (custom ⌘W, e.g. closing a tab), and `sessionState` (a `JSONValue` to save;
   return nil to opt out of session restore).
2. Add an `AppDescriptor` to `AppRegistry.apps`:

   ```swift
   AppDescriptor(id: "notes", name: "Notes", symbolName: "note.text", shortcut: .key("N"),
                 make: { _ in NotesApp() },
                 restore: { _, state in NotesApp(text: state["text"]?.string ?? "") })
   ```

From the descriptor the app automatically gets: a launcher entry, its keyboard shortcut (with the
⌘/⌥ modifier), a row in the ⌘/ help sheet and the File menu, single-instance behaviour
(`singleInstance: true`), counting in Stats, and session restore (`restore` defaults to `make`).
Shortcuts must not clash with the window-manager keys (D, W, F, J, Tab, digits, arrows).
Apps can read `Config.shared` and observe `.configDidChange` to react to settings changes.

### Customising

- Wallpaper: choose one in Settings, or put an image at `~/.config/maclucent/wallpaper.png`.
- Fonts: MacLucent ships with **JetBrains Mono**, **JetBrainsMono Nerd Font Mono** (with the
  icon glyphs prompt themes like Starship/Powerlevel use), **Fira Code**, **Cascadia Code** and
  **Hack** (in `Resources/Fonts`, registered for the app only — nothing is installed system-wide;
  each family's license is alongside it: SIL OFL 1.1, or MIT for Hack / Nerd Fonts patches).
  Pick one in Settings → Terminal → Font; "Automatic" uses JetBrainsMono Nerd Font Mono. Any
  monospaced font installed on the Mac is listed too.
- Shell: bash — Homebrew's (`/opt/homebrew/bin/bash`) if installed, otherwise `/bin/bash` — even
  when your login shell is zsh. Each terminal starts through a small MacLucent startup file that runs
  `/etc/profile`, then your `~/.bash_profile` (or `.bash_login` / `.profile`), or — if you have
  none — your `~/.bashrc` (a login shell never reads `.bashrc` on its own), and finally adds MacLucent's
  folder-tracking hook to your `PROMPT_COMMAND`.

### Performance notes

- SwiftTerm is pinned to **1.10.1** (CoreGraphics renderer on the normal AppKit display cycle).
  The 1.99.x pre-releases add an off-main render loop that stalled 150–300 ms on real typing;
  1.11–1.20 need the Metal toolchain (`xcodebuild -downloadComponent MetalToolchain`) to build.
- Live blur is off by default; `ML_BLUR=1` turns on NSVisualEffectView blur behind terminals and the bar.
- SwiftTerm 1.10.1 treats every `CSI … u` as "restore cursor", which broke kitty-keyboard-aware
  TUIs such as Claude Code (redraws landed at the top of the window). `TerminalOutputFilter`
  strips those sequences from shell output; `ML_PTY_LOG=<file>` records raw output for debugging.
- `ML_BACKGROUND=1` launches without taking keyboard focus (for scripted test runs).
- `ML_LATENCY_LOG=1` logs per-keystroke latency (deliver / echo / drawn) to
  `~/Library/Logs/MacLucent/latency.log`; `--bench-typing` runs a synthetic typing benchmark
  (`ML_BENCH_INTERVAL` sets the gap between keys).

### Debug flags

`--windowed`, `--open terminal,browser`, `--workspace N`, `--launcher`, `--help-overlay`,
`--type 'cmd\n'` (types into all terminals), `--snapshot out.png` (renders the desktop and quits),
`--no-confirm-quit`.

## License

MIT — see [LICENSE](LICENSE). The bundled fonts in `Resources/Fonts` keep their own licenses
(SIL Open Font License 1.1, or MIT for Hack and the Nerd Fonts patches), included alongside them.
