# Mieru

<img src="assets/mieru-icon.svg" width="96" alt="">

A **native macOS app** for AI coding sessions. Since 1.5 every session runs on
[Ante](https://github.com/AntigmaLabs/ante), an agent engine in one Rust binary that Mieru
bundles; everything else is Swift and AppKit. No Node.js, no Electron, no Chromium.

Mieru starts one `ante serve --stdio` process per active session and turns its events into
the transcript. Workspaces, the session list, files, terminals, jobs, previews, automation
and the rest are answered inside the app (`src/backend.swift`), through the same calls the
windows used when Mieru wrapped DeepSeek Harness (1.0–1.4).

| File | What it does |
|---|---|
| `src/main.swift` | startup, menus, command-line modes |
| `src/dshapi.swift` | the call and stream interface the windows use, events |
| `src/backend.swift` | answers every call: workspaces, sessions, one Ante process per session, approvals, questions, queue, fork, plan mode, goals, feedback, uploads, keys, sign-in |
| `src/ante.swift` | the Ante process, its catalog, provider keys, and the event translator |
| `src/services.swift` | files, folder watching, Office previews, terminals (a real PTY), background jobs |
| `src/schedules.swift` | automation tasks, and the Mieru MCP server Ante calls (`present_files`, `schedule_*`) |
| `src/settings.swift` | Settings and Plugins (skills, MCP servers) |
| `src/testkit.swift` | `--backend-test`: drives the backend headlessly |
| `src/session.swift` | workspaces, sessions, projections, the turn model |
| `src/app.swift` | main window: header, chat, approvals, questions, queue, side panels |
| `src/sidebar.swift` | workspaces and sessions, search, pins, archive |
| `src/composer.swift` | prompt box: attachments, `/` and `@` suggestions, access, mode, model |
| `src/transcript.swift` | chat transcript, tool cards, feedback, trajectory view |
| `src/code.swift` | code blocks: always dark, colored by language |
| `src/panels.swift` | right panel: Files, Terminal, Jobs, Info |
| `src/browser.swift` | right panel: Browser tabs |
| `src/term.swift` | terminal emulator view |
| `src/windows.swift` | paged windows, Automation Tasks, model picker |
| `src/glass.swift`, `src/ui.swift` | the glass look, colors, Markdown, small controls |
| `src/updater.swift` | self update |
| `src/reporter.swift` | Report Bug, crash and harness-stop reports |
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
- **Engine processes**: a session's Ante process starts with its first message and stops
  after 15 idle minutes; the next message resumes the session from disk. If a process
  quits mid-turn, the turn ends with the reason and the session goes on.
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
- **Settings**: Account (**Antix** sign-in, DeepSeek balance), **Models & Providers**
  (a key for each provider Ante knows: DeepSeek, OpenRouter, OpenAI, Anthropic, Gemini,
  xAI, Qwen and more, kept in `Application Support/Mieru/keys.json`, readable only by you; the model for new sessions; which models
  the menu lists), Permissions (default access **Ask First / Auto / Full Access**, and
  Ante's allow / ask / deny rules), General. The interface is set in Lexend (bundled, OFL).
- **Plugins**: **Skills** (every `SKILL.md` Ante loads; add a folder or a git repository,
  remove your own) and **MCP Servers** (add, edit, switch off, remove). **Automation
  Tasks**: schedules, history, edit, delete; the agent can make them too.
- **Files the agent made** appear as cards: Ante calls Mieru's built-in MCP tool
  `present_files`; when it does not, files the reply names that changed during the turn
  become cards anyway.
- **Message actions**: Copy, Fork from Here and **Pin as a Chapter** on your messages and
  on replies; chapters are listed in Info and jump to their message.
- **Attach** with the + menu, **⌘U**, paste, or by dropping files anywhere in the window.
- **Older Macs and home folders under git**: Ante runs with
  `GIT_CEILING_DIRECTORIES=$HOME`, so a home folder that is itself a git repository is not
  scanned as one project (that scan raised macOS prompts for Music, Photos and the like).

## Requirements

- **macOS 11 Big Sur or later**, Apple silicon or Intel (Ante is bundled for both).
- A DeepSeek API key, an Antix account, or a key for another provider.

## Install

1. Open `Mieru-<version>-macos.dmg` and drag **Mieru** to **Applications**.
2. First open: right-click → **Open** (it is ad-hoc signed, not notarized), or:
   ```sh
   sudo xattr -rd com.apple.quarantine "/Applications/Mieru.app"
   ```
3. Launch, and add a key or sign in to Antix.

Ante keeps sessions and its settings in `~/Library/Application Support/Mieru/ante`
(`ANTE_HOME`); Mieru's own data (workspaces, feedback, schedules, uploads) is in
`~/Library/Application Support/Mieru/data`. Provider keys are in
`~/Library/Application Support/Mieru/keys.json` (mode 600). Telemetry is off.

**From 1.4:** sessions made with DeepSeek Harness are not carried over (they stay in
`~/.dsh`), and the DeepSeek key has to be added once more.

## Self test

```sh
"/Applications/Mieru.app/Contents/MacOS/Mieru" --self-test
```

## Testing without a model

```sh
# a fake OpenAI-compatible server on 127.0.0.1:PORT, then:
ANTE_HOME=/tmp/t/.ante MIERU_DATA=/tmp/t/data MIERU_SUPPORT=/tmp/t \
DEEPSEEK_API_KEY=test DEEPSEEK_BASE_URL=http://127.0.0.1:PORT \
MIERU_ANTE=build/ante-arm64/ante Mieru --backend-test /tmp/t/work
```

Ante's core binary is distributed under its "Binary Preview Terms" (unmodified
redistribution allowed; the terms may change), not an open-source licence.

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
./build.sh          # compiles (universal), bundles Ante (pinned, SHA-256 checked), ad-hoc signs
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
- **Session search** is limited to titles.
- **Office previews**: Word and RTF are laid out as pages; spreadsheets and slides show
  Quick Look's picture of the document.
- **Browser** shows http(s) pages only; a site that needs features WebKit withholds can be
  opened in your default browser from the toolbar.
- This app is MIT and provided as-is. Mieru is not affiliated with DeepSeek or Antigma.
