# agent-pabrik-ui

A **desktop chat window** for [agent-pabrik](https://github.com/ginwa123/agent-pabrik), written in Zig 0.16
on [glinlandui](https://github.com/ginwa123/glinlandui) (Cocoa/Metal on macOS, Wayland on Linux, Win32 on
Windows).

The backend stays a headless REST/SSE service; this app is just a window onto it. It is deliberately small:
a **sidebar** of recent chats with a **New chat** button, and a **main pane** that is the conversation.

![the window: sidebar of chats, a transcript of you/agent/tool cards, the composer](docs/screenshot.png)

## What it does

- **New chat** opens the system folder picker and asks the backend for a session bound to that folder
  (`POST /api/sessions {"title","cwd"}`). Every tool the agent runs afterwards starts in that folder.
- **Recent chats** lists `GET /api/sessions` — title, age, message count, newest activity first — and opens
  the one you pick. The selected row is the one in the header.
- **The conversation** is the backend's transcript: your turns, the agent's turns, and each tool call with
  its output, drawn as cards. The pane follows the newest card, so a fresh turn is never below the fold.
- **Send** (or Enter) posts `POST /api/sessions/:id/messages`, and the window watches
  `GET /api/sessions/:id/events` — the backend's **SSE** stream. Every turn, tool call and run end is pushed
  as it happens, on a thread of its own, so there is no poll timer and nothing to wait for.
- **Settings** (sidebar) reads `GET /api/config` and changes it with `PATCH /api/config`: the provider
  (`scripted` / `openai`), the model, the endpoint, the API key (write-only — it is never sent back to the
  window), the step ceiling, and the **list of models a chat may pick**. The same pane shows both **MCP**
  entry points (`POST …/mcp` and `agent-pabrik mcp`) and the tool registry from `GET /api/tools`.
- **The settings are also one JSON document.** The pane edits the form or the document; the box can be
  copied out and pasted back (`Apply JSON`), which is how a whole config — models included — is moved
  between machines.
- **Each chat has its own model.** The header shows one chip per model and the active one in the accent;
  clicking another sends `PATCH /api/sessions/:id {"model": …}`, so this chat's next run asks it and no
  other chat is touched.
- A backend that is not running is reported in one sentence, and the window stays usable.

![the settings pane: provider, model, endpoint, key, max steps, MCP and the tool list](docs/settings.png)

## Quick start

```sh
# 1. the backend, in one terminal (scripted = offline; the prompt IS the shell command)
cd ../agent-pabrik && zig build
./zig-out/bin/agent-pabrik serve --port 8791 --provider scripted

# 2. the window
cd ../agent-pabrik-ui
zig build run                      # New chat → pick a folder → type `pwd` → Enter
```

With a real model, point the backend at any `/chat/completions` endpoint:

```sh
./zig-out/bin/agent-pabrik serve --provider openai --base-url https://api.openai.com/v1 --api-key sk-… --model gpt-4o-mini
```

Flags: `--base-url URL` (default `http://127.0.0.1:8791`), `--version`, `--help`.

## Proving it works without a window

`--smoke` runs the production client through one real REST round trip and prints the transcript. This is
what CI runs against a freshly built backend, and it is how you check a machine with no display:

```sh
./zig-out/bin/agent-pabrik-ui --smoke --cwd /tmp/some/project --prompt pwd
```

```
[user] pwd
[assistant] Running it.
[tool] $ pwd
/tmp/some/project
[exit 0]

[assistant] The command finished.
{"ok":true,"session_id":"s_…","cwd":"/tmp/some/project","messages":4}
```

## The gates

```sh
zig build                        # the app
zig build test                   # unit suite + headless E2E (the real App, driven by frames)
zig build zginlint:check         # the house style rules
```

The E2E suite boots the real `App` with a stub transport, a stub folder picker and a **scripted event
stream**, then clicks `app.newchat`, types into the field, presses Enter, and asserts on the **frames the
window produced** — `hasText("done: pwd")`, the tool card's output, and the fact that the turn ended. The
script only starts once the prompt is posted, which is what a backend does and what a poll timer would hide.

> Note: the pinned `zglint` build used here reports `0 finding(s) in 0 file(s)` — it walks no files at all,
> on this repo and on its sibling repos alike. The house rules are therefore also checked mechanically in
> review (one-line comment blocks, no `catch unreachable`, no bare `std.debug.print`, ≤2000 lines per file).

## Layout

```
src/main.zig          the entry point: window, Host, `--base-url`, `--smoke`
src/app.zig           the Activity: owns the client and the ViewModel, declares `content`
src/view_model.zig    the only place state is written; every public fn is an intent
src/view.zig          pure declaration: sidebar, transcript, composer
src/api.zig           the REST surface behind one injectable transport (kabelweb, or a stub)
src/sse.zig           the event stream: one SSE connection per chat, read on its own thread, parsed per frame
src/job.zig           one call off the frame loop (`std.Io.concurrent`), collected when it lands
src/wire.zig          the backend's JSON read into owned values
src/smoke.zig         the no-window round trip CI runs
src/e2e_test.zig      the acceptance path, headless
src/font.zig          the embedded face (Source Sans 3), installed before the first frame
```

## License

MIT. The embedded face is Source Sans 3 (SIL Open Font License 1.1).
