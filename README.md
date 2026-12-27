# garnet-code-editor

A multi-file code editor for the Garnet editor's Code mode, built on Garnet UI
and tree-sitter. It provides:

- `CodePane`: tabbed buffers with syntax highlighting, autocomplete, image
  previews and unsaved-change prompts.
- `FileNavigator`: a project file tree.
- Language Server Protocol support: inline diagnostics, hover, go to
  definition and server completions (tested against `crystalline`).
- Debug Adapter Protocol support: gutter breakpoints, stepping, the call
  stack and a variables tree (tested against `lldb-dap`), plus a `DebugPanel`
  widget.

Everything is pull-based. Protocol traffic moves on background fibers, and
the host calls `poll` (and `DebugPanel#refresh`) once per frame. Nothing
blocks the UI, and no signals or callbacks reach UI state.

## Editing open drafts

To apply a reviewed edit, capture the open buffer and its `revision` before
requesting the edit. On the UI thread call
`pane.replace_contents(buffer, revision, text)`. A closed or changed draft
returns `false`. Success keeps the tab selection and the replacement is
undoable. The usual Save action writes the result.

## Read-only code snippets

Use `pane.snippet(source, "crystal")` with `Garnet::UI::Widgets.rich_text`
to display a sample without opening a tab or moving the caret. The label
uses the pane's code font, language registry and syntax colors. Language
aliases such as `cr` work too. Missing or unknown languages display as plain
monospace text.

## Installation


Add the shard to `shard.yml`:

```yaml
dependencies:
  garnet-code-editor:
    github: garnet-engine/code-editor
    branch: main
```

Then run `shards install`. On macOS the specs need Homebrew's `fribidi`,
`harfbuzz`, `libunibreak` and `tree-sitter`.

On Windows (x64, MSVC) the same libraries come from [vcpkg](https://vcpkg.io):
`vcpkg install "harfbuzz[core]" fribidi libunibreak tree-sitter --triplet x64-windows`,
with `<vcpkg>\installed\x64-windows\lib` on `CRYSTAL_LIBRARY_PATH` and
`<vcpkg>\installed\x64-windows\bin` on `PATH`. tree-sitter.cr's postinstall
builds its grammars with `cl`, so run `shards install` from a Developer Command
Prompt with GNU make on `PATH` (for example `choco install make`). Language
server and debugger documents use `file:///C:/...` URIs, which map back to
drive-letter and UNC paths.

## Usage

### Editing

```crystal
require "garnet-code-editor"

pane = Garnet::CodeEditor::CodePane.new(code_font, ui_font, workspace_root: project_dir)
nav = Garnet::CodeEditor::FileNavigator.new(project_dir, ui_font)
nav.on_open_file = ->(path : String) { pane.open_file(path); nil }
```

To let the user collapse the navigator, build it with `collapsible: true`
and pass its entity to the pane as `sidebar:`. Collapsing marks the
navigator's entity `Garnet::UI::Collapsed`, which a `Widgets.split_pane`
holding it reads to collapse that side, and the pane shows an expand button
until the marker is removed:

```crystal
nav = Garnet::CodeEditor::FileNavigator.new(project_dir, ui_font, collapsible: true)
pane = Garnet::CodeEditor::CodePane.new(code_font, ui_font, workspace_root: project_dir, sidebar: nav.entity)
split = Garnet::UI::Widgets.split_pane(nav.entity, pane.entity, 0.2_f32, collapsed_extent: 0_f32)
```

### Language servers

Start a client with the project's environment. The client sends
`initialize` right away, and the host attaches it to the file kinds it
serves:

```crystal
env = {"CRYSTAL_PATH" => crystal_path_from_garnet_env}
client = Garnet::CodeEditor::LSP::Client.spawn("crystalline", root_path: project_dir, env: env)
pane.attach_language_client(client, [".cr"], "crystal")

# Each frame:
pane.poll
```

`CodePane#poll` does the following:

- polls the client;
- sends `didOpen`, `didChange` (whole document with an explicit replacement
  range for incremental servers, flushed before language requests),
  `didSave` and `didClose` for the pane's buffers;
- draws the active buffer's diagnostics: squiggly underlines, gutter
  markers, the cursor line's message in the status bar, and messages in the
  hover popup;
- answers the editor's hover, definition and completion requests.

The diagnostics panel shows project-relative paths on Windows and Unix.
It excludes external sources and files under the project's `lib` and
`.garnet` directories. Renaming or deleting a folder also updates its
open tabs and file selection.

Go to definition runs on mod+click (Cmd on macOS, Ctrl elsewhere, read from
the click's own modifiers), or on `pane.editor.go_to_definition`, which the
host binds to F12. Server completions merge into the local autocomplete popup.

`LSP::Client` can also be used on its own:

| Method | Purpose |
| --- | --- |
| `did_open`, `did_change`, `did_save`, `did_close` | Document sync (queued until the server is ready) |
| `diagnostics(uri)`, `diagnostics_revision` | Published diagnostics per URI |
| `hover`, `definition`, `completion` | Requests; each takes a block and returns an `RPC::Request` future |
| `poll` | Handles server traffic; call each frame |
| `shutdown` | Sends `shutdown` and then `exit` |
| `state`, `failure`, `messages` | Lifecycle, failure reason and the server's log messages |

`crystalline` needs a `shard.yml` with a `targets` entry in the project root
to compile the project.

### Debugging

The pane owns a `BreakpointStore`, which clicks in the gutter toggle. Attach
a debugger to a running game and show the panel:

```crystal
panel = Garnet::CodeEditor::DebugPanel.new(ui_font)
dock << panel.entity

session = pane.attach_debugger(game_pid) # starts `xcrun -f lldb-dap` and attaches
panel.session = session

# Each frame:
pane.poll     # polls the session, opens the stop location, highlights the line
panel.refresh # rebuilds only when the session's revision changed
```

- `pane.breakpoints` holds the breakpoints: use `toggle`, `add`, `remove`,
  `lines(path)`, `paths` and `revision`. One-based lines are keyed by
  absolute path, and changes reach a live session on its next poll.
- `DAP::Session` provides:
  - `attach(pid)` and `launch(program, ...)`;
  - `resume`, `step_over`, `step_in`, `step_out` and `pause`;
  - `select_frame` and `variables(reference)`;
  - `disconnect` once per session. Keep polling until `ended?`. During
    `Disconnecting`, late stack replies cannot trigger new requests.
  - pollable state: `state`, `stopped?`, `stop_count`, `stop_reason`,
    `frames`, `scopes`, `stopped_location`, `output` and `revision`.
- `pane.detach_debugger` detaches and leaves the game running.

### Protocol layer

`RPC::Connection` runs any program with piped stdio, using `Content-Length`
framing, a reader fiber and a writer fiber. When the server dies, the
connection reports `alive? == false`, `error` and `exit_code` instead of
raising. On top of it:

- `RPC::Endpoint` implements JSON-RPC 2.0: numbered requests with futures,
  timeouts, notifications, and handlers for requests the server sends.
- `DAP::Endpoint` implements the DAP `seq`/`request_seq` message layer.

## Development

From the workspace root:

```sh
eval "$(GARNET_HOME=$PWD scripts/garnet env --natives --for code-editor/spec/code_editor_spec.cr)"
crystal spec code-editor/spec < /dev/null
```

The specs use in-process fake language servers and debug adapters, so CI
needs neither `crystalline` nor `lldb-dap`. One extra spec checks real
diagnostics when `crystalline` is on `PATH`. Lint with `ameba` and format
with `crystal tool format`.

## Contributing

1. Fork the repository and create a branch.
2. Add specs for your change and run them, along with `ameba` and
   `crystal tool format --check`.
3. Open a pull request.

## License

MIT

### Slang shader editing

Open a `.slang` file or pass `language_id: "slang"` to a buffer or snippet.
The editor uses the bundled GLSL grammar with additional Slang highlight
rules. Local completions include declarations, vector and matrix types,
intrinsics and shader semantics. These work without a language server.

For semantic navigation, attach a `slangd` client with
`pane.attach_language_client(client, [".slang"], "slang")`. Set
`client.configuration["slang.additionalSearchPaths"]` to a JSON array of
include directories before polling. Only explicitly configured sections
are returned to this client.

Embedded panes can call `poll_language_tools` each frame, supply
`build_diagnostics` for the current revision, and set `on_definition` to
route jumps without opening another document in the pane. The callback
receives a location and the server's negotiated position encoding.
