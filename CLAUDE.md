# CLAUDE.md — MacLucent

MacLucent is a native macOS app (Swift/AppKit, no Xcode project — SwiftPM + a build script)
that gives a **Hyprland-style tiling workspace** inside one full-screen window: workspaces,
dwindle tiling, gaps/rounded/gradient borders, a waybar-like top bar, and tiled apps
(bash terminals, a tabbed WebKit browser, Settings, Stats). It is "Lucent for the Mac" — the
macOS counterpart of the user's **Lucent Hyprland config** project. Renamed from *Lucent* (2026-11-14, user: separates it from the Hyprland project but stays similar); before that *mac-lucent*. Theme code keeps the `Lucent` prefix (`LucentTheme`, "Lucent themes") because those are the Hyprland project's themes.

The README covers user-facing features and keybindings; this file covers how to work on it.

## Build, run, ship

```bash
./scripts/build-app.sh            # release → build/MacLucent.app (debug: ./scripts/build-app.sh debug)
open build/MacLucent.app          # native full screen (own Space); --windowed / --borderless also exist
```

- After every change: **rebuild `build/MacLucent.app`** so the user can just relaunch it.
- The build script stamps the git commit (`MLGitCommit`, "(modified)" if dirty) and SwiftTerm
  version into Info.plist — Stats shows them. Rebuild after committing so it shows the clean hash.
- Ad-hoc signed with a stable designated requirement (bundle id) in `scripts/build-app.sh`.
- Release: `./scripts/package.sh` → `build/MacLucent-<date>-<commit>.dmg` (app + Applications
  link, no installer). Signs a copy in `build/package` with the Developer ID, hardened runtime and
  `Lucent.entitlements`; notarizes and staples the app, then the DMG (notarytool profile
  `shoji-notary`, shared with ../shoji). The dev build keeps its ad-hoc signature.
- Website: `web/` (end users only, no developer content), published to https://maclucent.pbcs.io
  by `./scripts/deploy-web.sh` (S3 `maclucent-downloads-<account>` behind CloudFront; needs
  `aws login`). `deploy-cdn.sh` set up the certificate/distribution/DNS once. Copies of shoji's.
- MIT license (`LICENSE`, shipped as `Contents/Resources/LICENSE.txt`).
- Remote: `git@github.com:paulbeavers/MacLucent.git` (SSH works). **Don't rename the remote.**
- Bundle ID stays `dev.maclucent.mac-lucent` (changing it would drop browser cookies/logins).
  Swift module/target stays `MacLucent`; SwiftPM product is `lucent`.

## Architecture (Sources/MacLucent)

| File | Role |
|---|---|
| `main.swift`, `AppDelegate.swift` | Window setup (native full screen default), menus, full-screen title-bar hiding, autosave timer, debug flags |
| `Core/WindowManager.swift` | The "compositor": workspaces, `Monitor`s (one window per display), focus, keybindings (local NSEvent monitor), animations, floating drags |
| `Core/LayoutTree.swift` | Dwindle binary tree: insert/remove/swap/resize, geometry, neighbour search |
| `Core/Workspace.swift` | Workspace model (tiled/floating mode) + view (gap-drag resize, floating edge resize, empty hint) |
| `Core/TileWindow.swift` | Window decoration: gradient border, rounding, shadow, dim |
| `Core/Config.swift` | All settings (hyprland.conf-like), persistence to `~/.config/maclucent/settings.json`, legacy-folder migration |
| `Core/Session.swift` | Session save/restore (`session.json`), app-agnostic |
| `Core/ControlServer.swift`, `Core/Control.swift` | Control socket (`<user temp>/maclucent/<pid>.sock`, `default.sock` link for the main instance) and the `mlctl` commands/dispatchers |
| `Core/UserConfig.swift` | `maclucent.conf` (hyprland.conf-style): bind / exec-once / launch-once / run-once / windowrule / env / source / `$vars`; parser, file watcher, template |
| `UI/Notifications.swift` | `Notifier` + toast stack (notify-send, OSC 9/777); timeouts count only while the app is active |
| `Sources/mlctl/` | Separate Foundation-only target; busybox-style also `xdg-open`, `notify-send`, `wl-copy`, `wl-paste` (links in `Contents/Resources/bin`, appended to PATH by the bash startup file) |
| `Core/BundledFonts.swift` | Registers fonts in `Resources/Fonts` for the process |
| `Core/Themes.swift`, `UI/ThemePicker.swift` | Lucent `*.theme` parser, `Palette` (19 roles), theme library; Settings grid + launcher picker |
| `Apps/TileApp.swift` | **`TileApp` protocol, `AppDescriptor`, `AppRegistry`, `AppShortcut`, `JSONValue`** |
| `Apps/TerminalApp.swift` / `TerminalCompat.swift` | SwiftTerm terminal running bash; PTY output filter |
| `Apps/BrowserApp.swift` | Tabbed WKWebView browser (`BrowserTab`, `TabBarView`) |
| `Apps/SettingsApp.swift`, `Apps/StatsApp.swift`, `Apps/SystemStats.swift` | Settings UI; Stats dashboard + samplers |
| `Apps/ScratchpadApp.swift`, `Apps/NotesStore.swift` | Scratchpad: Markdown notes as files in `~/.config/maclucent/notes` (`MarkdownStyler`, click-to-toggle tasks) |
| `Apps/ClaudeApp.swift`, `Apps/ClaudeSession.swift` | Claude tile: chat UI (`ChatEntry`, `ChatInputView`, permission bar) over `ClaudeProcess` (Claude Code in stream-json mode), `ClaudeCLI` detection, `ClaudeHistory` (resume), `ChatMarkdown` |
| `Apps/ClaudeActivity.swift`, `UI/ClaudePanel.swift` | Claude Windows panel: `ClaudeActivityReporting` (both Claude tiles), `ClaudeTranscript` (cached jsonl tail), `ClaudePanelView` / `ClaudeWindowRow` |
| `Apps/ClaudeSessionIndex.swift` | Past-conversation search: `PastSession` (folder, branch, title, prompts/replies/changed files), incremental background index |
| `Apps/ClaudeUsage.swift` | Token usage from all transcripts (`TokenCount`, `DayUsage`), incremental background scan |
| `Apps/ClaudeCodeApp.swift` | Claude Code tile: start screen (`RecentFolder` from `~/.claude/projects`, `FolderRow`), then a hosted `TerminalApp` running `claude` |
| `Apps/FilesApp.swift` | Files: NSOutlineView folder tree (`FileNode`), `GitStatus` (porcelain), FSEvents live updates, Quick Look, `PathBar` breadcrumbs |
| `Apps/MarkdownApp.swift`, `Apps/MarkdownHTML.swift` | Markdown viewer: WKWebView over the `mlmd:` scheme handler, live reload; own GFM → HTML converter |
| `Apps/PortsApp.swift`, `Apps/PortScanner.swift` | Ports: listening TCP sockets via libproc (`isDev` filter), open/terminal/stop actions |
| `Apps/ContainersApp.swift`, `Apps/DockerClient.swift` | Containers (Docker containers + images); Docker Engine API client over the Unix socket |
| `VM/VMLibrary.swift` | VMs on disk (`VMConfig`, `CloudImage` catalogue), image download/unpack, APFS-clone disks, cloud-init seed ISO, IP lookup in dhcpd_leases |
| `VM/QCOW2.swift` | QCOW2 → sparse raw converter (zlib clusters via Compression) — no qemu-img dependency |
| `VM/VMManager.swift` | `VMInstance` (VZVirtualMachine, console pipes + history, start/stop) and `VMManager.shared` |
| `VM/MachinesApp.swift`, `VM/VMConsoleApp.swift` | Machines list/New VM form; serial-console terminal tile |
| `UI/` | Desktop (wallpaper, stage, overlays), bar, launcher + help overlays |
| `LatencyProbe.swift`, `TypingBenchmark.swift` | Debug-only typing latency tools |

### Adding an app = one file + one registry entry
Conform to `TileApp` (view, title, symbolName, focus, shutdown; optional handleKey,
requestClose, sessionState) and add an `AppDescriptor` to `AppRegistry.apps` (id, name, symbol,
`shortcut: .key("X")`, `make`, optional `restore`, `singleInstance`). Launcher, shortcut, help
sheet, File menu, empty-workspace hint, Stats counts and session restore all derive from it.
Don't add per-app `switch` statements elsewhere. App shortcuts must not clash with WM keys
(D W F J Tab, digits, arrows).

### Conventions
- Everything is `@MainActor`; AppKit callbacks/KVO/timers wrap in `MainActor.assumeIsolated`.
- Coordinates: workspace/tile views are flipped (y down).
- Colors come from `Config.shared.palette` (the active theme's 19 Lucent roles; `accent` = mauve,
  the highlight role). Theme and settings changes post `.configDidChange` — every view that reads
  colours must recolour on it (`refreshColors`/`applyColors` pattern; Settings rebuilds its form).
  Never hard-code colours; use `c.appearance` instead of `.darkAqua` (light themes exist).
- **Themes are shared with the sibling repo `../lucent` (the Hyprland config).** Its
  `config/hypr/themes/*.theme` is the source of truth; `scripts/sync-themes.sh` copies them into
  `Resources/Themes` (build does this). Mapping mirrors `theme.sh`/`theme.lua`: focused border
  mauve→blue 45°, unfocused `border`/surface0, terminal = foot's ANSI mapping, `terminal` key =
  another theme's terminal palette, light themes → opaque terminal and no black dimming.
- Shortcuts use `Config.shared.mod` (⌘ or ⌥, user setting), never hard-coded `.command`;
  display strings written with "⌘" go through `Config.shortcut()` / `modSymbol`.
- Swift 6.4 toolchain, Swift 5.9 language mode; keep the build warning-free.

## Decisions you must not undo (and why)

- **SwiftTerm pinned to exactly 1.10.1.** 1.99.x (pre-2.0) has an off-main render loop that
  stalled 150–300 ms on real typing; 1.11–1.20 need the Metal toolchain (not installed:
  `xcodebuild -downloadComponent MetalToolchain`). 1.10.1 = CoreGraphics renderer, fast.
- **`TerminalOutputFilter`** strips `CSI ? u` / `CSI > n u` / `CSI < u` / `CSI = n u` from PTY
  output: SwiftTerm 1.10.1 treats every `CSI … u` as restore-cursor, which made Claude Code's
  prompts redraw at the top of the window. Handles sequences split across reads.
- **bash starts via MacLucent's rc file**, not `--login`: `bash --rcfile <tmp>/lucent-bash-startup.sh -i`
  (written by `TerminalApp.startupFile`). It sources /etc/profile, then ~/.bash_profile /
  .bash_login / .profile, else ~/.bashrc (the user has only a ~/.bashrc — the Lucent Mac bash setup —
  and zsh as login shell; a plain login bash skipped it and looked bare), then prepends
  `__lucent_osc7` to PROMPT_COMMAND (passing PROMPT_COMMAND via env was overwritten by the user's
  rc). Don't edit the user's dotfiles to fix shell setup.
- **Window operations (`CSI Ps;… t`, XTWINOPS) never reach SwiftTerm.** In this build its
  `windowCommand` traps with "unexpected enum case" (Neovim sends `CSI 22;0;0t` at startup — it
  crashed MacLucent). `TerminalOutputFilter` removes them and `LucentTerminalView.answerWindowOp`
  answers the size queries (14/15/16/18/19, 20/21 empty); move/resize/title-stack are ignored.
- **Terminal copy/paste is MacLucent's** (`LucentTerminalView`, overriding SwiftTerm 1.10.1's):
  paste sends line breaks as CR (SwiftTerm pasted raw LF = ^J, which nano/pico treat as
  "justify" — multi-line pastes lost their newlines), strips `ESC[201~` inside bracketed pastes,
  pastes Finder files as quoted paths; copy trims trailing blanks. Shift-drag (and Option-drag
  when ⌥ isn't the modifier) selects even when a program has mouse reporting on — SwiftTerm's
  mouse handlers are `public`, not `open`, so a local monitor turns `allowMouseReporting` off
  for that gesture. Right-click menu: Copy / Paste / Select All.
- **Scroll wheel in full-screen programs is MacLucent's** (`LucentTerminalView.handleWheel`, local
  `.scrollWheel` monitor — SwiftTerm's `scrollWheel` is `public`, not `open`). SwiftTerm 1.10.1 only
  scrolls its own scrollback, so the alternate screen didn't scroll at all — Claude Code (it runs on
  the alternate screen with SGR mouse reporting `?1000/1002/1003/1006` and scrolls its transcript on
  wheel buttons 64/65) and vim `mouse=a`, htop, less, man. Mouse reporting on → wheel events to the
  program (`encodeButton`/`sendEvent`); alternate screen without it → ↑/↓ keys (xterm alternate
  scroll); normal screen or Shift+scroll → SwiftTerm's scrollback. Trackpad deltas are accumulated
  per cell height.
  **Find the terminal with `LucentTerminalView.terminal(under:)`** (both the wheel and the
  selection monitors): `contentView.hitTest` takes the point in its *superview's* (window)
  coordinates. Converting into the flipped content view first mirrored it vertically — the wheel
  scrolled the tile above/below or nothing, and resizing changed which (user: "does not always work",
  "scrolls in the wrong window"; 5/20 points right before, 20/20 after in a four-pane test).
- **macOS window restoration is off** (`ApplePersistenceIgnoreState`, `isRestorable = false`):
  MacLucent restores its own session, and after a crash macOS otherwise blocks the next launch with
  a modal "reopen windows?" alert (it froze a test instance on the user's screen).
- **Terminal scroller hidden**; terminal tint only fills the padding ring (no double alpha).
- **Terminal opacity needs `layer.backgroundColor = nil`** (in `TerminalApp.applyTheme(to:)`): SwiftTerm
  1.10.1 sets its layer to the system text background (opaque black) once at setup and never updates
  it, so the wallpaper never showed through — the opacity slider only changed the shade of grey
  (user report). Its `draw` already fills with the translucent `nativeBackgroundColor`.
  The same setting (Settings → "Window opacity", still stored as `terminalOpacity`) applies to every
  built-in app (user asked): app backgrounds/toolbars use `Config.tileBackground(_:)`; use it for
  new apps' backgrounds too. Web pages stay opaque; the Markdown page's CSS background is transparent.
  The bar's tint follows it as well (`BarView.tint`; lighter in the same proportion with blur on).
- **Split borders are dragged in `WindowManager`'s local event monitor** (`beginSplitDrag` /
  `continueSplitDrag`), not by `WorkspaceView`'s mouseDown: AppKit's routing to the view behind the
  tiles stopped delivering those drags (user: "any horizontal resize does not work — it used to").
  The monitor sees every event first, so it works whatever is under the pointer. The grab zone
  (`LayoutTree` divider rects) covers the gap plus 5 px into each tile, so grabbing a border works;
  the resize cursor is set (deferred) from the mouse-moved monitor. Symptom before the fix: in a
  four-pane dwindle layout only the root (left) vertical border could be dragged; nested borders
  (the horizontal one, and the vertical one between the bottom-right tiles) ignored the mouse.
  Verified after the fix: every border in a four-pane layout drags from its middle, near its ends,
  and on a tile's own border (9/9 in the test below).
- **Testing drags:** synthetic events sent with `NSApp.sendEvent` reach the local event monitors
  (so split and floating drags can be tested end to end) but are NOT routed to a view's
  `mouseDragged`. In a multi-border test, re-read `ws.tree.dividers` before each drag — every drag
  relayouts and moves the other borders, so rects captured up front go stale and the next grab
  misses (that produced false failures once). Pattern: launch 3 extra terminals (4 panes), then for
  each divider index send leftMouseDown / leftMouseDragged×4 / leftMouseUp and check `node.ratio`.
- **Overlays on top of app content must not take mouse events.** AppKit hit-tests views even at
  `alphaValue` 0: `TileWindow`'s inactive-dim view covered every tile and swallowed mouse-wheel
  scrolling (trackpad and Page Up/Down still worked, which hid it). It is now a
  `PassthroughView` (`hitTest` → nil); use that for any purely visual overlay. To debug input
  routing, check `window.contentView?.hitTest(pointInWindow)` — it should be the app's own view.
- **Ports app** (`Mod+P`): `PortScanner` walks every PID with libproc (`proc_listpids` →
  `PROC_PIDLISTFDS` → `proc_pidfdinfo(PROC_PIDFDSOCKETINFO)`, TCP sockets in `TSI_S_LISTEN`); no
  `lsof` subprocess. Only the user's own processes are visible (fine — those are the ones they
  can stop). Full scan < 0.1 s, refreshed every 2 s only while the tile is on screen. IPv4/IPv6
  sockets for the same pid+port merge into one row ("*" > "localhost" > address). Default filter
  is `ListeningPort.isDev`: working directory ≠ "/" (app helpers and macOS services run from "/")
  or a name in `devTools`; everything else is behind "Show all" — on this Mac that hides
  ControlCenter/AirPlay, rapportd, Adobe/Creative Cloud helpers and VS Code's helper. Add tools to
  `devTools` rather than loosening the folder rule. Actions use `WindowManager.openURL` (new tab in
  an existing browser, else a browser tile) and `openTerminal(in:)`; Stop = SIGTERM, then an
  NSAlert offering SIGKILL.
- **Machines / Linux VMs** (`Mod+M`, Apple Virtualization.framework — chosen over QEMU; user
  said "use apple with cloud images"). Images (`CloudImage.all`, picked in the New VM form):
  Debian 13/12 (tar.xz with `disk.raw`), Ubuntu 26.04/24.04/26.10, Fedora (latest, resolved
  from releases.json), Rocky 10, AlmaLinux 10 (the 9s were dropped — user decision), Alpine (latest, resolved from the
  latest-stable listing) — all QCOW2, converted by `QCOW2.swift` (zstd/backing files/extended
  L2 unsupported). Raw images are cached in `vms/images/<id>.raw`; each VM's `disk.img` is an
  APFS clone, truncated up to its size (cloud-init grows the partition). Don't offer interim
  Ubuntu releases past EOL (25.10 ended July 2026). EFI boot loader + variable store, generic platform
  with a persisted machine id, NAT network with a persisted MAC, virtio console = hvc0.
  - App must be signed with `Resources/Lucent.entitlements` (`com.apple.security.virtualization`)
    — `build-app.sh` does it; an unsigned `swift run` binary can't start VMs.
  - cloud-init NoCloud seed (`hdiutil makehybrid … cidata`): user = Mac username, NOPASSWD sudo
    rule (no `groups:` — sudo vs wheel differs per distro), `~/.ssh/*.pub` keys, autologin on
    hvc0 (systemd drop-in for serial-getty; Alpine/busybox: inittab `getty -n -l` + `packages:
    [bash, sudo]`; Alpine's user gets `hashed_passwd: "*"` instead of `lock_passwd` — its
    OpenSSH has no PAM and refuses even key logins for a locked "!" account), and `network-config` with
    `dhcp-identifier: mac` — systemd-networkd sends a DUID by default, so the lease in
    `/var/db/dhcpd_leases` didn't carry the MAC and the IP wasn't found (hostname = fallback).
  - Serial consoles have no window-size signalling: `/etc/profile.d/lucent-console.sh` sends
    `CSI 18 t` before each prompt on hvc0 and `stty`s the answer (the console tile answers via
    `TerminalView.answerWindowOp`, shared with LucentTerminalView). The `read` **must keep
    `-t 1`**: without it the prompt hung forever whenever no console tile was open to answer
    (Ubuntu/Rocky never showed a prompt; Debian 12 took 144 s).
  - Downloads and "latest" lookups go through `VMLibrary.retrying` (a dropped connection once
    failed Fedora's releases.json fetch).
  - All 9 images boot, get an IP, ssh + sudo and stop cleanly; the console prompt (≈ 6–20 s) was
    re-verified after the `-t 1` fix on all but Ubuntu 26.04/26.10 (same setup as 24.04).
  - VMs belong to `VMManager`, not tiles: closing the console tile leaves the VM running; Enter
    in a stopped VM's console starts it. Console tiles aren't session-restored; VMs don't
    survive a quit.
  - Quit with VMs running → `.terminateLater` + `stopAll` (ACPI request, force off after 15 s).
    **VM timers must be added in `.common` run-loop mode**: during `.terminateLater` AppKit runs
    the loop in modal-panel mode, a default-mode timer never fired and MacLucent hung with Quit
    greyed out.
  - SSH button (key icon) opens a terminal tile running `ssh` with a separate known_hosts in
    the VMs folder (recreated VMs reuse IPs). Console icon = serial console (no network needed).
  - Measured: boot to logged-in prompt ≈ 6 s; clean shutdown ≈ 3 s (longer during first-boot
    cloud-init).
- **Files app** (`Mod+E`, Hyprland's usual file-manager key; not single-instance). Enter goes *into*
  a folder (it becomes the root; ⌫ goes up and reselects it), → expands inline; text files open in
  `${VISUAL:-${EDITOR:-nano}}` in a terminal tile (`isTextFile`: extension list first — `.ts` is
  MPEG-TS to UTType — then UTType, then a NUL sniff). Paths are canonicalised with `realpath`
  (`FilesApp.canonical`): FSEvents and git report `/private/tmp`, and URL's own resolver strips
  `/private`, so lookups missed. Reloads diff by name and keep `FileNode` objects, which keeps
  expansion/selection. git runs with `GIT_OPTIONAL_LOCKS=0` — otherwise `status` rewrites the index,
  whose FSEvent triggers another status (loop); `/usr/bin/git` is used only when developer tools
  exist (the shim pops an install dialog). When the repo top is above the root, `<top>/.git` is
  watched too so commits refresh the marks. Trash uses `NSWorkspace.recycle` (no modal). Apps take
  an argument via `AppDescriptor.open(wm, argument, cwd)` (`mlctl dispatch launch files <dir>`,
  `launch-once`); `xdg-open <folder>` opens Files instead of Finder. Test with a scratch git repo;
  background test windows aren't key, so synthetic arrow keys don't reach the outline (call
  `expandItem` directly); never Quick Look in a background test (panel on the user's screen).
- **Claude tile** (`Mod+G`; user asked for "a claude window that does not require the terminal",
  only when Claude Code is installed → `AppDescriptor.isAvailable`, and `AppRegistry.available` is
  what the launcher/shortcuts/menu/help/hint/`mlctl apps` list). Runs `claude -p --input-format
  stream-json --output-format stream-json --verbose --include-partial-messages
  --permission-prompt-tool stdio` (the Agent SDK's control protocol): permission prompts arrive as
  `control_request`/`can_use_tool` and are answered with `control_response` `{behavior: allow,
  updatedInput}` (+ `updatedPermissions` = the request's `permission_suggestions` for "Always") or
  `{behavior: deny, message}`; esc = `control_request` `interrupt`. Permission mode changes live via
  `set_permission_mode`; `set_model` got no reply, so a model change restarts the process with
  `--resume` before the next message. Text streams from `stream_event` deltas; tool calls come from
  the full `assistant` events, results from `user` events; `parent_tool_use_id` set = subagent
  traffic (hidden). `AskUserQuestion` is disallowed (no picker; Claude asks in text). The process
  gets the terminals' environment (mlctl on PATH) minus `CLAUDECODE`/`CLAUDE_CODE_ENTRYPOINT`, and
  starts on the first message. Restored tiles read earlier messages from
  `~/.claude/projects/*/<session>.jsonl` (Claude Code's internal format — parse leniently). Test with
  `--model haiku` in a scratch folder from a `runDebugArguments` hook (`app.input.string = …;
  app.submit()`, answer prompts with `app.handleKey("1")`); it spends the user's Claude usage, so
  keep tests small. Background windows aren't active, so "finished"/"needs your OK" notifications
  fire in tests.
- **Claude Code tile** (`claude-code`, `Mod+⇧G` — first Shift shortcut: `AppShortcut.shiftKey`, matched
  for `[mod, .shift]` before the WM's Shift bindings; user asked for "claude code windows" next to the
  chat tile). Wraps a `TerminalApp(directory:run:)` — `bash --rcfile <startup> -i -c "claude …"`, so
  PATH/env match terminals with no typed command echo; normal exit (0/130) closes the tile, other
  statuses wait for Enter. Tiles that host a terminal return it from `TileApp.hostedTerminal` (used for
  the focused folder, `mlctl` tokens/notifications, `clients` directory, Stats) and set
  `TerminalApp.owner` so OSC 9 notifications lead to the outer tile. A new tile always shows the start
  screen (user: "always show the picker" — starting straight in the focused folder left no way to pick
  another): `focusedProjectDirectory` first and selected ("current folder"), then recent folders (first
  `cwd` in each project's newest jsonl). Files' menu / `mlctl … <folder>` / restore skip it. Each tile passes `--session-id <uuid>` and restores with
  `--resume` (only if the jsonl exists — none is written before the first message); `/clear` starts a
  new id that we don't track, so restore then resumes the pre-clear conversation. The chat tile's
  terminal button hands its session over (`--resume`) and closes itself so two processes never write
  one session. Terminals now drop `CLAUDECODE`/`CLAUDE_CODE_ENTRYPOINT` from the environment.
  Testing launches only the TUI (no message → no usage); a new folder shows Claude's trust prompt.
- **Claude Windows panel** (`claude-windows`, `Mod+⇧C`, an `action` registry entry; user: "finding the
  window I was in before" is their biggest problem with Claude — **the folder must be prominent**). A
  `ClaudePanelView` in `DesktopView` (above stage and bar, below toasts/overlays), pinned across
  workspaces, never key. **Opaque, up to 640 wide, opens centred** (user: translucent was "too hard to
  read", wanted it bigger in the middle); Enter/double-click focuses and closes it, single click focuses
  and keeps it; while shown, `WindowManager.handleKey` hands it unmodified ↑/↓/Enter/Esc
  (`ClaudePanelView.handleKey`) — they don't reach the focused tile then. `WindowManager.window(at:)`/`divider(at:)` ignore points over it, so
  focus-follows-mouse and split drags don't act on the tile beneath. Rows: tiles whose app conforms
  to `ClaudeActivityReporting` (no per-app switch), ordered by `TileWindow.lastUsed` — focus counts
  only after 2 s, because focus-follows-mouse passes over tiles on the way to the panel; the order is
  frozen while the pointer is inside it. Refreshes every 1 s while shown and on `updateBar`. The
  preselected row is the most recent window other than the focused one. Only the selection gets a
  background (user found two highlighted rows confusing); the focused tile shows "· current".
  Also per row (user asked for these three): **git branch** (`GitHead` reads `.git/HEAD` up the folder
  tree, worktree `gitdir:` files too — no subprocess); **model + context** from the transcript's last
  main-chain assistant `usage` (input + cache creation + cache read + output; window 1M for current
  models, 200k for Claude 3.x / Opus 4–4.5 / Sonnet 4–4.5 / Haiku 4.5 per the platform docs, 1M if
  usage exceeds it); **"Finished · not seen"** = idle, has a prompt, and the last message is newer than
  `TileWindow.lastSeen` (focused while MacLucent is active; starts at creation so restored tiles
  aren't flagged). Sort: needs-OK, then not-seen, then `lastUsed`. Claude
  Code state comes from its OSC title — `✳ Topic` idle, `◐`/`◑ Topic` working (checked with Claude
  Code 2.1.353 in a pty) — plus the transcript tail: a `tool_use` without `tool_result` while idle =
  "Needs your OK" (not verified live: the user's permission settings auto-allow edits). Times come
  from the messages' `timestamp`, not the file date (`--resume` appends bookkeeping lines). A drag
  moves it for that showing only; it isn't session-restored.
  **Bar indicator** (`ClaudeIndicator` in `BarView`, left of the mode label; user chose a dim icon
  when nothing waits + a pulsing working dot): count = needs-OK + not-seen (yellow / accent), click
  toggles the popup, also the Dock badge. Both it and the popup use `WindowManager.claudeWindows()`
  and are fed by one 1 s `.common`-mode timer (`claudeTick`, also called from `updateBar`) — the
  popup has no timer of its own. Hidden when no Claude tiles exist.
  **Usage** (`ClaudeUsage`; user chose the popup for it — row: "2.4M this session", footer: today's
  tokens · prompts · sessions; a Stats chart is the planned next step). Tokens, never money (a
  subscription has no per-token bill). Claude Code writes a reply once per content block with the
  same `message.id` and identical `usage` — count each id once (per file for session totals,
  globally for days, since forks/resumes can repeat lines). Subagents are in
  `<session>/subagents/*.jsonl` and count. Prompts = main-chain user text that isn't `<…>`/interrupt.
  Files are read incrementally (offset to the last newline) on a background queue, at most every 3 s
  while the popup is shown; only files modified today + the open sessions are scanned. Verified
  against an independent Python count (session and today, exact apart from replies written between
  the runs).
  **Search** (user picked "search past sessions + resume" and chose the popup over a separate tile).
  Typing goes to the popup (WM passes unmodified *and Shift* keys while it's shown; ⌫ edits, Esc
  clears then closes, Tab/←/→ swallowed). Open windows are filtered (folder/branch/topic/prompt/
  action, else their whole indexed conversation); below, `ClaudeSessionIndex.search` lists sessions
  not open — all words must match folder/branch/title/text; snippet = newest text with the most
  words. Empty query → 5 most recent closed sessions ("RECENT SESSIONS"). Index = main-chain
  prompts, assistant text, and Edit/Write/MultiEdit/NotebookEdit paths (no tool output — it drowned
  matches; no Read paths); title = `ai-title` line, `custom-title` wins. Built incrementally on a
  background queue (force on popup open, then ≤ every 5 s); measured 1.2 s for all 22 sessions
  (~190 MB), searches < 10 ms. Enter → `WindowManager.resumeClaudeSession`: focus the open window
  with that transcript, else a Claude Code tile `ClaudeCodeApp(cwd:session:)` — **must start in
  the session's own `cwd`** (`claude --resume` only finds sessions of the current project); a
  missing folder posts a toast. Claude Code deletes transcripts after 30 days (`cleanupPeriodDays`).
  An attributed `stringValue` drops a label's truncation — snippets set a paragraph style.
- **Markdown viewer** (`markdown`, no shortcut; user asked for "an MD file viewer that can be launched
  from terminal or files"). `xdg-open *.md`, Enter in Files (right-click → Open in Editor still edits)
  and `mlctl launch markdown [file|folder]` open it; the launcher opens the focused project's README.
  `MarkdownHTML` is our own GFM converter (no dependency; check changes with a `swiftc` CLI of that
  file + a main). Pages and their images are served by `MarkdownSchemeHandler` as
  `mlmd://file/<path>` so relative links/images resolve; `.md` links stay in the tile (WebKit's own
  back/forward list), web links go to the browser tile. Page JavaScript is off and the data store is
  non-persistent (never the browser's cookies); live reload and theme changes go through
  `evaluateJavaScript` (replaces `#content`'s innerHTML, so the scroll position stays). The file
  watch is re-armed after every event — atomic saves (vim, VS Code) replace the inode.
  `--snapshot` can't capture WKWebView content (out of process): test with `takeSnapshot`.
- **Containers app** (`Mod+O`; Mod+C would be Copy with ⌘, Mod+K is the terminal's clear).
  Talks to the Docker Engine API directly over the daemon's Unix socket (`DockerClient`: own
  HTTP/1.1 + chunked decoding, since URLSession can't reach a socket file) — no `docker ps`
  parsing. Socket = DOCKER_HOST → current docker context (`~/.docker/config.json` →
  `contexts/meta/<sha256(name)>/meta.json`) → known paths (Docker Desktop
  `~/.docker/run/docker.sock` on this Mac, OrbStack, Colima, Podman, Rancher). Live via the
  `/events` stream (bursts coalesced 0.3 s); a 3 s tick (only while visible) refreshes status
  text in place and CPU/memory (`stats?stream=false`, ≈1 s each, run concurrently) and reconnects
  when Docker starts later. Containers grouped by `com.docker.compose.project`; stopped ones
  behind "Show stopped". Shell/logs/run open terminal tiles with the docker CLI
  (`DockerClient.cliPath`; here `~/.docker/bin/docker`, not on PATH by default).
  - **Decode leniently**: Docker 29 sends `"Ports": null` for a running container without ports;
    strict decoding failed the whole list (nothing showed). `DockerContainer`/`DockerImage` use
    `decodeIfPresent` with defaults.
- **Browser Web Inspector**: `webView.isInspectable` alone only allows remote inspection from
  Safari's Develop menu — no right-click "Inspect Element". That item needs the private
  `developerExtrasEnabled` WKPreferences key (set via KVC in `makeConfiguration`, guarded by
  `responds(to: "_setDeveloperExtrasEnabled:")`). Keep both.
- **Containers log buttons**: live logs (`docker logs -f`, running only) and log history
  (`docker logs --timestamps … | less -R +G`, also for stopped containers).
- **Multiple displays** (branch `multi-monitor`, 2026-12-20; user: developers won't use it without dual
  monitors). **Each display has its own workspaces 1–9** — user's choice after trying the alternatives
  on 3 displays: Hyprland's shared set (clicking a workspace shown elsewhere only moved focus: "nothing
  happens") and swapping ("now you are moving workspaces between monitors?") both felt wrong; clicking 2
  on a display must show *that display's* 2 and never change another display.
  `Monitor` = window + `DesktopView` (own bar/stage/toasts/overlays) + its `workspaces` + `current`;
  `WindowManager.monitors` (never empty), `focusedMonitor`; `desktop`/`current` are the focused
  monitor's and `workspaces` is all of them (numbers repeat), so single-display paths are unchanged.
  Index lookups go through `focusedMonitor.workspace(n)` (keys, `mlctl workspace`/`movetoworkspace`,
  window rules `workspace N`); bar clicks → `switchTo(n, on: thatMonitor)`. `reveal(_:)` (focusing or
  opening a window, notifications) shows the window's workspace on its own display and focuses it.
  Mod+arrow past the edge → `monitor(toward:)` (window frames, screen coords y-up); Mod+Shift+arrow
  past the edge (tiled) → `moveFocused(toMonitor:)` (onto that display's current workspace).
  Event monitors are app-wide: mouse handling resolves the event's own monitor (`shownWorkspace(for:)`;
  drags store their workspace); keys go to the focused monitor; `NSWindow.didBecomeKey` syncs focus
  when the user clicks another display. Only the focused display's tile has an active border. Claude
  panel opens on the focused display (`WindowManager.claudePanel` finds it); `Notifier.stack` follows
  focus. `floatingWorkspaces` is by number, so it applies on every display.
  `AppDelegate.syncMonitors` makes one window per `NSScreen` (id = CGDisplay UUID); hotplug via
  `didChangeScreenParameters` (debounced 0.5 s). Unplug → `removeMonitor`: tiles move to the
  same-numbered workspaces of another display and are recorded in `displaced`; `addMonitor` for that
  display id moves them back. Session: `WorkspaceState.display` (nil in old files = main display),
  `monitors` (number shown per display), `focusedDisplay`; a saved display that's missing at launch →
  its windows merge into the main display (`adoptMerged`) and go home when it's plugged in.
  Native full screen is entered **one window at a time** (`enterFullScreen` queue — AppKit runs one
  transition at a time); the full-screen title-bar windows are matched to their owner by display.
  Setting "Use all displays" (default on) → main display only. `--windowed` never opens windows on
  other displays; **test with `--windowed --monitors N`** (N side-by-side fake displays "fake-N" on the
  main screen; `--snapshot` then also writes `<name>-2.png`…). Verified in background tests (3 fake
  displays: bar click/keys only change their own display, focus/move across, unplug + replug, missing
  display in a session; single display incl. an old-format session). The user's real setup: Dell
  U4025QW (main) between two LG 4K.
- **Native full screen is the default** (user wants the separate Space / Mission Control page).
  The notch strip is intentionally unused — user said not to worry about it. The title bar is
  hidden in full screen (container + AppKit's lazily created full-screen title-bar window made
  transparent/shadowless) so only the menu bar reveals — no faint line.
- **Blur off by default** (`ML_BLUR=1` / Settings) — costs compositing time.
- Menu items for app launches follow the modifier key; Settings… stays in the app menu.
- ⌥Tab cycles **only workspaces that have windows** (user tried "all workspaces" and reverted).
- Session restore: on by default; old-format session files still load (`resolvedState`).
  Test runs never read/write the session or migrate the config folder.
- **OSC 9 is shared with ConEmu**: payloads starting with a number (`9;4;…` progress, `9;9;cwd`)
  aren't notifications. `LucentTerminalView` registers its own OSC 9 handler, so it re-parses `9;4`
  and calls SwiftTerm's public `progressReport` to keep the progress bar.
- **`maclucent.conf` never sets what Settings sets** (user: "make sure the config screen continues to
  work"). It covers bindings, startup, window rules and env only; `general { … }` sections and
  appearance keys are reported as errors pointing to Settings, so the two never fight over a value.
  User binds are checked first in `WindowManager.handleKey` (they can override built-ins) and must
  include a non-Shift modifier unless the key is F1–F12. All new tiles go through
  `WindowManager.openNew` so window rules / `[workspace N silent]` apply in one place (session
  restore doesn't use it). The watcher watches the folder *and* the file (in-place saves like nano or
  `>>` only touch the file) and re-arms the file watch after each change. Test runs read only
  `ML_CONFIG_FILE` — never the user's file (its exec-once would start their dev servers).
- Test instances (`ML_BACKGROUND`/`--snapshot`) get their own socket but never touch `default.sock`.
  Drive them with `MACLUCENT_SOCKET=<dir>/<pid>.sock …/Resources/bin/mlctl`. Don't run
  `wl-copy` in tests — it writes the user's real clipboard.

## Testing without disturbing the user (important)

The user runs MacLucent while we work. Test instances must not interfere:
- Launch tests with **`ML_BACKGROUND=1`** (never activates/steals keyboard focus) and a
  self-terminating flag like `--snapshot <png>`; or background them with `& P=$!` and `kill $P`.
- **Never `pkill`/`killall` the app by name** — it kills the user's copy (happened once).
- Never launch a test in native full screen (it creates a Space on the user's screen) — use `--windowed`.
- Always add `--no-confirm-quit` when a test opens terminals: `--snapshot` quits via `terminate`, and
  the "Quit MacLucent?" alert is modal on the user's screen (happened once, 2026-12-20).
- Screen capture isn't permitted; `--snapshot` renders the desktop via `layer.render` (image is
  vertically flipped — `sips -f vertical`; a just-opened terminal may render blank — harmless).
- For one-off checks, add a temporary env-gated hook in `AppDelegate.runDebugArguments`, run, then
  restore the file from a backup copy (pattern used throughout). Synthetic keys/mouse via
  `NSApp.sendEvent(NSEvent.keyEvent/mouseEvent …)` go through the real monitors.
- No Accessibility permission for the shell: can't post real HID events.
- **Never clear website data (cookies/cache) from a test instance**: test copies use the same
  bundle ID, so `WKWebsiteDataStore.default()` is the user's real browser store — clearing it signs
  them out everywhere. Test `BrowsingData` history clearing only (the `.clearBrowserHistory`
  notification), and never open the modal Clear dialog in a background test.
- To test Machines, set `ML_VMS_DIR` to a scratchpad folder (copy/clone the cached image into
  its `images/` to skip the download), drive it from a temporary `runDebugArguments` hook
  (`VMLibrary.create` → `VMManager.shared.instance(id)!.start()`, read `vm.consoleHistory`,
  `vm.ipAddress`, ssh with `BatchMode=yes`), and stop the VM before terminating. Run the built
  `.app` binary (it carries the entitlement). macOS has no `timeout` command — use the
  `& P=$!` / `kill -0` loop.
- To test Containers, use only throwaway containers named `lucent-test-*` (and an image you
  pull yourself, e.g. `alpine:3.20`), and remove them afterwards — never stop or remove the
  user's containers or images. Don't trigger Remove/prune in a test instance (modal NSAlert). For
  client checks, compile `DockerClient.swift` + a `VMError` stub + a main into a CLI with `swiftc`.
- To test Ports, start a throwaway server in the scratchpad (`python3 -m http.server PORT --bind
  127.0.0.1` from a scratch folder), keep its PID and kill it afterwards. For quick scanner checks,
  compile `PortScanner.swift` plus the `ProcStats` part of `SystemStats.swift` into a small CLI with
  `swiftc` (StatsSampler references `TerminalApp`, so extract just `ProcStats`). Don't trigger Stop
  in a test instance — its NSAlert is modal and appears on the user's screen.

Debug flags / env: `--windowed`, `--monitors N` (with `--windowed`), `--borderless`, `--open terminal,browser`, `--workspace N`,
`--launcher`, `--help-overlay`, `--type 'cmd\n'`, `--snapshot out.png`, `--no-confirm-quit`,
`--bench-typing` (+`ML_BENCH_INTERVAL`), `ML_VMS_DIR=<dir>` (Machines tests — never touch the user's VMs), `ML_LATENCY_LOG=1`, `ML_PTY_LOG=<file>`,
`ML_WINDOW_LOG=1`, `ML_SESSION_FILE=<path>`, `ML_NOTES_DIR=<dir>` (Scratchpad tests — never touch
the user's notes), `ML_NO_SESSION=1`, `ML_BLUR=1`, `ML_BACKGROUND=1`.
Logs go to `~/Library/Logs/MacLucent/`.

## Working with this user

- **Commit and push only when asked** ("commit and push"). Split unrelated changes into separate
  commits (hunk-level when files are shared; verify the first commit builds on its own).
  Commit messages end with the Co-Authored-By line from the session.
- After building, say plainly whether it's built and how to relaunch (`open build/MacLucent.app`).
- They test by hand and report; ask for specifics (which app, what happened) when vague.
- Prefers Option (⌥) as modifier, floating workspace 1, focus-follows-mouse + raise-on-hover,
  Cascadia Code font — but these are their settings, not defaults to hard-code.

## Parked work and ideas

- **Tiling native Mac apps — tried twice and dropped (user decision, 2026-11-11). Don't propose
  it again unless asked.** True embedding of another app's window is impossible on macOS; the only
  route is the yabai/AeroSpace one (Accessibility API positions real windows over tiles, parks them
  off-screen per workspace, CGEvent tap for global hotkeys, MacLucent's window as a desktop-level
  backdrop). Problems hit: app windows can't enter MacLucent's full-screen Space (they opened on the
  wrong Space/workspace), the Dock appears whenever another app is frontmost (only fixable by
  toggling the system Dock auto-hide), and apps fight the sizes they're given. The branches
  (`native-apps-wip`, `native-apps`) were deleted; MacLucent has only its own built-in tile apps.
  (2026-11-14: the user started that idea as a **separate project, `../shoji`** — a real Hyprland-style
  tiling WM for macOS with its own bar/dock. Keep MacLucent itself free of native-app tiling.)
- **IDE / code editor** (discussed 2026-12-20, user: "hold off"). Recommended: Monaco in a WKWebView
  tile (bundled offline via a scheme handler like `mlmd:`), theme from `Palette`, reload on external
  changes (Claude edits files); later LSP (spawn language servers, JSON-RPC via
  `WKScriptMessageHandler`), git/Claude diff view; skip DAP. Watch WM-vs-editor key conflicts.
- **VMs, next stages** (branch `vms`): management (edit CPUs/memory, resize disk, clone,
  snapshots), graphical display (`VZVirtualMachineView`), shared folders (virtiofs), more images.
- **Containers, next ideas**: volumes/networks, `docker system df` + prune, Compose up/down per
  project (CLI in a terminal tile), Ports showing the container behind `com.docker.backend`,
  managing Docker inside a MacLucent VM over SSH.
- **App ideas discussed** (Ports, Scratchpad, Machines, Containers, Files, Claude, Claude Code, Claude Windows and the Markdown viewer are done): Projects
  (per-project workspace layouts), Git status/diff,
  Dev toolbox (JSON/Base64/JWT/regex), clipboard history, HTTP client.
- Browser can't embed real Safari (SFSafariViewController is iOS-only) or Firefox (no Gecko
  embedding on macOS); CEF (Chromium) would be possible but heavy.
- Name check: "Tatami" is taken by a macOS tiling workspace manager; "Lucent" has no WM conflict. Rename candidates checked 2026-11-14 and rejected: Shoji (a macOS window-zone app + pending software TM), Tiler, Trellis, Cairn (taken by Mac terminal/dev tools); Nagi was clean but the user chose MacLucent
  (Nokia holds a LUCENT telecom mark — check USPTO before any commercial release).
