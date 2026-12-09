# AGENTS.md — working on agent-pabrik

`agent-pabrik` is a **minimalist AI coding agent**: one server, and a desktop window onto it. The server runs an
agent loop (model → tool call → tool result → answer), exposes it over REST + SSE, keeps every session in SQLite,
and offers its stateless tools to MCP clients over HTTP or stdio. A run carries ten built-ins — `command` and
`process`, four file tools, the plan pair, the memory pair — and nothing else unless an MCP catalog is dialled.
Ten small tools in three files, no framework machinery. The window (`ui/`) is a client of that surface and nothing
more; its own rules live in [`ui/AGENTS.md`](ui/AGENTS.md).

## Stack, and nothing else

| concern | dependency |
| --- | --- |
| HTTP server (REST + SSE) + libcurl client | `kabelweb` (`@import("kabelweb")`, pinned by url + hash) |
| SQLite | `ruangsql` → `@import("databases").database`, built with `-Ddb_used=sqlite` |
| Lint gate | `zginlint` (`@import`-free CLI, pinned by url + hash) |
| Everything else | std only |

## The rules of this repo

1. **A comment block is ONE line.** `zig build zginlint:check` runs `zginlint --max-comment-lines 1` over `src`,
   `ui` and `build.zig` — one count for both trees, `0 finding(s) in 39 file(s)` — and any finding fails the run.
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
8. **A window change ships with an E2E test — the glinlandui devtool is the Playwright of this repo.** Drive the
   real nodes in `ui/src/e2e_test.zig` (`glinlandui.testing.Driver`: `click`, `typeText`, `key`, `hasText`) instead
   of trusting a unit test's opinion; `agent-pabrik-ui --dev --do=click:app.settings --do=type:settings.api_key:sk-x --text`
   runs the same tree headlessly against a live backend when the bug has to be seen to be believed. Assert the
   **words** the person reads (`driver.expectText("command")`), not only that a node id exists: `assert(exists("app.settings.tool.0"))`
   stayed green for ten rows of `▯▯▯▯▯▯▯`, because a node can be there with its text painted as boxes.

## Layout

```
src/main.zig              process entry: argv → cli.run, one JSON object out
src/root.zig              the module surface + the test{} block that reaches every file
src/config.zig            Config: defaults ← agent-pabrik.json ← env ← flags; ModelConfig = one vendor per model
src/child.zig             spawn helpers: occupyStandardInput, and the tree-kill handle (job object / process group)
src/windows_job.zig       the Win32 calls behind that handle, compiled only on a Windows target
src/{log,ids,clock,json}.zig   the injected infrastructure (no globals, no hidden state)
src/agent/message.zig     the transcript: role, content, tool_calls, tool_call_id, at_ms
src/agent/tool.zig        Definition / Call / Outcome / Tool / Registry — the tool seam
src/agent/loop.zig        the run: ask the model, execute tool calls, append results, stop when it answers
src/agent/instructions.zig  PABRIK.md/CLAUDE.md/AGENTS.md from the run's cwd → the system prompt
src/agent/catalog.zig     Entry{tool, server} + Catalog: find / search / suggest over the discoverable tools
src/tools/command.zig     the shell: /bin/sh -c (cmd.exe /C), drain both pipes, kill at the deadline
src/tools/jobs.zig        background commands: one log file each, a reaper per job, stop on request
src/tools/process_tool.zig  the process tool: list / output / stop over those jobs
src/tools/file_tools.zig  read_file / write_file / text_replace / remove_file — cwd-relative, reads capped
src/tools/plan_tools.zig  get_plan / update_plan — the session's plan, on its `sessions.plan` column
src/tools/memory_tools.zig  save_memory / load_memory — notes in the `memories` table, LIKE search + tags
src/tools/catalog_tools.zig  search_tool / view_tool / call_tool — the three that browse a catalog
src/tools/mcp_tool.zig    one MCP tool as a tool: mcp_<server>_<tool> forwards to its client
src/provider/             provider.zig (interface + the wire helpers), scripted.zig (offline demo), openai.zig
                          (chat/completions, and the one-turn fallback), responses.zig (/responses), routes.zig
                          (the learned-route memo), anthropic.zig (messages)
src/session/store.zig     SQLite: sessions + messages, the only place that speaks SQL
src/session/service.zig   live sessions, append-and-persist, one run in flight per session
src/mcp/server.zig        JSON-RPC 2.0 dispatcher (initialize, ping, tools/list, tools/call) — the server side
src/mcp/stdio.zig         the same dispatcher over newline-delimited stdin/stdout
src/mcp/client.zig        the client side: Transport seam, handshake, tools/list, tools/call (mutex-serialised)
src/mcp/stdio_client.zig  spawn + newline JSON-RPC matched by id + a 15 s handshake watchdog
src/mcp/http_client.zig   one POST per message, session-id echo, JSON or SSE `data:` reply
src/mcp/pool.zig          dial every configured server, collect their tools, report the ones that stayed silent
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
ui/src/main.zig           window, Host, `--base-url`, `--smoke`, `--dev` (the glinlandui devtool)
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
zig build test --summary all     # everything: 211 server + 86 window tests, prints "N/N tests passed"
zig build test:backend           # the server alone
zig build test:ui                # the window alone, unit suite + headless E2E
zig build zginlint:check         # prints "0 finding(s) in 59 file(s)"
```

Thresholds to expect: **211 server tests, 86 window tests, 297 in `zig build test`**, and the lint count is the
number of files both trees hold (`src` 43, `ui` 15, plus `build.zig`). If the count drops, something stopped being
linted — that is a failure even when it says `0 finding(s)`.

Plus, on macOS, prove the thing still works end to end:

```sh
./zig-out/bin/agent-pabrik run --provider scripted --prompt "echo hi" --data-dir /tmp/ap
./zig-out/bin/agent-pabrik serve --port 8791 --data-dir /tmp/ap &
curl -sN http://127.0.0.1:8791/api/sessions/$SID/events &

# the window, driven headlessly by the glinlandui devtool: real nodes, real backend, tree on stdout
./zig-out/bin/agent-pabrik-ui --dev --base-url http://127.0.0.1:8791 \
  --do=click:app.settings --do=type:settings.api_key:sk-live --text

# the same devtool, inside a live window: right-click any node → "Inspect element" (or GLIN_DEVTOOLS=1)
./zig-out/bin/agent-pabrik-ui --inspect
```

## Adding a tool

One file under `src/tools/`, exporting a `definition` (name, description, JSON Schema) and an `asTool()` whose
`invoke` returns `{ ok, output }` — a refusal via `tool.fail`, never a bare error, because the model reads the text.
Then list it in `App.builtinDefinitions` and in `App.exposedTools` (both arrays are the same order, and
`builtin_tools` in `app.zig` is the count), and add it to `cli/runner.zig`'s `serveMcp` if a session-less MCP
client may reach it. Nothing else changes: the `tools` CLI, `/api/tools`, the loop and MCP `tools/list` all read
those two arrays. A tool that acts on the session rather than the disk takes `ctx.session_id` from
`tool.Context`; a tool that needs the database holds a `*session.Store` set in `App.init`. Keep the count honest —
this repo stays small because every tool earns its description.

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
- A failed model call is a transcript entry with `role: "error"` (`message.Role.@"error"`): the loop writes the
  provider's own words there, the chat shows it in the danger colour, and both providers skip it when rendering a
  request — a note for the person must never reach the vendor.
- Reasoning is display data. A model entry may name `reasoning_effort` (OpenAI-compatible `chat/completions`) or
  `thinking` + `thinking_budget` (Anthropic); the reply's own words land in `message.reasoning`, are persisted,
  streamed and shown dimmed above the answer. OpenAI-compatible vendors never get it back (DeepSeek's own API 400s
  on a replayed `reasoning_content`). Anthropic is the exception: its thinking blocks carry a signature, and the
  API refuses a tool result whose last assistant turn lost them — so `reasoning_raw` is the exact JSON, re-emitted
  before the text and tool blocks. Only `reasoning_effort` belongs in a chat-completions body: `thinking` and
  `enable_thinking` there are not part of the protocol.
- Ownership at a seam is explicit: `Broker.send` borrows the payload, `Broker.publish` frees what it rendered.
  Mixing the two is how an "Invalid free" panic reaches production.
- ruangsql does **not** commit its sqlite3 amalgamation (`.gitignore` says `/vendor/`, fetched by
  `scripts/fetch-vendor-sqlite3.sh`), so a URL+hash consumer gets an empty `vendor/sqlite3/`. Linux and this Mac
  take the system libsqlite3 path and never notice; **Windows (and a clean macOS runner) must have the
  amalgamation in `zig-pkg/databases-*/vendor/sqlite3/` before `zig build`** — that is exactly what CI does, and
  `zig build -Dsqlite-vendor=true` reproduces the vendored path locally in one command.
- **A truncated `command` keeps both ends and still reports the truth.** The capture keeps the first half and a
  rolling last half of each stream, marks the gap, and reports `output_bytes`; reading to end of stream is what keeps
  a cut output from SIGPIPE-ing the child into `exit_code: null`. Closing the pipe at the cap used to turn a
  successful `git log` into "failed".
- **A child's stdin pipe needs fd 0 claimed first** — `src/child.zig`'s `occupyStandardInput` (Zig's spawn would
  otherwise dup2 onto a no-op fd 0 when the parent started with stdin closed). `command` uses it only when a call
  passes `stdin`, and the MCP stdio client uses it always.
- **The plan is a session column, and the loop re-reads it before every step.** `sessions.plan` holds the markdown;
  `update_plan` writes it whole or edits one snippet, `get_plan` reads it back, and `loop.Deps.plan` (a
  `PlanReader` bound to the store and the session id in `App.runNow`) is asked again each iteration, so
  `instructions.withPlan` puts an edit made mid-run into the very next prompt — that is what survives a compaction.
  `tool.Context.session_id` is the only plumbing: a plan tool refuses a call with no session instead of guessing.
- **The settings document carries the key; the Koneksi field does not.** `GET /api/config` emits `api_key` per agent
  (the value the config file holds, beside `base_url`) plus `api_key_set`, which stays the card dot's signal and is
  stripped from the document by `wire.withoutViewFlags` — a view flag is not config, and it must never reach a file a
  person saves. A key the environment supplied is never written to disk, so it never appears in the document; the
  flag covers it. The card's own field stays a *replacement* field (placeholder "Key tersimpan · ••••••••"), so the
  window never puts a stored secret in a text box — the JSON face is the one place the value is visible.
- **A memory is a note in the same SQLite, searched with LIKE.** `memories(content, tags, created_at)` is per
  data directory, not per chat, and it has no FTS5 (the vendored amalgamation may not compile it in) — every word
  becomes `LIKE '%word%' ESCAPE '\'`, so `%` and `_` in a search are the characters typed, not wildcards. `limit`
  is capped at 50, `total_count` says what the page left out.
- **An agent may carry its own tool list.** `agents.<name>.tools` names built-ins; a missing key means every tool and
  `[]` means none. `App.apply` turns that list into a bit mask per model row (`App.toolsFor`) and `App.exposedFor`
  filters the run's registry by it, so a restricted agent's prompt is smaller and its `command` is really absent. A
  name that is not a built-in is refused with `error.UnknownTool` instead of being dropped silently; the catalog
  browsers stay reachable either way.
- **An MCP tool is not in the prompt.** MCP can add dozens of tools, so they live in `agent/catalog.zig` and reach
  the model through `search_tool` → `view_tool` → `call_tool`; `App.exposedTools` adds those three only when the
  catalog is non-empty, so a bare config exposes the ten built-ins and nothing more. A tool found on server `fs`
  is named `mcp_fs_<tool>`, and `call_tool` takes that name.
- **A process started with stdin closed hands its stdio server a dead fd 0.** Zig's `spawn` dup2s the stdin pipe
  onto fd 0, and `dup2(0, 0)` is a no-op that leaves `CLOEXEC` set, so the pipe is closed at exec. `Stdio.spawn`
  opens `/dev/null` first to claim fd 0 for the duration of the spawn (`occupyStandardInput`). CI and any daemon
  started without a stdin hit this; a terminal does not.
- **A background job belongs to its process, and dies with it.** `jobs.zig` writes one log per job (stdout and
  stderr to the same fd, so the order survives), keeps a reaper thread inside `child.wait`, and kills the process
  group — or the Windows job object — on stop and on `App.deinit`. A model that wants a server must say
  `mode: "background"`: `&` in a foreground call holds the pipes and reads as a timeout.
- **A cancelled chat kills the command it is waiting on.** `Service.beginRun` allocates one `std.atomic.Value(bool)`
  per run; the loop checks it between steps and the shell watchdog polls it every 20 ms, so `DELETE
  /api/sessions/:id/run` ends both. The flag dies with `endRun`, which runs after the loop returns.
- **The project's rules are read from the run's cwd, not from the server's install directory.**
  `src/agent/instructions.zig` loads `PABRIK.md`/`CLAUDE.md`/`AGENTS.md` from `session.cwd` (the process directory
  when the session names none, which is what `command` inherits too) and `App.runNow` hands the result to the loop as
  `system_prompt`. It opens files only — a missing rule file stays missing, since creating one would be a write the
  person never asked for. `.limited(64 KiB)` with `Reader.appendRemaining` keeps the cut prefix (`allocRemaining`
  throws it away on `StreamTooLong`), and the marker says the rest was cut.
- `mcp_servers` is startup config: `PATCH /api/config` stores it, writes it back, and answers
  `"restart_required": true`. The running pool is not re-dialled — reconnecting under live runs would need a lock
  around every catalog lookup for a feature nobody asked to be instant.
- **A comptime `if` with an early return does not prune what follows.** `if (builtin.os.tag == .windows) return null;`
  still leaves the rest of the function compiled on Windows, so a `std.posix.*` call after it fails there. Select the
  implementation by type (`const impl = if (windows) struct {…} else struct {…}`) or put the posix branch in an
  `else` — that is how `child.zig` and `jobs.zig` do it, and how `command.zig` always did. A test that skips says
  `return error.SkipZigTest`, never `testing.SkipZigTest`: Windows compiles every test body.
- **A test that runs a shell command must spell it per platform.** `echo $VAR` prints the literal under `cmd.exe /C`
  (Git's `usr/bin` is on the runner's PATH, so `cat` and `seq` work and hide the difference). Use `%VAR%` on
  Windows; otherwise the test passes locally and fails only in CI.
- Windows also needs `curl` **and** `openssl` in vcpkg (`C:/vcpkg/installed/x64-windows`): kabelweb's server
  half references `SSL_*` from its HTTP/2 TLS module, and its probe only takes the system path when both headers
  are present — otherwise the link dies on 12 undefined `SSL_*` symbols. `.github/workflows/ci.yml` installs both
  before building.
- **`--data-dir` does not move the config file — `--config` does.** A save writes to the path `resolveConfig`
  chose: `--config`, else `AGENT_PABRIK_CONFIG`, else `./agent-pabrik.json` under the **process's cwd**. So a
  scratch `serve --data-dir /tmp/x` started from the repo still rewrites the repo's own `agent-pabrik.json`, key
  and all; pass `--config /tmp/x/agent-pabrik.json` when the DB is meant to be scratch too.
- **A label's bytes must live in the model, not in a copy — the Tools card shipped ten rows of `▯▯▯▯▯▯▯`.** `const row =
  vm.settings.toolsView()[i]` copies the struct onto the stack, `row.name[0..len]` is a slice into that dead copy,
  and a widget keeps only the pointer, so the frame painted after the closure returned and every row read the same
  reused slot (a temporary print showed one identical `ptr` for all ten). The fix is a pointer, never a bigger
  buffer or a `dupe`: `&vm.settings.toolsView()[i]`, `for (slice) |*item|`. The same bug hides in `const s = vm.settings;`
  followed by `s.text()`, and in a click handler slicing `view[i].name` out of its own copy. It is a *rendering*
  fault, so `ui/AGENTS.md` carries the wording and an E2E that asserts `driver.expectText("command")` — proven to
  fail on the copy and pass on the pointer.
- **A gateway can carry a turn on `/chat/completions` and refuse its tool result — the `/responses` sibling answers it.**
  Proved live against `https://opencode.ai/inference/go/openai/v1` (`subq-savant-1.4-free`): replaying a session whose
  13th input item is a `command` result 400s with `Upstream request failed: [validation_error] Validation failed:
  input/13/output: must be string; … must match a schema in anyOf` for **any** non-empty tool content — `"ok"`,
  a newline, 1000 `a`s — and 200s when every tool output is the empty string. So it is not the transcript that is
  wrong, it is the route. `openai.zig` therefore keeps a one-turn fallback: a non-2xx chat reply re-runs the same turn
  on `{base_url}/responses` with `responses.zig`'s body (`input` items, `function_call`, `function_call_output`), a
  404/405 there means the endpoint has no such route and the chat refusal stays the answer, and a success is remembered
  per `(model, base_url)` in `routes.zig` (32 entries, mutex-guarded) held on `App.routes`, so a later run starts on
  the route that works. `detail` reports whichever route answered last.
- **`std.json.Stringify` turns a `[]const u8` that is not valid UTF-8 into an ARRAY OF NUMBERS**, so a tool result
  carrying a stray byte (`cat` of a binary, a capture cut mid-codepoint) reaches the wire as `"content":[127,69,…]`
  and the vendor answers `must be string; must be array; must match a schema in anyOf`. Never stringify raw tool text:
  `provider.writeJsonText` / `sanitizeUtf8` replace every invalid sequence with U+FFFD first, and a tool message always
  writes `content` — an omitted field reads as a malformed result on a `/responses` route that maps it to `output`.
