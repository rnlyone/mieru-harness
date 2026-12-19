# Mieru

<img src="assets/mieru-icon.svg" width="96" alt="">

A **native macOS app** for Mieru Harness, built on the official
[DeepSeek Harness](https://github.com/deepseek-ai/deepseek-harness) core
(`@deepseek-ai/dsh`). Unofficial, and not a fork.

The interface is Swift and AppKit: no Electron and no bundled Chromium. The app starts
the real harness with a bundled Node.js on `127.0.0.1` and drives it through the same
API its own web interface uses (RPC calls, a WebSocket stream mux, and the event
waterfall for approvals). Every screen is drawn natively.

| File | What it does |
|---|---|
| `src/main.swift` | startup, menus, finding Node.js, installing the harness |
| `src/dshapi.swift` | harness process, sign-in to its local server, RPC, streams, events |
| `src/session.swift` | workspaces, sessions, projections, the turn model |
| `src/app.swift` | main window: header, chat, approvals, questions, queue, side panels |
| `src/sidebar.swift` | workspaces and sessions, search, pins, archive |
| `src/composer.swift` | prompt box: attachments, `/` and `@` suggestions, access, mode, model |
| `src/transcript.swift` | chat transcript, tool cards, feedback, trajectory view |
| `src/code.swift` | code blocks: always dark, colored by language |
| `src/panels.swift` | right panel: Files, Terminal, Jobs, Info |
| `src/browser.swift` | right panel: Browser tabs |
| `src/term.swift` | terminal emulator view |
| `src/windows.swift` | Settings, Plugins, Automation Tasks |
| `src/glass.swift`, `src/ui.swift` | the glass look, colors, Markdown, small controls |
| `src/updater.swift` | self update |
| `src/reporter.swift` | Report Bug, crash and harness-stop reports |
| `src/node-internals.cjs` | lets the harness start without a native addon built for macOS 15 |
| `assets/make-logo.py` | writes the flat monochrome icon and logos (`assets/mieru-*.svg`) |

## What is in it

- **Sessions and workspaces**: create, rename, pin, fork, archive, export logs, search,
  move workspaces; subagent sessions stay hidden. A session always runs in a workspace:
  a new install gets `~/Documents/Mieru Workspace`, made on first launch.
- **Sidebar like Finder's**: a solid panel from the top of the window to the bottom, the
  window buttons inside it with the white Mieru mark beside them (`assets/mieru-mark.png`,
  rendered from `mieru-logo-white.svg`). The conversation header shares that row.
- **Right panel in tabs**: Files, Terminal, Jobs, Info and Browser open once each from the
  `+` menu (or ⌥⌘1–5), or by themselves when the chat needs them: a link opens Browser, a
  started job brings Jobs forward, and every file opened from the chat or the file tree gets
  a preview tab of its own (PDF, images, Office files, text). Tabs close on their own;
  which ones are open is remembered.
- **Live steps**: while a turn runs, its step row shows the Mieru mark drawing itself, a sheen
  across the title, and the time since the message was sent (`src/live.swift`). Reduce
  Motion stills both animations.
- **Chat**: streamed replies, thoughts, tool cards with diffs and output, plans, to-dos,
  goals, compaction notices, message feedback, editing and steering the queue.
- **Approvals and questions**: Allow Once (Return) and Reject (Esc), plan review for
  `exit_plan_mode`, and multiple-choice questions.
- **Composer**: images and files, `/` commands, `@` file references, access mode,
  agent mode, model and reasoning effort.
- **Code blocks** are always dark and colored by language, with a Copy button. Shell
  blocks (bash, sh, zsh) also have **Run in Terminal**: the command runs in a new terminal
  of the right panel, and its output follows under the block until the prompt returns
  (Stop sends ⌃C).
- **Markdown**: tables render as tables, numbered lists keep their indent, and links to
  files in the reply (relative paths too) open in the right panel. Video and audio files
  play in a Browser tab.
- **Right panel** works in tabs, like Finder's: the + button opens Files (tree with Finder
  icons, preview of text, images, PDF and Office files), Terminal, Jobs, Info (goal, plan,
  context, usage, subagents, skills, outline) or a **Browser** tab (Back/Forward/Reload,
  open in your browser; chat links open here unless Settings → General says otherwise;
  ⌘T for a new tab). Running something in the chat brings its tab forward, and a
  previewed file opens in a tab of its own.
- **Attachments and generated files**: images you send show as previews above your
  message. Files the agent presents appear as cards under its reply with Download
  (to ~/Downloads), Preview, Open, Show in Finder, Save As… and Copy Path.
- **Workspaces**: the sidebar search filters sessions; right-click a folder → Archive
  Folder, and **Archive** (above Settings) lists archived folders to restore. The New
  Session header picks the folder ("in Mieru Workspace ⌄").
- **Connection**: if the link to the harness drops (sleep, a restart), Mieru signs in
  again on its own, says so in the chat, and reloads the session when it is back.
- **Side panels** slide in and out (⌃⌘S sidebar, ⌘B right panel) without changing the
  window size, and both can be resized by dragging their edge (double-click resets).
- **Steps fold away**: thinking, tool calls and retries of a turn show as one line
  ("Ran 3 commands, read 2 files"); open it to see each step, and open a step for its
  thinking, command and output. Pictures the steps made (screenshots, images they wrote)
  show as small thumbnails at the end of that line.
- **Problem reports**: failures in a chat have a **Report Bug** button, and **Mieru >
  Report a Problem…** sends one by hand. After a crash, or when the harness stops on its
  own, Mieru offers to send a report (Settings → General → Crash reports). A report holds
  the error, versions, the Mac model, the end of the harness log and the session's failure
  events. The conversation is never included, and the home folder, user name, e-mail
  addresses, keys and tokens are removed first. Reports go to
  `https://mh-reports.ruzman.my.id`; `tools/reports.sh` reads them (needs the token in
  `~/.config/mieru-reports/token`), and `website-reports/` holds the site.
- **Settings**: Account, **Models & Providers** (DeepSeek plus any provider the harness
  knows, such as OpenRouter, OpenAI, Anthropic or Gemini, or any OpenAI- or
  Anthropic-compatible address: add a key, find its models, pick the default model),
  Permissions, General, and **Advanced**, which holds every other harness setting.
  **Choose Models…** on a provider ticks which of its models the model menu lists; the
  menu reloads by itself after a provider or key changes. The interface is set in
  Lexend (bundled, OFL); General → Interface font switches back to System (applies on the
  next launch).
- **Plugins**: bundles, plugins, install from a spec, registry. The install field takes a
  package, GitHub URL, git URL, tarball or folder, or a pasted `npm install -g …`, and
  shows what it found before installing. **Automation Tasks**: schedules, history, edit,
  delete; with none yet, examples that start a chat asking for one.
- **Older Macs and home folders under git**: the harness runs with
  `GIT_CEILING_DIRECTORIES=$HOME`, so a home folder that is itself a git repository is not
  scanned as one project (that scan raised macOS prompts for Music, Photos and the like).

## Requirements

- **macOS 12 Monterey or later**, Apple silicon or Intel. The app and the bundled
  Node.js 22 are built for macOS 11. The harness core is pinned to `0.2.1-rc.5`,
  because newer versions need Node 24, which needs macOS 13.5.
- Internet and about 1 GB of free disk space on first launch, to install the harness.
- A DeepSeek API key, or a DeepSeek account to sign in with.

## Install

1. Open `Mieru-<version>-macos.dmg` and drag **Mieru** to **Applications**.
2. First open: right-click → **Open** (it is ad-hoc signed, not notarized), or:
   ```sh
   sudo xattr -rd com.apple.quarantine "/Applications/Mieru.app"
   ```
3. Launch. The first start installs the harness, which takes a few minutes.

The harness keeps settings, keys and sessions in `~/.dsh`, under its own profile
`deepseek-native`. The app's runtime lives in `~/Library/Application Support/DeepSeek`
(the folder kept its name so earlier installs do not download it again).

## Self test

```sh
"/Applications/Mieru.app/Contents/MacOS/Mieru" --self-test
```

## Ante engine (experimental)

**Mieru > Try Ante Engine (Experimental)…** opens a session run by
[Ante](https://github.com/AntigmaLabs/ante), an agent harness in one Rust binary with no
Node.js, in its own window beside the DSH harness. Mieru starts `ante serve --stdio` and
shows its events in the same transcript. Ante keeps its data in
`~/Library/Application Support/DeepSeek/ante` and its DeepSeek key in the login keychain
(the window's **API Key…** button); telemetry is turned off.

The binary is only bundled when asked for, pinned to a release and checked by SHA-256:

```sh
WITH_ANTE=1 ./build.sh
```

Ante's core binary is distributed under its "Binary Preview Terms" (unmodified
redistribution allowed; the terms may change), not an open-source licence.
Not covered yet: attachments, earlier sessions, slash commands and the right panel.

```sh
Mieru --ante-test "List the files"   # one headless turn (MIERU_ANTE=path/to/ante, MIERU_ANTE_CWD=folder)
Mieru --ante-window                  # only the Ante window, without DSH
```

## Updates

The app checks for updates on launch and from **Mieru > Check for Updates…**.
It reads `https://dsh-native.ruzman.my.id/update.json`, downloads the DMG, checks its
SHA-256, bundle id, version and code seal, and swaps the app after it quits.
An installed copy still named `DeepSeek.app` is installed back as `Mieru.app`.

Version 1.1.0's updater only accepts a disk image that contains `DeepSeek.app`, so
going from 1.1.0 to 1.2.0 is a manual install: open the DMG and drag Mieru to
Applications (then delete the old DeepSeek app). Later versions update themselves.

```sh
"/Applications/Mieru.app/Contents/MacOS/Mieru" --check-update
"/Applications/Mieru.app/Contents/MacOS/Mieru" --install-update   # quit the app first
```

## Building from source

```sh
./build.sh          # compiles (universal), bundles Node.js, ad-hoc signs
./create-dmg.sh     # makes Mieru-<version>-macos.dmg
python3 assets/make-logo.py   # after changing the logo; then rebuild icon.icns
```

Requires the Xcode Command Line Tools (`xcode-select --install`).

## Releasing

1. Raise `CFBundleShortVersionString` and `CFBundleVersion` in `Info.plist`.
2. Run `./release.sh "What changed"`. It builds the app and the DMG and fills
   `website/public`.
3. Upload it as described in [`website/DEPLOY.md`](website/DEPLOY.md).

## Notes and limits

- **Unsigned / not notarized.** Gatekeeper needs the one-time override above.
- **Plugin screens written for the web UI** (their own JavaScript client code) and the
  plugin market cannot be drawn natively; plugins themselves still run, and can be
  installed, enabled and removed in Plugins.
- **Session search** is limited to titles: the harness disables full-text search.
- **Office previews** need the harness's LibreOffice kit, which ships for Apple silicon
  only.
- **Browser** shows http(s) pages only; a site that needs features WebKit withholds can be
  opened in your default browser from the toolbar.
- The harness core is official DeepSeek software under MIT; this app is MIT and
  provided as-is. Mieru is not affiliated with DeepSeek.
