# agent-pabrik

**A minimalist AI coding agent in Zig: one server, and a desktop window for it.** The server runs an agent loop —
prompt → model → tool call → result → answer — and serves that loop three ways: REST, SSE, and MCP. Sessions live
in SQLite. A run carries **ten small built-in tools**: `command` and `process`, four for files, two for the
session's plan, two for remembered notes — and an MCP catalog on top when one is configured.
The window is a thin client over that REST + SSE surface: a sidebar of chats that each carry their own folder and
model, and the conversation as cards.

Built on [kabelweb](https://github.com/ginwa123/kabelweb) (HTTP + SSE + client), [ruangsql](https://github.com/ginwa123/ruangsql)
(SQLite) and [zglint](https://github.com/ginwa123/zglint) (lint gate); the window adds [glinlandui](https://github.com/ginwa123/glinlandui)
(Cocoa/Metal, Wayland, Win32). Zig 0.16, nothing else.

```
                    ┌──────────────── agent-pabrik ────────────────┐
  POST /messages ──▶│ handlers → session service → agent loop       │
                    │                    │            │            │
  GET  /events ◀────│ SSE broker ◀───────┘            │            │
                    │                                 ▼            │
                    │                          provider (scripted  │
  POST /mcp    ────▶│  MCP dispatcher ──▶ registry ──▶ | openai)     │
  (stdio too)       │                        │                     │
                    │                        ▼                     │
                    │           built-in tools: sh -c, files,      │
                    │           plan, memory (+ MCP catalog)       │
                    │                                             │
                    │   SQLite: sessions, messages, plan, notes    │
                    └──────────────────────────────────────────────┘
```

## Quickstart

```sh
zig build

# the agent loop, end to end, with no network and no API key:
# in `scripted` mode the prompt IS the shell command
./zig-out/bin/agent-pabrik run --provider scripted --prompt "echo hello from the agent"

# a real model instead (any OpenAI-compatible /chat/completions endpoint)
export OPENAI_API_KEY=sk-...
./zig-out/bin/agent-pabrik run --provider openai --prompt "list the files here and tell me what this repo is"

# the server
./zig-out/bin/agent-pabrik serve --port 8791
```

`run` prints one JSON object on stdout (diagnostics go to stderr):

```json
{"session_id":"s_a588e5d800000000","status":"finished","steps":2,"tool_calls":1,
 "text":"The command finished.\n\n{...\"output\":\"$ echo hello from the agent\nhello from the agent\n[exit 0]\n\"}"}
```

## The window

The desktop app lives in [`ui/`](ui/) and talks to the server over the same REST + SSE surface. It is a separate
binary, so a headless box never needs the GUI toolchain: `zig build` builds the server, `zig build ui` builds the
window.

**One command runs both** — it builds them, starts the server in the background, waits until `/health` answers,
puts the window in front, and takes the server down when the window closes:

```sh
./scripts/app.sh              # add window flags if you want them: ./scripts/app.sh --settings
```

Every default stays with the binaries, so there is nothing to keep in step: the server listens on
`127.0.0.1:8791` and the window dials the same port. Set `AGENT_PABRIK_PORT`, `AGENT_PABRIK_PROVIDER` or
`AGENT_PABRIK_DATA_DIR` and the script follows.

Two terminals, if you would rather watch each half:

```sh
# 1. the server (scripted = offline; the prompt IS the shell command)
zig build
./zig-out/bin/agent-pabrik serve --provider scripted

# 2. the window
zig build ui
./zig-out/bin/agent-pabrik-ui        # + → pick a folder → type `pwd` → Enter
```

![the window: sidebar of chats, a transcript of you/agent/tool cards, the composer](ui/docs/screenshot.png)

It keeps a **sidebar** of recent chats (each with its folder and model), a **conversation** of your turns, the
agent's turns and each tool call, a **composer** that posts and then follows the session's SSE stream, and a
**settings pane** that edits the live config either as a form or as one JSON document:

![the settings pane: provider, model, endpoint, key, max steps, MCP and the tool list](ui/docs/settings.png)

The transcript is read, not dumped: a tool call and its output are **one line**, folded by default — the head says
`command · seq 1 5 · ok · exit 0 · 7 lines · show`, and one click opens the output — never a card, never a raw JSON
envelope. An answer is drawn as the markdown it is — headings, bullets and fenced code as code. Both the live stream
and the backlog go through the same parsers (`ui/src/tool_view.zig`, `ui/src/markdown.zig`), so reopening a chat
never redraws it differently.

Details — the MVVM split, the stream ownership rules, the settings validation, the headless E2E suite — are in
[`ui/README.md`](ui/README.md) and [`ui/AGENTS.md`](ui/AGENTS.md).

## The tools a run carries

Ten built-ins, each with a JSON Schema the model sees:

| tool | what it does |
| --- | --- |
| `command` | run a shell command (`/bin/sh -c`), foreground or `mode: "background"` |
| `process` | list, read or stop those background jobs |
| `read_file` | a file's text, one line window at a time (`offset`, `limit`, `total_lines`) |
| `write_file` | create or replace a file (`create_with_dir` for a missing parent) |
| `text_replace` | replace one exact string; an ambiguous match is refused unless `replace_all` |
| `remove_file` | delete a file, or a directory when `recursive` is true |
| `get_plan` | read this session's markdown plan |
| `update_plan` | write it whole (`content`) or edit one snippet (`old_text` + `new_text`) |
| `save_memory` | store a note with tags, in this data directory's SQLite |
| `load_memory` | search those notes by words, by tags, or by id |

The file tools resolve a relative path against the session's working directory and accept an absolute one; a read
stops at 512 KiB / 2000 lines and marks the cut. The plan lives on the session row and is re-read into the system
prompt **before every step**, so an `update_plan` mid-run is in the very next prompt and outlives a compaction.
Every agent may also name the tools it is allowed to use (`"tools": ["read_file", "get_plan"]` in its entry):
nothing named means every tool, `[]` means none, and the window's Settings pane has a `Tools` card that turns them on
and off. Notes belong to the process's data directory, not to one chat: `save_memory` here, `load_memory` in another
session. With an MCP catalog dialled, three more tools browse it — `search_tool`, `view_tool`, `call_tool` — and
without one they are absent.

## HTTP API

| method | path | what it does |
| --- | --- | --- |
| `GET` | `/health` | liveness + which provider/model is wired |
| `GET` | `/api/tools` | the tool registry, with each tool's JSON Schema |
| `POST` | `/api/sessions` | create a session (`{"title":"…"}` optional) |
| `GET` | `/api/sessions` | list sessions, newest first |
| `GET` | `/api/sessions/:id` | one session plus its transcript |
| `DELETE` | `/api/sessions/:id` | delete a session and its messages |
| `POST` | `/api/sessions/:id/messages` | append `{"content":"…"}` and start a run → `202` |
| `DELETE` | `/api/sessions/:id/run` | stop the run in flight (its command is killed too) |
| `GET` | `/api/sessions/:id/events` | **SSE** — every agent event for that session |
| `POST` | `/mcp` | **MCP** over JSON-RPC 2.0 (stateless, one request per POST) |

Errors are `application/problem+json` (`type`, `title`, `status`, `detail`).

### A run, over REST + SSE

```sh
SID=$(curl -s -X POST localhost:8791/api/sessions -d '{"title":"demo"}' | jq -r .id)
curl -sN localhost:8791/api/sessions/$SID/events &
curl -s -X POST localhost:8791/api/sessions/$SID/messages -d '{"content":"echo streamed-over-sse"}'
```

```
event: stream.ready
data: {"type":"stream.ready","session_id":"s_c37efe4800000000"}

event: message.added
data: {"type":"message.added","session_id":"s_c37…","message":{"role":"user","content":"echo streamed-over-sse",…}}

event: run.started
data: {"type":"run.started","session_id":"s_c37…"}

event: tool.started
data: {"type":"tool.started","session_id":"s_c37…","call_id":"call_1","tool":"command","arguments":"{\"command\":\"echo streamed-over-sse\"}"}

event: tool.finished
data: {"type":"tool.finished","session_id":"s_c37…","call_id":"call_1","tool":"command","ok":true,"output":"{\"ok\":true,\"exit_code\":0,…}"}

event: run.finished
data: {"type":"run.finished","session_id":"s_c37…","status":"finished","text":"The command finished.…","steps":2}
```

`POST /api/sessions/:id/messages` returns `202` immediately; the run happens on its own thread and everything it
does arrives over SSE. A second run on the same session is refused with `409` — one run in flight per session.
`GET /api/sessions/:id` and `agent-pabrik show` report that fact as `"running": true|false`, so a window never has
to guess a run's state from the transcript.

## MCP

The same registry, exposed to MCP clients over two transports.

**HTTP** — `POST /mcp`:

```sh
curl -s localhost:8791/mcp -d '{"jsonrpc":"2.0","id":1,"method":"initialize"}'
curl -s localhost:8791/mcp -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
curl -s localhost:8791/mcp -d '{"jsonrpc":"2.0","id":3,"method":"tools/call",
  "params":{"name":"command","arguments":{"command":"echo hi"}}}'
```

**stdio** — newline-delimited JSON-RPC on stdin/stdout, which is what a desktop MCP client spawns:

```json
{
  "mcpServers": {
    "agent-pabrik": {
      "command": "/absolute/path/to/agent-pabrik",
      "args": ["mcp"]
    }
  }
}
```

Supported: `initialize`, `ping`, `tools/list`, `tools/call`, `notifications/*` (acknowledged, no reply). Unknown
methods answer `-32601`. stdout carries replies only.

### agent-pabrik as an MCP client

The other direction too: `mcp_servers` in the config names servers this process dials **at startup**, and their
tools become callable by the agent.

```json
{
  "mcp_servers": {
    "files": { "command": "npx", "args": ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"] },
    "docs":  { "url": "https://mcp.example.com/mcp", "headers": { "Authorization": "Bearer …" } }
  }
}
```

- `command` (+ `args`) speaks stdio: the program is spawned, `initialize` → `notifications/initialized` →
  `tools/list` over newline-delimited JSON-RPC. A server that never answers is killed after 15 s.
- `url` speaks HTTP: one `POST` per JSON-RPC message, JSON or an SSE `data:` line answering it, and the
  `Mcp-Session-Id` the server hands back is echoed on every later request. `headers` are sent as given.
- Exactly one transport per entry; a name that must never be dialled is a startup line in the log, not a crashed
  process. `agent-pabrik tools` prints what was discovered and what stayed silent.

**The catalog, not the prompt.** MCP can add dozens of tools, so they are *not* put in the model's tool list.
With a non-empty catalog the agent gets three more tools:

| tool | what it does |
| --- | --- |
| `search_tool` `{query?, server?, limit?}` | case-insensitive match over tool names and descriptions |
| `view_tool` `{name}` | that tool's description and full parameter schema |
| `call_tool` `{name, arguments}` | runs it on its server and returns what the server said |

A tool discovered from server `files` is named `mcp_files_read_file`, which is also the name `call_tool` takes.
With **no** `mcp_servers` the agent has exactly one tool again — `command` — so the surface stays as small as the
config makes it. A save that changes the list is stored and written back; it takes effect on the next start
(`GET /api/config` reports `"restart_required": true`).

## Configuration

`agent-pabrik.json` (or `--config FILE`, or `AGENT_PABRIK_CONFIG`), then the environment, then flags — later wins.
The process knobs are the machine; **the models are the rest**:

```json
{
  "host": "127.0.0.1",
  "port": 8791,
  "data_dir": ".agent-pabrik",
  "model": "researcher",
  "agents": {
    "researcher": {
      "provider": "openai",
      "model": "gpt-4o-mini",
      "base_url": "https://api.openai.com/v1",
      "api_key": "sk-…",
      "max_steps": 8,
      "shell_timeout_sec": 30
    },
    "worker": {
      "provider": "anthropic",
      "model": "claude-sonnet-4-5",
      "base_url": "https://api.anthropic.com/v1",
      "api_key": "sk-ant-…"
    }
  }
}
```

- `model` names the agent a new chat starts on. Nothing else about an agent lives outside `agents`.
- Each entry carries **its own provider, its own endpoint, its own key and its own ceilings**, so one chat can run on
  OpenAI while another runs on Claude: a chat picks a model by name (the picker in the window, or
  `PATCH /api/sessions/:id {"model":"worker"}`). Nothing is configured per chat.
- `provider` is `scripted`, `openai` (any OpenAI-compatible `/chat/completions`: OpenAI, DeepSeek, Groq, OpenRouter,
  Ollama) or `anthropic` (`/v1/messages`, `x-api-key`, `tool_use` blocks).
- The object key is the name a chat stores; `model` is the vendor's own id (default: the key), so it is left out
  whenever it would only repeat the key.
- `GET /api/config` answers with the same document, each entry resolved to what a run would really use: `provider`,
  `base_url`, `max_steps`, `shell_timeout_sec`. A key is never sent back — not the key, not a flag about it — and a
  `PATCH` that names no key keeps the one already stored for that model.
- `PATCH /api/config {"model":"worker","base_url":"…","api_key":"…"}` changes that one model's entry, which is what
  the window's form does; `PATCH {"agents":{…}}` replaces the list, which is what its JSON face does.
- **A save is written back to the same file the process read** (`--config`, `AGENT_PABRIK_CONFIG`, or
  `./agent-pabrik.json`), so a restart brings back the models *and* their keys exactly as the window left them. The
  file is created or replaced at mode `0600` because it may carry a secret. `GET /api/config` still never echoes a
  key; its `persisted` field says whether the last change reached the file (a save that could not write it is live
  in this process and reported as not saved). A key that came from the environment is never copied into the file.

| env | meaning |
| --- | --- |
| `AGENT_PABRIK_HOST` / `_PORT` | bind address |
| `AGENT_PABRIK_DATA_DIR` | where `agent.sqlite` lives (default `.agent-pabrik`) |
| `AGENT_PABRIK_MODEL` | the model a new chat starts on |
| `AGENT_PABRIK_PROVIDER` / `_BASE_URL` / `_API_KEY` | the process defaults for a model that names none of its own; `OPENAI_API_KEY` is read too |
| `AGENT_PABRIK_MAX_STEPS` | the step ceiling for a model that names none of its own |

## Project instructions

A run reads the project's own rules from the directory it works in, so a chat opened on a repository already knows
its conventions — nothing is pasted by hand and nothing is configured.

- The directory is the session's `cwd` (the folder the window's `+` picks, `--cwd` on `agent-pabrik run`, or
  `{"cwd":"…"}` on `POST /api/sessions`). A session that names none works in the directory the server was started
  in — the same one its `command` calls inherit.
- `PABRIK.md`, `CLAUDE.md` and `AGENTS.md` are read from it, in that order (`src/agent/instructions.zig`),
  concatenated, and appended to the system prompt after `**Current working directory:** …`.
- A file that is absent contributes nothing, and one that cannot be read never fails a run. The loader is
  **read-only**: it never creates a missing file.
- The block is capped at 64 KiB; past that the prompt says the rest was cut instead of dropping it silently.
- Files are read on every run, so a rule edited in the editor applies to the next turn of a chat that is already
  open.

## The one tool

`command` — `{"command":"…","cwd":"/abs/path","timeout_sec":30,"stdin":"…","max_output":16384}` →
`{"ok":true,"exit_code":0,"timed_out":false,"truncated":false,"output_bytes":108894,"output":"…"}`. It is the only
tool a bare config gets; an `mcp_servers` list adds a catalog and the three tools that browse it (`search_tool`,
`view_tool`, `call_tool`), never one tool per MCP tool.

- Runs through `/bin/sh -c` (`cmd.exe /C` on Windows) as a **fresh, non-interactive shell**: `cd` does not carry
  over, so a call that needs a directory passes `cwd` (absolute, or the session's own).
- `timeout_sec` is 1–600 (default: the model entry's `shell_timeout_sec`). At the deadline the whole **process
  group** is killed, so a test runner's workers die with it.
- `max_output` caps **each stream** for that one call (1024–65536 bytes, default `shell_max_output_bytes` = 16 KiB).
  Past the cap the report keeps the **first and the last part** with a `[... N bytes elided ...]` marker and still
  says `output_bytes` — a build that ends in an error keeps the error.
- The drains read to end of stream even when they stop storing, so a truncated command still reports its **real
  exit code** instead of dying of SIGPIPE.
- `stdin` writes text to the command's own stdin before it is closed; omit it and stdin is closed.
- `env` adds variables for that one call on top of the inherited environment.
- stdout and stderr are reported separately (`stderr:` block), each bounded on its own.
- `mode: "background"` starts the command detached and returns at once with `job_id`, `pid` and `log_path`; the
  `process` tool reads the log (`op: "output"`) and ends it (`op: "stop"`). A background job's stdout and stderr go
  to one file in write order, and every job dies with the process that started it.
- A **foreground** command that leaves a child holding the pipes (`… &`) keeps the call open until its deadline and
  is reported as timed out — which is exactly what `mode: "background"` is for.
- A chat can be stopped from the window (or `DELETE /api/sessions/:id/run`): the loop ends at its next step and the
  command it is waiting on is killed, reported as `"cancelled": true`.

`process` — `{"op":"list"}` → every job with its pid, state, exit code and log size; `{"op":"output","id":"job_1"}`
→ that job's log tail; `{"op":"stop","id":"job_1"}` → the job's whole tree killed (a Job Object on Windows).

A model that asks for a tool that does not exist gets a message naming the ones that do.

## CLI

```
agent-pabrik serve [--host H] [--port P] [--data-dir DIR] [--provider scripted|openai]
agent-pabrik run --prompt "…" [--session ID] [--max-steps N]
agent-pabrik sessions
agent-pabrik show <session-id>
agent-pabrik cancel <session-id> [--server URL]
agent-pabrik tools
agent-pabrik mcp
```

## Tests

```sh
zig build test --summary all   # both suites: the server's behaviour tests and the window's unit + E2E
zig build test:backend         # the server alone — no window toolchain needed
zig build test:ui              # the window alone
zig build zginlint:check       # 0 findings over src, ui and build.zig, one comment line per block
```

CI runs three jobs: **server** on macOS, Windows and Linux (build, `test:backend`, lint, plus a CLI + MCP stdio
smoke), **ui** on the same three (build, `test:ui`, lint), and **smoke**, which builds both binaries from this tree,
serves the `scripted` provider, and runs the window's real REST round trip against it.

## License

MIT.
