# Mieru

**A native macOS app for AI coding agents.** Swift and AppKit outside, the Rust
[Ante](https://github.com/AntigmaLabs/ante) engine inside. No Electron, no Node.js, no
Chromium. Sessions start in about 0.03 seconds, and it runs on macOS 10.15 Catalina and later,
on Apple silicon and Intel.

[![Latest release](https://img.shields.io/github/v/release/rnlyone/mieru-harness?include_prereleases&label=release)](https://github.com/rnlyone/mieru-harness/releases)
![macOS 10.15+](https://img.shields.io/badge/macOS-10.15%2B-black)
![Apple silicon and Intel](https://img.shields.io/badge/chips-Apple%20silicon%20%7C%20Intel-black)
[![MIT](https://img.shields.io/badge/license-MIT-black)](LICENSE)

![The Mieru window: a session that planned an app launch, with a table of risks in the chat and the Markdown note the agent wrote open in the right panel](docs/screenshots/mieru-dark.png)

Use it with DeepSeek, an Antix account, or a key for OpenAI, Anthropic, Gemini, OpenRouter,
xAI, Qwen, Z.ai, MiniMax, Groq, Mistral, a local Ollama or LM Studio, and other
OpenAI-compatible providers.

**Website:** [harness.mieru.or.id](https://harness.mieru.or.id) ·
**Releases:** [GitHub Releases](https://github.com/rnlyone/mieru-harness/releases)

## Download

| Your Mac | Disk image |
|---|---|
| Apple silicon (M1 and later) | `Mieru-<version>-macos-arm64.dmg` |
| Intel | `Mieru-<version>-macos-x64.dmg` |

Get them from [Releases](https://github.com/rnlyone/mieru-harness/releases) or the
[website](https://harness.mieru.or.id), which picks the right one for your Mac. Not sure
which chip you have? Apple menu → About This Mac.

1. Open the disk image and drag **Mieru** to **Applications**.
2. The first time, right-click Mieru → **Open** (the app is ad-hoc signed, not notarized),
   or run:
   ```sh
   sudo xattr -rd com.apple.quarantine "/Applications/Mieru.app"
   ```
3. Add an API key or sign in with Antix when Mieru asks.

After that, Mieru updates itself: **Mieru → Check for Updates…**.

## What it does

- **Sessions in workspaces.** Each session works in a folder you choose. Pin, rename, fork,
  archive and search them in a Finder-like sidebar.
- **A chat you can steer.** Streamed replies, collapsible steps ("Ran 3 commands, read
  2 files"), diffs, plans and to-dos. **Retry** a reply, **Edit** your own message in its
  bubble, **Rewind** to it, **Fork** from any point, and pin messages as chapters.
- **Side Chat (⌘J).** Ask a quick question beside a session. It knows the conversation
  but adds nothing to it.
- **Control what the agent may do.** Ask First, Auto Mode or Always Allow, plus plan mode,
  right under the message box. Approve or reject each step with Return or Esc.
- **See how much context is left.** A ring under the message box opens a breakdown of the
  context window, with Compact Now.
- **A right panel for the work itself.** Files, Terminal (a real PTY), Jobs, Info and
  Browser tabs. Markdown notes the agent writes open there *while they are written*, and
  you can edit and save them. Each session keeps its own tabs, pages and open panel.
- **Mieru Teammates.** The switch at the top of the sidebar opens a team of bots, each with a
  name, a pixel face, a job, a folder and its own model, thinking level and skills. The
  Secretary shares out what you ask and brings back the answers; in a meeting room you write
  to several bots at once, or pick one with `@`. Each can have automation tasks and a webhook,
  and asks before commands such as `sudo` or `git push`.
- **Documents in tabs of their own.** PDF, Word, spreadsheets, slides, pictures, video and
  audio open beside Files and Browser. Spreadsheets: formulas that recalculate, formats,
  borders, merged cells, rows and columns, sort, filter, freeze, charts, several sheets, find
  and replace, and export to Excel, CSV or PDF. Word: styles, lists, tables, pictures, links,
  find and replace, and export to PDF, HTML, Markdown or text; what the editor doesn't know
  stays in the file as it was. PDF: highlight, notes, text, shapes, drawing, pictures and
  signatures, forms, search, and pages you can move, turn, insert, delete and extract.
  Pictures zoom, and arrows go through all those of the session.
- **Whiteboards.** Shapes, arrows, notes, tables, drawing and comments on a canvas that you
  and the agent both change, and that can become slides or a document. A board is a readable
  `.board.json` file, and earlier versions can be brought back.
- **Mieru Slides.** Ask for a presentation and edit it beside the chat: text, shapes,
  pictures, tables, charts from a CSV, speaker notes and layouts. Comment on an element to
  have the agent change it, present full screen with a notes window, and export to
  PowerPoint, PDF, PNG or a single HTML file. A deck is a readable `.deck.json` file.
- **A browser the agent can use.** It opens pages, clicks, hovers, drags, types and answers
  dialogs in the Browser tab while you watch, and Stop takes the page back. A mark after
  each link in the chat tells whether it opens there or in your default browser.
- **Comments.** On a whiteboard or slides a comment is a thread: it goes to the chat as a
  card, and the answer comes back beside the pin. In a PDF or Word document, select text or
  draw a box; the comment waits in the message box as a card until you send it.
- **Commands with Run and Copy.** Shell commands run in a terminal tab, and the output
  follows under the command.
- **Skills and MCP servers.** Add them in **Plugins** or let the agent add them: they work
  in the same session within seconds and show in the `/` menu. Remote MCP servers that
  need a sign-in open the provider's consent page and come back to Mieru.
- **Automation tasks.** Schedule prompts to run later or on repeat; the agent can create
  them too.
- **Settings that say what they do.** Separate Antix Account and DeepSeek API pages (with a
  balance chart), Models & Providers (presets for 25+ providers), Permissions, General and
  Appearance.
- **Problem reports.** Report Bug in a failed turn, or Mieru → Report a Problem. Reports
  never include the conversation, and home paths, e-mail addresses, keys and tokens are
  removed first.

<details>
<summary>Light appearance</summary>

![Mieru in the light appearance](docs/screenshots/mieru-light.png)

</details>

## Requirements

- macOS 10.15 Catalina or later on Intel, macOS 11 or later on Apple silicon.
- A DeepSeek API key, an Antix account, or a key for another provider (local Ollama and
  LM Studio need none).

## What document previews can and cannot do

The Word editor lays pages out by itself, so breaks can fall elsewhere than in Word. Headers,
footers, notes, comments and tracked changes are shown and kept, but changed in Word. Older
kinds (.doc, .rtf, .odt) open for reading, with a button that makes an editable copy.
A workbook keeps what the editor doesn't know (pivot tables, macros, conditional formats);
formulas it can't work out show Excel's last value and are worked out again in Excel. Old
kinds (.xls, .xlsb, .ods) are saved as an .xlsx beside the file.
PowerPoint files show text, shapes, pictures, tables and bar, line and pie charts, but not
animations or SmartArt. The text already in a PDF can't be edited, only marked or commented
on, and scanned pages have no text to select: draw a box instead.

## Where your data lives

| What | Where |
|---|---|
| Sessions and engine settings | `~/Library/Application Support/Mieru/ante` |
| Workspaces, schedules, uploads | `~/Library/Application Support/Mieru/data` |
| Provider keys (readable only by you) | `~/Library/Application Support/Mieru/keys.json` |
| Default workspace | `~/Documents/Mieru Workspace` |

Telemetry is off. Sessions made with DeepSeek Harness (Mieru 1.4 and earlier) stay in
`~/.dsh` and are not carried over.

## Updates

Mieru checks `https://update.harness.mieru.or.id/update.json` on launch and from **Check for
Updates…**. It downloads the build for your chip with `curl` (resumable, with retries),
checks its SHA-256, bundle id, version and code seal, and replaces the app where it is.

```sh
"/Applications/Mieru.app/Contents/MacOS/Mieru" --check-update
"/Applications/Mieru.app/Contents/MacOS/Mieru" --install-update   # quit the app first
"/Applications/Mieru.app/Contents/MacOS/Mieru" --self-test
```

## Building from source

Requires the Xcode Command Line Tools (`xcode-select --install`). Rust is optional: with
`cargo` installed, `build.sh` also builds `mieru-kit` (spreadsheets and Markdown in Rust);
without it, Mieru uses its Swift fallback.

```sh
./build.sh                    # universal app, bundles Ante (pinned, SHA-256 checked), ad-hoc signs
./create-dmg.sh               # universal, Apple silicon and Intel disk images
python3 assets/make-logo.py   # after changing the logo; then rebuild icon.icns
```

### Testing without a model

```sh
# a fake OpenAI-compatible server on 127.0.0.1:PORT, then:
ANTE_HOME=/tmp/t/.ante MIERU_DATA=/tmp/t/data MIERU_SUPPORT=/tmp/t \
DEEPSEEK_API_KEY=test DEEPSEEK_BASE_URL=http://127.0.0.1:PORT \
MIERU_ANTE=build/ante-arm64/ante Mieru --backend-test /tmp/t/work
```

`MIERU_DEMO_PROMPT="…"` sends that text in a new session at launch; the screenshots are
made that way against a scripted fake model.

### Project layout

Mieru starts one `ante serve --stdio` process per active session and turns its events into
the transcript. Everything else (workspaces, files, terminals, jobs, previews, automation)
is answered inside the app.

| File | What it does |
|---|---|
| `src/main.swift` | startup, menus, About, command-line modes |
| `src/backend.swift` | every call the windows make: workspaces, sessions, one Ante process per session, approvals, rewind, extension reload |
| `src/ante.swift` | the Ante process, its catalog, provider keys, the event translator |
| `src/compat.swift` | Settings and Plugins over Ante's settings, catalog and MCP config |
| `src/mcpauth.swift` | OAuth sign-in for remote MCP servers (PKCE, loopback callback) |
| `src/services.swift` | files, folder watching, Office previews, terminals, background jobs |
| `src/schedules.swift` | automation tasks, and the Mieru MCP server Ante calls |
| `src/team.swift`, `src/room.swift` | Mieru Teammates: bots, the Secretary and meeting rooms |
| `src/avatar.swift`, `src/hooks.swift` | the bots' pixel faces; their webhooks |
| `src/creation.swift` | whiteboards, and the versions kept of boards and decks |
| `src/session.swift` | workspaces, sessions, projections, the turn model |
| `src/app.swift` | main window: header, chat, footer, approvals, side panels |
| `src/sidechat.swift` | Side Chat |
| `src/sidebar.swift` | workspaces and sessions, search, pins, archive |
| `src/composer.swift` | message box: attachments, `/` and `@`, access, mode, model |
| `src/context.swift` | the context ring and its breakdown |
| `src/transcript.swift` | transcript, message actions, tool cards, trajectory view |
| `src/docs.swift`, `src/pdf.swift`, `src/deck.swift` | document tabs: Word and sheets, PDF, Mieru Slides |
| `src/picture.swift` | pictures: zoom and arrows, over the window and in a tab |
| `src/browser.swift`, `src/viewer.swift` | Browser tabs; pages for Markdown notes and media |
| `src/kitlite.swift`, `kit/` | Office files and Markdown: Rust `mieru-kit`; CSV and a Markdown fallback in Swift |
| `src/settings.swift` | Settings and Plugins windows |
| `src/panels.swift`, `src/term.swift` | Files, Terminal, Jobs, Info |
| `src/glass.swift`, `src/ui.swift`, `src/hover.swift` | look, colours, Markdown, controls, tooltips |
| `src/updater.swift` | self update |
| `src/reporter.swift` | problem and crash reports |

## Notes and limits

- **Not notarized.** Gatekeeper needs the one-time override above.
- **Browser** opens web pages and local files; a site that needs features WebKit withholds
  can be opened in your default browser from the toolbar. The agent can use it too
  (`browser_open`, `browser_read`, `browser_click`, `browser_type`, `browser_scroll`, `browser_back`),
  with a cursor of its own; **Stop** on the banner takes the page back for two minutes.

## Support Mieru

Mieru is free and made by one developer. If it helps you, you can support it through
[PayPal](https://paypal.me/ruzmn), [Saweria](https://saweria.co/ruzman) or
[GitHub Sponsors](https://github.com/sponsors/rnlyone), or from **Mieru › Support Mieru (Donate)…**
in the app.

## License

Mieru is [MIT](LICENSE). The bundled Ante engine is Apache 2.0
([`third_party/ante-LICENSE`](third_party/ante-LICENSE)). Mieru is not affiliated with
DeepSeek or Antigma Labs.
