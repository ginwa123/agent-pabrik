# AGENTS.md — working on agent-pabrik

`agent-pabrik` is a **minimalist AI coding agent**: one server, and a desktop window onto it. The server runs an
agent loop (model → tool call → tool result → answer), exposes it over REST + SSE, keeps every session in SQLite,
and offers its one tool to MCP clients over HTTP or stdio. There is exactly one tool — `command` — and that is
deliberate. Small surface, small files, no framework machinery. The window (`ui/`) is a client of that surface and
nothing more; its own rules live in [`ui/AGENTS.md`](ui/AGENTS.md).

## Stack, and nothing else

| concern | dependency |
| --- | --- |
| HTTP server (REST + SSE) + libcurl client | `kabelweb` (`@import("kabelweb")`, pinned by url + hash) |
| SQLite | `ruangsql` → `@import("databases").database`, built with `-Ddb_used=sqlite` |
| Lint gate | `zginlint` (`@import`-free CLI, pinned by url + hash) |
| Everything else | std only |

## The rules of this repo

1. **A comment block is ONE line.** `zig build zginlint:check` runs `zginlint --max-comment-lines 1` over `src`,
   `ui` and `build.zig` — one count for both trees, `0 finding(s) in 38 file(s)` — and any finding fails the run.
   A block is a run of comment-only lines, so a two-line explanation already fails. No suppression, no baseline.
2. **A file may carry at most 2000 code lines** (`zginlint/max-file-lines`). When a file reaches that, split it
   by seam (store / service / handlers), never by line count.
3. **No `catch unreachable`** (`zginlint/no-catch-unreachable`) — use `catch @panic("why")` or propagate.
4. **No `std.debug.print` in production code** (`zginlint/no-std-debug-print`). Use `src/log.zig`; a `test` block
   may print, but a green run must stay silent (stderr bytes from a passing test are relayed as a failure block).
5. **Tests assert behaviour, never contracts.** A test says: given this situation, when this happens, this
   observable outcome results. No "the function exists", no "the constant is X", no counting collaborator calls.
   Every hidden input (clock, generator, io, allocator) is injected, so a test is deterministic.
6. **Every feature has a CLI command.** `agent-pabrik serve | run | sessions | show | tools | mcp`. A feature an
   agent can only reach through a socket is not finished — `mcp` exists for exactly that reason.
7. **stdout is a machine channel.** CLI commands print one JSON object on stdout and nothing else; diagnostics go
   to stderr. Exit `0` on success, non-zero on failure, so a shell can branch without parsing JSON.

## Layout

```
src/main.zig              process entry: argv → cli.run, one JSON object out
src/root.zig              the module surface + the test{} block that reaches every file
src/config.zig            Config: defaults ← agent-pabrik.json ← env ← flags
src/{log,ids,clock,json}.zig   the injected infrastructure (no globals, no hidden state)
src/agent/message.zig     the transcript: role, content, tool_calls, tool_call_id, at_ms
src/agent/tool.zig        Definition / Call / Outcome / Tool / Registry — the tool seam
src/agent/loop.zig        the run: ask the model, execute tool calls, append results, stop when it answers
src/tools/command.zig     the ONE tool: /bin/sh -c (cmd.exe /C), drain both pipes, kill at the deadline
src/provider/             provider.zig (interface), scripted.zig (offline demo), openai.zig (chat/completions)
src/session/store.zig     SQLite: sessions + messages, the only place that speaks SQL
src/session/service.zig   live sessions, append-and-persist, one run in flight per session
src/mcp/server.zig        JSON-RPC 2.0 dispatcher (initialize, ping, tools/list, tools/call)
src/mcp/stdio.zig         the same dispatcher over newline-delimited stdin/stdout
src/http/problem.zig      RFC 9457-style problem+json
src/http/sse.zig          per-session fan-out + event rendering
src/http/handlers.zig     HTTP → service. No business rules here.
src/http/server.zig       kabelweb wiring + the route table
src/app.zig               one App: db, sessions, tool, model, broker, and the background run
src/cli/                  args.zig (pure argv parsing) + runner.zig (the commands)
```

The window is its own module under `ui/`; its rules, and the traps this toolkit sets, are in
[`ui/AGENTS.md`](ui/AGENTS.md).

```
ui/src/main.zig           window, Host, `--base-url`, `--smoke`
ui/src/app.zig            the Activity: owns the client and the ViewModel, declares `content`
ui/src/view_model.zig     the only place the window's state is written; every public fn is an intent
ui/src/view.zig           pure declaration: sidebar, transcript, composer, settings pane
ui/src/api.zig            REST behind one injectable transport (kabelweb, or a stub)
ui/src/sse.zig            the event stream: one SSE connection per chat, read on its own thread
ui/src/job.zig            one call off the frame loop, collected when it lands
ui/src/wire.zig           the server's JSON read into owned values
ui/src/smoke.zig          the no-window round trip the smoke job runs
ui/src/e2e_test.zig       the acceptance path, headless
```

## Gates — all green before you call it done

```sh
zig build                        # the server (no window toolchain needed)
zig build ui                     # the window, into zig-out/bin/agent-pabrik-ui
zig build test --summary all     # everything: 89 server + 34 window tests, prints "N/N tests passed"
zig build test:backend           # the server alone
zig build test:ui                # the window alone
zig build zginlint:check         # prints "0 finding(s) in 38 file(s)"
```

Thresholds to expect: **89 server tests, 34 window tests, 123 in `zig build test`**, and the lint count is the
number of files both trees hold (`src` 26, `ui` 12, plus `build.zig`). If the count drops, something stopped being
linted — that is a failure even when it says `0 finding(s)`.

Plus, on macOS, prove the thing still works end to end:

```sh
./zig-out/bin/agent-pabrik run --provider scripted --prompt "echo hi" --data-dir /tmp/ap
./zig-out/bin/agent-pabrik serve --port 8791 --data-dir /tmp/ap &
curl -sN http://127.0.0.1:8791/api/sessions/$SID/events &
```

## Adding a tool

One file under `src/tools/`, exporting a `definition` (name, description, JSON Schema) and an `invoke` that
returns `{ ok, output }`. Register it in `App.init` by growing the `tools` array, and in `cli/runner.zig`'s
`listTools`/`serveMcp` if the CLI should reach it. Nothing else changes: the agent loop, the SSE events, the
`/api/tools` route and MCP `tools/list` all read the same registry. Keep the tool count honest — the point of
this repo is one sharp tool.

## Zig 0.16 gotchas this repo already paid for

- `std.Thread.Mutex` does not exist → `std.Io.Mutex` (`.init`, `lockUncancelable(io)`, `unlock(io)`).
- `std.fmt.allocPrintZ` is gone → `allocPrint` + `allocator.dupeZ`.
- `std.json.parseFromSliceLeaky` defaults to `.alloc_if_needed`, so strings **alias the input**; pass
  `.allocate = .alloc_always` when the buffer dies before the parsed value does.
- `std.ArrayList(T)` is `.empty` and its methods take the allocator; `std.Io.File.reader`/`writer` need a
  caller-owned buffer that outlives them.
- A SQLite text column bound with an empty slice is **NULL** in ruangsql → never declare `NOT NULL` on
  `content` / `tool_calls` / `tool_call_id`.
- An SSE handler must return `error.WouldBlock` after the handshake; the `SseManager` owns the fd from there.
- Ownership at a seam is explicit: `Broker.send` borrows the payload, `Broker.publish` frees what it rendered.
  Mixing the two is how an "Invalid free" panic reaches production.
- ruangsql does **not** commit its sqlite3 amalgamation (`.gitignore` says `/vendor/`, fetched by
  `scripts/fetch-vendor-sqlite3.sh`), so a URL+hash consumer gets an empty `vendor/sqlite3/`. Linux and this Mac
  take the system libsqlite3 path and never notice; **Windows (and a clean macOS runner) must have the
  amalgamation in `zig-pkg/databases-*/vendor/sqlite3/` before `zig build`** — that is exactly what CI does, and
  `zig build -Dsqlite-vendor=true` reproduces the vendored path locally in one command.
- Windows also needs `curl` **and** `openssl` in vcpkg (`C:/vcpkg/installed/x64-windows`): kabelweb's server
  half references `SSL_*` from its HTTP/2 TLS module, and its probe only takes the system path when both headers
  are present — otherwise the link dies on 12 undefined `SSL_*` symbols. `.github/workflows/ci.yml` installs both
  before building.
