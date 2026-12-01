# agent-pabrik

**A minimalist AI coding agent backend in Zig.** One process runs an agent loop — prompt → model → tool call →
result → answer — and serves that loop three ways: REST, SSE, and MCP. Sessions live in SQLite. There is exactly
**one tool**: `command`, which runs a shell command and returns what it printed.

Built on [kabelweb](https://github.com/ginwa123/kabelweb) (HTTP + SSE + client), [ruangsql](https://github.com/ginwa123/ruangsql)
(SQLite) and [zglint](https://github.com/ginwa123/zglint) (lint gate). Zig 0.16, no other dependencies.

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
                    │                  command tool (sh -c)        │
                    │                                             │
                    │   SQLite: sessions, messages                 │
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

## Configuration

`agent-pabrik.json` (or `--config FILE`, or `AGENT_PABRIK_CONFIG`), then the environment, then flags — later wins:

```json
{
  "host": "127.0.0.1",
  "port": 8791,
  "data_dir": ".agent-pabrik",
  "provider": "openai",
  "model": "gpt-4o-mini",
  "base_url": "https://api.openai.com/v1",
  "api_key": "sk-…",
  "max_steps": 8,
  "shell_timeout_sec": 30
}
```

| env | meaning |
| --- | --- |
| `AGENT_PABRIK_HOST` / `_PORT` | bind address |
| `AGENT_PABRIK_DATA_DIR` | where `agent.sqlite` lives (default `.agent-pabrik`) |
| `AGENT_PABRIK_PROVIDER` | `scripted` (offline demo) or `openai` |
| `AGENT_PABRIK_MODEL` / `_BASE_URL` / `_API_KEY` | model wiring; `OPENAI_API_KEY` is read too |
| `AGENT_PABRIK_MAX_STEPS` | tool-call rounds before the loop gives up |

## The one tool

`command` — `{"command":"…","cwd":"/abs/path","timeout_sec":30}` → `{"ok":true,"exit_code":0,"timed_out":false,
"truncated":false,"output":"…"}`.

Runs through `/bin/sh -c` (`cmd.exe /C` on Windows), drains stdout and stderr on their own threads, caps the
output (16 KiB by default), and kills the process group at the deadline. `cwd` must be absolute. A model that
asks for a tool that does not exist gets a message naming the ones that do.

## CLI

```
agent-pabrik serve [--host H] [--port P] [--data-dir DIR] [--provider scripted|openai]
agent-pabrik run --prompt "…" [--session ID] [--max-steps N]
agent-pabrik sessions
agent-pabrik show <session-id>
agent-pabrik tools
agent-pabrik mcp
```

## Tests

```sh
zig build test --summary all   # behaviour tests: the loop, the tool, the store, the service, the CLI, MCP
zig build zginlint:check       # 0 findings, max one comment line per block
```

CI runs all three on **macOS, Windows and Linux**, plus a CLI + MCP stdio smoke test.

## License

MIT.
