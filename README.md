# agent-pabrik-ui

A **desktop chat window** for [agent-pabrik](https://github.com/ginwa123/agent-pabrik), written in Zig 0.16
on [glinlandui](https://github.com/ginwa123/glinlandui) (Cocoa/Metal on macOS, Wayland on Linux, Win32 on
Windows).

The backend stays a headless REST/SSE service; this app is just a window onto it. It is deliberately small:
a **sidebar** of recent chats with a **New chat** button, and a **main pane** that is the conversation.

```
┌─ agent-pabrik ────────────┬────────────────────────────────────────────────┐
│ New chat                  │  demo-project                                  │
│                           │  /tmp/pabrik/project                           │
│ ▸ demo-project  now · 4   │                                                │
│                           │  you     pwd                                   │
│                           │  agent   Running it.                           │
│                           │  tool    $ pwd                                 │
│                           │          /tmp/pabrik/project                    │
│                           │          [exit 0]                              │
│                           │  agent   The command finished.                 │
│                           │                                                │
│ looking for agent-pabrik… │  [ ask the agent to do something… ]   [ Send ] │
└───────────────────────────┴────────────────────────────────────────────────┘
```

## What it does

- **New chat** opens the system folder picker and asks the backend for a session bound to that folder
  (`POST /api/sessions {"title","cwd"}`). Every tool the agent runs afterwards starts in that folder.
- **Recent chats** lists `GET /api/sessions` — title, age, message count — and opens the one you pick.
- **The conversation** is the backend's transcript: your turns, the agent's turns, and each tool call with
  its output, drawn as cards.
- **Send** (or Enter) posts `POST /api/sessions/:id/messages` and then polls `GET /api/sessions/:id` every
  300 ms while the run is in flight, so the tool call, its output and the answer appear as they land.
- A backend that is not running is reported in one sentence, and the window stays usable.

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

The E2E suite boots the real `App` with a stub transport and a stub folder picker, then clicks
`app.newchat`, types into the field, presses Enter, and asserts on the **frames the window produced** —
`hasText("done: pwd")`, the tool card's output, and the fact that the turn ended.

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
src/job.zig           one call off the frame loop (`std.Io.concurrent`), collected when it lands
src/wire.zig          the backend's JSON read into owned values
src/smoke.zig         the no-window round trip CI runs
src/e2e_test.zig      the acceptance path, headless
src/font.zig          the embedded face (Source Sans 3), installed before the first frame
```

## License

MIT. The embedded face is Source Sans 3 (SIL Open Font License 1.1).
