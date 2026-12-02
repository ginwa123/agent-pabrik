# AGENTS.md — the window (`ui/`)

The repo-wide rules (one-line comment blocks, ≤2000 lines, no `catch unreachable`, no bare `std.debug.print`,
behaviour tests) are in [`../AGENTS.md`](../AGENTS.md) and apply here unchanged. What follows is only what this
module adds.

## The non-negotiables of this module

1. **The window works on macOS first.** `zig build ui` and `zig build test:ui` must pass **here** before a change is
   called done. Never describe a build as working unless you ran it and saw it exit 0.
2. **MVVM is the law.** Only `view_model.zig` writes state. `view.zig` declares and raises intents and never
   assigns a field — the one exception is the input widgets' own contract (`vm.field.value`, and the height a
   multiline field needs for the lines it holds). `app.zig` holds no widget code, and `main.zig` is the only
   `pub fn main` in the module.
3. **`api.zig`, `job.zig` and `wire.zig` are pure.** Nothing under them imports a widget, a window or a draw
   call, which is what lets every rule in them be tested without a display.
4. **No endpoint is added for the window.** It talks to the REST surface this repo already serves; if a screen
   needs new data, the server grows a field, and the window reads it.

## Verify before you report

From the repository root:

```sh
zig build ui -Drequire-real-curl=true        # the window
zig build test:ui -Drequire-real-curl=true --summary all   # unit + headless E2E
zig build zginlint:check                     # the house style gate, both trees
zig fmt --check build.zig src ui
```

`zginlint` reports the files it read, not the files that had a finding: `0 finding(s) in 38 file(s)` is a
clean repo, `0 in 0` would mean nothing was read. If the count drops, something stopped being linted.

## Layout

```
ui/src/di?               none: an app this size wires its three dependencies in app.zig
ui/src/api.zig           Transport / Client / Result — the one seam a test replaces
ui/src/job.zig           Kind + Job: one request on the Io pool, one `finished` flag, one arena
ui/src/sse.zig           the SSE reader thread, the frame parser, and the queue the frame drains
ui/src/wire.zig          Session / Message / Transcript / Listing, plus `folderName` and `toolOutput`
ui/src/view_model.zig    chats + lines + draft + notice + selection + the settings draft
ui/src/view.zig          sidebar, transcript, composer, settings; ids `app.newchat`, `app.chat.N`, `app.send`
ui/src/app.zig           App: client, vm, theme; `content` is the window's root function
ui/src/main.zig          window + Host + pump + CLI
ui/src/e2e_test.zig      the acceptance path against a stateful stub backend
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
