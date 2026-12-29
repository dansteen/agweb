# agweb

A WKWebView browser for coding agents, driven by the `agweb` CLI over a Unix socket. `README.md` is the short pitch; `skill/SKILL.md` is the agent skill, symlinked from `~/.claude/skills/agweb`, so an edit reaches every new Claude session at once. `todo.org` (untracked) holds the backlog.

## The rule everything serves

Agent actions never activate the app, raise or focus its window, or pop anything up, and the window stays visible (headless is never the answer). Judge focus behaviour by what the person sees, not by logs.

## Layout

- `Sources/AgwebCore`: host-free code with unit tests: socket protocol, page scripts (`PageScripts.swift`, the injected JS), reply shaping (`Output.swift`), the command list and did-you-mean (`Commands.swift`), address parsing, the human pointer and typing rhythm (`Motion.swift`), what Bitwarden's CLI prints, base domains, the login cache, the shortcut's cycle and TOTP codes (`Vault.swift`), the person's menu shortcuts as text (`Shortcut.swift`), filter lists to WebKit content rules (`FilterList.swift`).
- `Sources/AgwebApp`: the app. `Browser.swift` dispatches commands (one at a time per workspace, workspaces in parallel) and `BrowserState.swift` holds requests, routes, cookies and storage state, `Model.swift` holds workspaces, tabs and named profiles (session cookies, locks), `Visibility.swift` decides which tabs WebKit sees, `SavedWorkspaces.swift` saves and reopens workspaces, tabs and their sessionStorage, `Dashboard.swift` the ⌘D grid of one workspace's tabs (picked in its top bar or by the workspace's name in the sidebar; tabs an agent works on or the pointer is over are live tiles, placed by `MainWindow.placeTiles`), `AdBlock.swift` fetches uBlock Origin's lists every 4 days and puts the compiled rules on every content controller (off for the instance in Settings, for one workspace with `agweb -w NAME adblock off`), `Autofill.swift` the person's autofill (the toolbar's key: Bitwarden logins for the displayed page's base domain through `bw`, filled or copied from its popover, unlocked there, cached 5 minutes in memory; ⇧⌘L or the shortcut recorded in Settings fills without the popover, only in fields the person can see, the next login when pressed again on the same fields and the same login on new ones, `AutofillCycle`, tested on pages in `AutofillPageTests`; never reachable from the socket, agents `ask` instead), `Input.swift` synthesizes native events, `Recorder.swift` records video, `Window.swift`/`Toolbar.swift` the UI.
- `Sources/agweb`: the CLI. It launches the app with `open -g` when nobody holds the socket's lock, passing `AGWEB_ROOT` on. `agweb mcp` serves MCP on stdin/stdout for clients without a shell: `MCPServer` (`AgwebCore/MCP.swift`) turns each call of its one tool into a run of this CLI, refusing the person's commands and secrets and keeping every file path a call names inside `AGWEB_MCP_FILES` (default `<root>/files`). Downloads nobody named go to `~/Downloads`, from the CLI and MCP alike (`--download-dir`, `AGWEB_DOWNLOAD_DIR`).

## Build and test

- `make` wraps the scripts below: `make` builds, `make install` also copies the app to `/Applications` (refusing while that copy runs), `make test` and `make selftest` test. `make crowd` (`scripts/crowd.py`) runs several agents at once in the person's own agweb, for them to interact with by hand; try it with a root of its own.
- `./scripts/build.sh` builds `build/Agweb.app`, signed with the first Apple Development identity so privacy grants survive rebuilds, and links `bin/agweb`. It refuses while the app runs. The person uses that app: never quit, rebuild or restart it without asking.
- `scripts/build.sh --test [DIR]` builds a throwaway copy in DIR (default `/tmp/agtest`) with the bundle id `<id>.test`; `AGWEB_CLI=$(scripts/build.sh --test) scripts/selftest.sh` tests it without touching the running app.
- Builds need `CC=/usr/bin/clang`; a `cc` wrapper on PATH shadows the C compiler.
- `CC=/usr/bin/clang swift test` runs the unit tests; `./scripts/selftest.sh` drives every verb in a separate instance (see its header). With only the Command Line Tools (no Xcode), swift-testing needs its paths: `D=/Library/Developer/CommandLineTools/Library/Developer; CC=/usr/bin/clang swift test -Xswiftc -F -Xswiftc $D/Frameworks -Xlinker -F -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib`. If that says `no such module '_Testing_Foundation'`, add `-Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays`.
- Install Command Line Tool and Install Agent Skill link `/usr/local/bin/agweb` and `~/.claude|.codex/skills/agweb` into the running bundle (`LinkInstall.swift`); a link elsewhere is the person's and is left alone. An instance on its own root never repairs them at launch, and `AGWEB_CLI_LINK`/`AGWEB_HOME` move them for the selftest.
- Local builds (`scripts/build.sh`, flag `AGWEB_COMMAND_LOG`) append every command to `<root>/logs/commands.jsonl` for debugging agent reports; typed text, query strings and most option values are left out (`CommandLog.swift`).
- Experiments go in an isolated instance, never in a standalone AppKit probe: an unbundled binary run from a terminal activates itself.
- The person's instance owns the default root, `~/Library/Application Support/agweb`; never quit, rebuild or restart it unasked. Tests, debugging and experiments get a root of their own, sharing nothing with it: `export AGWEB_ROOT=/tmp/agw-fix; A=$(scripts/build.sh --test $AGWEB_ROOT)`, then `$A ...`, and `trash $AGWEB_ROOT` when done. Keep the root short (the socket inside it caps near 104 bytes). A test build refuses to run without `AGWEB_ROOT`, so a forgotten export can't reach the person's instance.

## WebKit facts that shaped the code

- Mouse and key events go straight to one web view (`webView.mouseDown` etc.), skipping `NSWindow.sendEvent`, so they reach stacked-under tabs and never activate the app.
- Key presses make their tab the window's first responder for the moment WebKit takes them; presses from several workspaces share it, and `Browser.stroke` hands the keyboard back to whoever had it before the first.
- WKWebView has no `mouseMoved:`; moves use the `_simulateMouseMove:` SPI, and pages only see them because of `AgentWindow`.
- Private API is called through its IMP after `responds(to:)`; KVC on it raised an ObjC exception that wedged every command.
- WebKit sees a page as hidden only when its view (or an ancestor) is hidden, it is out of the window, or the window is closed or occluded; stacked siblings don't count. So tabs nobody needs are hidden explicitly, and `inactiveSchedulingPolicy = .suspend` then suspends their process after about 4 minutes. A hidden or suspended tab still answers scripts and `takeSnapshot`; commands wake their tab first.
- `_setViewScale:` alone shrinks a page still laid out at the view's own size; `_setLayoutMode:` 2 lays it out at that size / scale (dashboard tiles). Snapshot rects are in the small view's points, so `Tab.snapshot` converts them.
- WebKit numbers the middle button 4 in `WKNavigationAction.buttonNumber`, and opens nothing on a middle click by itself.
- A reopened tab's sessionStorage is saved by script and put back by a document-start user script, before the page's own scripts read it.

## Storage

- `~/Library/WebKit/<bundle id>/WebsiteDataStore/<uuid>/`: a named profile's WebKit data in the default root; any other root keeps it in `<root>/webkit/<uuid>/` through WebKit SPI (`Profiles.makeStore`) and its settings in the defaults domain `Agweb.settingsSuite`. The uuid is derived from the name. Fresh profiles live in memory only. The launch sweep of deleted profiles' folders is skipped when the registry can't be read.
- The root (`~/Library/Application Support/agweb/` by default): `agweb.sock`, `workspaces.json`, `profiles/profiles.json` (names), `profiles/session-cookies/<uuid>.plist` (saved a second after each page change and on quit, restored before the profile's first load; a `kill -9` loses what changed since), `profiles/locks/<uuid>.lock`, `adblock/` (the lists, `state.json`, compiled rules in `compiled/`), `logs/`. Files carrying URLs or cookies are 0600.

## Known gaps

- No CDP: Playwright and extensions can't attach; no `run-code` or tracing. Cross-origin frames are reached through WebKit's private frame tree (`Tab.subframes`): only by their refs, not CSS, role or text targets.
- `requests` and `route` see documents, fetch and XHR from a page hook (64 KB bodies), not images or scripts; no `--remove-header`. `state-save` reads localStorage only from origins open in the workspace.
- HTML5 draggables get DOM drag events: a native drag would follow the person's real mouse.
- `document.hasFocus()` is false, since the window is never key while agents work. The window reports key to WebKit only while the app is in the background (WebKit drops mouse moves otherwise), so pages also react to the person's pointer over it.
- A closed or minimized window pauses pages; screenshots refuse and recordings get no frames until `agweb show`.
- Passkeys need an entitled browser or associated domains; the autofill menu only shows that a login has one.
- Touch ID for the autofill menu comes from `bw unlock` asking the Bitwarden desktop app (bw 2026.11.2 or later, the app running with biometric unlock on); otherwise the popover asks for the master password. Bitwarden's desktop IPC is not spoken here: it changed incompatibly in late 2026.
