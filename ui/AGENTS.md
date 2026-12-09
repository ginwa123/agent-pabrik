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

`zginlint` reports the files it read, not the files that had a finding: `0 finding(s) in 39 file(s)` is a
clean repo, `0 in 0` would mean nothing was read. If the count drops, something stopped being linted.

## Test the real nodes — the glinlandui devtool is this module's Playwright

A change to this module is not done on a unit test's word. `ui/src/e2e_test.zig` drives the **real** `App` through
`glinlandui.testing.Driver`, which is the devtool's own front end: `click(tag)`, `typeText(...)`, `key(code)`,
`hasText(...)`, `box(tag)` act on the same nodes the window draws and read what the frame actually rendered, so a
test says "a person clicked this and the pane showed that" — not "the stub was called".

```sh
# the same tree, no window, the real backend: reproduce a bug on the nodes a person touches
./zig-out/bin/agent-pabrik-ui --dev --base-url http://127.0.0.1:8791 \
  --do=click:app.settings --do=type:settings.api_key:sk-live --text
```

`--do` takes `click:TAG`, `type:TAG:TEXT`, `key:CODE`, `press`, `release`, `move`, `scroll`, `drag`, and runs them
in order; `--text` prints the tree, `--json` prints it for a program. The `--dev` run settles frames between
actions, so a REST round trip and the auto-save really land before the tree is read. Reach for it first when a
window bug has to be *seen*; then write the E2E test that pins it, so the next person does not have to look again.

The same devtool has an **in-app inspector**: start the window with `--inspect` (or `GLIN_DEVTOOLS=1`) and a right
click on any node offers "Inspect element" — the component tree, the picked node's box, flags, actions, label and
the component file it came from, all inside the live window. `--dev` prints the tree; `--inspect` shows it while a
person clicks.

## Layout

```
ui/src/di?               none: an app this size wires its three dependencies in app.zig
ui/src/api.zig           Transport / Client / Result — the one seam a test replaces
ui/src/job.zig           Kind + Job: one request on the Io pool, one `finished` flag, one arena
ui/src/sse.zig           the SSE reader thread, the frame parser, and the queue the frame drains
ui/src/wire.zig          Session / Message / Transcript / Listing, plus `folderName` and `toolOutput`
ui/src/tool_view.zig     a tool line read for the pane: the call's head, the report's verdict and body
ui/src/markdown.zig      an answer read for the pane: paragraphs, headings, bullets and fenced code
ui/src/view_model.zig    chats + lines + draft + notice + selection + the settings draft
ui/src/view.zig          sidebar, transcript, composer, settings; ids `app.newchat`, `app.chat.N`, `app.send`
ui/src/app.zig           App: client, vm, theme; `content` is the window's root function
ui/src/main.zig          window + Host + pump + CLI (`--smoke`, `--dev`)
ui/src/e2e_test.zig      the acceptance path, headless, through the glinlandui Driver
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
- **A widget's text must outlive the frame**, so never hand it a slice of a copy: `for (slice) |item|` and
  `const item = slice[i]` both copy, the copy dies before the frame paints, and every glyph becomes a box
  (the settings Tools card shipped that way once: ten rows of `▯▯▯▯▯▯▯` because `tool.name` pointed into the
  loop's own stack slot). Iterate by pointer (`|*item|`, `&slice[i]`) whenever a label, id or tooltip points
  into the item, and let the E2E assert the row's real words with `driver.expectText`. To convict it, print
  `name.ptr` inside the row closure: one identical address for every row *is* the bug, and the fix moves it.
- **The stream and the backlog must render a turn identically.** `pushEventLine` (one live message) and
  `appendMessage` (the GET backlog) both emit the agent's text first, then one entry per tool call; both go
  through `pushCall`/`pushReport`/`tool_view`, and if they drift the transcript rewrites itself when a chat is reopened.
- **Only the person's turn is a card.** A `.user` line is a message you can point at (surface, radius, border); the
  agent's answer, an error and every tool line sit on the page itself with no badge, no dot and no role word. The
  tool head keeps the word `tool` because it names what the line does, not who spoke. `view.zig` decides the surface
  from the role alone, so a new line of any role lands correctly without a second switch.
- **The model picker belongs to the composer, and its menu grows upward.** The trigger (`app.picker`) sits left of
  Send; the card (`app.picker.list`) is declared in the composer's own column before its rule, so it can never open
  off the bottom of the window. `composerHeight(vm)` adds the card's rows to the band, and the transcript gives the
  room back — that is why `.h` there is computed, not `.grow`.
- **A tool call and its report are ONE line, folded by default.** The call opens the line (`awaiting`), the report
  fills it by `tool_call_id`, so a call and its output never show as two entries. `Line.expanded` starts false: the
  head is the story (`tool · command · seq 1 5 · ok · exit 0`) and a click on the head opens the output, another
  folds it; the head says `N lines · show` while it is holding them in.
- **A tool line is a log entry, not a card.** `view.zig` draws `.tool` rows with no fill, border or corners — a
  head (`tool`, the verdict, the parsed headline, the report's note) and the body under it. `tool_view.renderReport`
  peels the report's `ok`/`exit_code`/`output_bytes` off and keeps its `output` as the body; any other JSON is
  indented, and prose passes through untouched. The view never parses: `Line.status`, `Line.headline` and
  `Line.note` are already there.
- **`Tool.arguments` is a JSON string inside a JSON string.** The wire decoder uses
  `.allocate = .alloc_always`, without which the strings alias the response body and are freed with it.
- **`cwd` is nullable in SQLite on purpose.** ruangsql binds an empty argument as NULL, so a `NOT NULL`
  column would fail every session created without a folder.
- **An answer is markdown and the pane draws it as such.** `markdown.parse` turns one turn into blocks — prose
  with `**`/`` ` `` stripped, `#` headings, `-` bullets, and fenced blocks kept verbatim — and `Line.blocks`
  carries them, so `view.zig` declares a code block (its own surface, radius, padding) instead of printing three
  backticks. `Line.text` still holds the raw turn; the E2E reads both.
- **Text wraps only inside a fixed-width ROW.** Clay breaks text along its parent's sizing axis, so a `.wrap = true`
  label inside a column never wraps — it widens the column and is clipped at the pane. `wrapped()` stages the text
  in a row of a known width: `lineTextWidth`, `settingsTextWidth`, `headerTextWidth`, and the sidebar's own. Every
  long string in this window goes through it; a label is only used where the text cannot outgrow its box.
- **The transcript's height is arithmetic, not a guess.** The header's height is measured from the title
  (`glinlandui.text.runWidth`) so a wrapped title cannot push the composer out, and the composer's band is a
  constant. Growing the transcript instead would have let the scroll take its content's height.
- **A fold is not a new turn.** `toggleThinking`/`toggleTool` change one line and nothing else: they must never set
  `scroll_frames`, because that is the pane's "follow the newest message" request and it would yank the reader to the
  bottom the moment they open a tool's output. The E2E pins it right after the click, before any frame can drain it.
- **The settings pane saves itself, and a debounce needs frames.** A field edit stamps `settings.auto_due_ms`
  and `tick()` sends the coalesced `PATCH /api/config` once it has passed; `settingsAwaiting()` is therefore part
  of what `tick()` reports to the pump, or a pause with no input would never fire the save. `dirty` is cleared
  only when the backend's answer lands, and an edit that arrived while the call was out stays dirty.
- **A settings change that names a model edits that entry and nothing else.** The form always sends the name, so
  `App.apply` must not move the global endpoint, key or ceiling on a form save — otherwise the key typed for one
  model is handed to the next vendor's run.
- **The key field shows the key, and a vendor agent may not be saved without one.** The Koneksi box is no longer a
  replacement-only field: `readSettings` fills it from the agent's own entry (`fillKeyFor`, draft first), so Form and
  JSON show one value and a restart cannot look like the key vanished. `Ganti key` clears it and sets
  `Settings.key_replacing`, which stops a read from putting the stored key back under the caret; typing clears that
  flag, and so does a landed save. `commitSettings` refuses a save when the provider is not `scripted`, the box is
  empty and the agent holds no key — and it refuses to save at all before the first read (`settings_models == .null`),
  because a document built from an unread list would replace `agents` with one entry.
- **The two settings faces are one document.** `rebuildDocument` and `writeDocument` lay the form's own entry over
  the backend's document (`wire.documentWithForm`), key included, so Form ↔ JSON never show different values. The
  JSON face is the config file, so it *does* carry `api_key` — from the form when the person typed one, otherwise
  from `FormModel.stored_api_key` (the value the backend already holds). `api_key_set` is the card dot's signal and
  is stripped by `wire.withoutViewFlags`: a view flag is not config and must never reach a saved file.
- **A settings document always resolves.** `Config.normalize` makes the default model name a listed entry before
  anything reads it, and a document that still names an unlisted model is edited on the first model it lists —
  never left as a form whose step count is zero, which refuses every save without saying why.
- **A send is refused while a run is in flight** (`409` from the backend). The model keeps `busy()` true
  until the transcript ends on an assistant turn with no tool calls, so the button is disabled instead.

## Settings is a rail of cards

- The pane is a rail (`Agent`, `Koneksi`, `Perilaku`, `Lanjutan`, `Tools`) and one card at a time: a section is a
  `view_model.Section`, and the rail click is `selectSectionIndex`. A card owns its own fields; the JSON face is the
  same document, so a control the form loses is still editable there.
- Every word the pane says comes from `view.zig`'s `words(vm)`: `words_id` is the Indonesian set the mock spelled,
  `words_en` the English one, and the head's `ID`/`EN` toggle (`setLanguage`) switches all of it in place.
- The Tools card toggles one built-in per row against the agent's own list; nothing off means every tool, which is
  what the document leaves out. A save must never overwrite a list the person is clicking on — `readSettings` keeps
  the form's own list while `keep_form` is set, exactly as it keeps a half-typed key.

