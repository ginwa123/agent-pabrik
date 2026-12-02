# AGENTS.md — agent-pabrik-ui

Rules for anyone (human or agent) changing this window.

## The non-negotiables

1. **macOS works first.** `zig build` and `zig build test` must pass **here** before a change is called done.
   Never describe a build as working unless you ran it and saw it exit 0.
2. **A comment block is at most ONE line.** As many single-line comments as you like; a blank line or a line
   of code ends a block. This includes `//!` and `///`.
3. **No `.zig` file may exceed 2000 lines**, and this app aims for under 1000. Split the module instead.
4. **MVVM is the law.** Only `view_model.zig` writes state. `view.zig` declares and raises intents and never
   assigns a field — the one exception is the input widgets' own contract (`vm.field.value`, and the height a
   multiline field needs for the lines it holds). `app.zig` holds no widget code, and `main.zig` is the only
   `pub fn main`.
5. **`api.zig`, `job.zig` and `wire.zig` are pure.** Nothing under them imports a widget, a window or a draw
   call, which is what lets every rule in them be tested without a display.
6. **The backend is not this repo.** No endpoint is added here to make the UI easier; the UI talks to the
   REST surface agent-pabrik already serves.
7. **No `catch unreachable` and no bare `std.debug.print`.** A failure a person can hit gets a sentence in
   the sidebar's status line; a diagnostic goes through `glinlandui.log`.

## Verify before you report

```sh
zig build                  # the app
zig build test --summary all   # unit + headless E2E
zig build zginlint:check   # the house style gate
zig fmt --check build.zig src
```

`zginlint` now reports the files it read, not the files that had a finding: `0 finding(s) in 13 file(s)` is
a clean tree, `0 in 0` would mean nothing was read. It does walk `src` (and `build.zig`), so the count is a
check in itself — if it stops saying 13, something stopped being linted. Two-line comment blocks, `catch
unreachable` and a bare `std.debug.print` are what it catches; module size is still a review rule.

## Layout

```
src/di?                  none: an app this size wires its three dependencies in app.zig
src/api.zig              Transport / Client / Result — the one seam a test replaces
src/job.zig              Kind + Job: one request on the Io pool, one `finished` flag, one arena
src/sse.zig              the SSE reader thread, the frame parser, and the queue the frame drains
src/wire.zig             Session / Message / Transcript / Listing, plus `folderName` and `toolOutput`
src/view_model.zig       chats + lines + draft + notice + selection + the settings draft
src/view.zig             sidebar, transcript, composer; ids `app.newchat`, `app.chat.N`, `app.send`
src/app.zig              App: client, vm, theme; `content` is the window's root function
src/main.zig             window + Host + pump + CLI
src/e2e_test.zig         the acceptance path against a stateful stub backend
```

## Rules that are easy to get wrong

- **The ViewModel must not move after `start()`.** The `Field` binds a pointer to its own buffer and the
  transport holds `*Client`, so both are heap-allocated and their addresses never change. An `App` returned
  by value from `init` would move them.
- **A job's arena owns its answer.** `api.Client` writes the response body into `job.arena()`; read the
  body into the model's own arena *before* `job.destroy`, or the slice dangles.
- **`readShow` rebuilds the transcript.** Lines are allocated in a fresh arena that replaces
  `lines_arena`, so a poll never leaks and a frame never sees half-updated text. The sidebar has its own
  arena for the same reason — refreshing one must not free the other's strings.
- **A click's context must outlive the frame.** `row_ctxs` lives in the ViewModel and is re-pointed each
  frame; a stack-allocated context would be gone by the time the click runs.
- **The stream needs frames.** `frame.requestFrame()` plus the window's `setAnimating` are what make a
  pushed event visible; without them the loop idles and the transcript never updates even though the
  bytes arrived. `tick()` drains the queue before it declares, so one frame is one batch of events.
- **An SSE connection outlives the frame, so it owns its own thread.** `sse.Live` reads on a thread,
  copies each event into fixed-size slots under a mutex, and `cancel()` sets the stop flag *and* wakes the
  reader — a reader parked in `next()` only comes back when the socket is cancelled.
- **The frame never *closes* a stream, it *retires* it.** Closing the real reader joins kabelweb's curl
  worker, so the frame would pay whatever that join costs. kabelweb `3c87284` now samples `cancelled` from
  its progress callback, which bounds the join at about 0.7 s even when the peer sends nothing (before that
  fix: 29.7 s in a probe, and the 1 h transfer timeout was the only ceiling). A frame should not pay 0.7 s
  either, so `Live.retire()` sets the flag, calls `cancel()` and returns at once, and the pump thread —
  already running — finishes the teardown and frees the stream. `Live` is refcounted: the frame and the
  pump each hold one reference, so whichever lets go first cannot free it under the other. The test
  `retiring a stream never waits for the socket its reader is closing` pins this down.
- **A widget's text must outlive the frame**, so never hand it a slice of a loop copy: `for (slice) |item|`
  copies, the copy dies at the end of the iteration, and the frame paints garbage glyphs. Iterate by
  pointer (`|*item|`) when the label points into the item.
- **The stream and the backlog must render a turn identically.** `pushEventLine` (one live message) and
  `appendMessage` (the GET backlog) both emit the agent's text first, then one card per tool call; if they
  drift, the transcript rewrites itself the moment the chat is reopened.
- **`Tool.arguments` is a JSON string inside a JSON string.** The wire decoder uses
  `.allocate = .alloc_always`, without which the strings alias the response body and are freed with it.
- **`cwd` is nullable in SQLite on purpose.** ruangsql binds an empty argument as NULL, so a `NOT NULL`
  column would fail every session created without a folder.
- **A send is refused while a run is in flight** (`409` from the backend). The model keeps `busy()` true
  until the transcript ends on an assistant turn with no tool calls, so the button is disabled instead.
