# blood-gui-framework

A reusable framework for writing GUI applications with the
[Blood](https://github.com/anomalyco/blood) language (`pkg/ui` +
`pkg/ui.app`), distilled from building a production outline-style GUI
application (multi-document tabs, perspectives, inspector editing,
native menus, theming, and printing).
It captures the patterns that work, the engine quirks that are easy to
miss, and the
small native macOS shims needed for things the framework doesn't expose
(native menu bar, app icon, system theme, right-click events).

## Layout

- `guikit/` — the reusable package
  - `theme.blood` — light/dark `Palette` (custom `ui.Theme` + kit tokens
    theme + semantic colors), blue accent in both modes
  - `fields.blood` — `shaped_field` (selection/caret alignment fix),
    double-click word / triple-click paragraph selection (`field_clicks`,
    `Clicks.adjust`), `truncate_str`
  - `overlay.blood` — `floating_panel`: a cursor-anchored popover built
    on a root `v.stack` overlay with backdrop click/Esc dismissal
  - `pdfwrite.blood` — minimal PDF 1.4 text writer (paginated, Helvetica)
  - `print.blood` — render lines to a temp PDF and send it to the macOS
    print dialog via Preview (`print_pdf_at`, `print_lines_pdf`)
  - `native.blood` + `mac/guikit_mac.m` — FFI service `NativeSys`:
    install a native File menu, install app icon, read system
    light/dark, window size, last right-click position
- `example/` — a minimal worked app (`guiexample`) using all of the above
- `guikit/guikit_tests.blood` — palette, click-cycle, PDF round-trip,
  clamping tests

## Quick start

```sh
# install Blood first (see https://github.com/anomalyco/blood):
curl -fsSLO https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh
sh install.sh
export PATH="$HOME/.blood/bin:$PATH"

blood build -o example-app guiexample.main   # or: blood run guiexample.main
blood test                                    # guikit + example tests
```

To use guikit in your own app, depend on it by path or copy the package:

```blood
// your package.blood
deps: [
    Dep { name: "guikit", source: .Path { path: "../blood-gui-framework/guikit" }, allow_ffi: true, caps: [.Fs, .Env, .Process] }
    Dep { name: "ui", source: .Blood, allow_ffi: true, allow_callbacks: ["blood_ui_live_relayout_cb"] }
    Dep { name: "ui.app", source: .Blood, allow_ffi: true }
]
// guikit's own macOS shim (File menu template, icon, right-click
// swizzle) is declared in its package.blood ffi section and comes
// along automatically. The caps grant the print/PDF helpers'
// services (Fs for temp files, Env for TMPDIR, Process for Preview);
// omit caps only if you do not use print.blood. For a published
// release, depend by git tag instead:
//   Dep { name: "guikit", source: .Git { url: "https://github.com/tthayer/blood-gui-framework.git", tag: "v0.2.5", path: "guikit" }, allow_ffi: true, caps: [...] }
```

## The app skeleton

Everything hangs off `ui.app.run(title, w, h, state, draw, on)`:

- **State** is a plain struct (auto `Clone + Storable`). Keep *all*
  widget state in it — including every `ui.TextField`.
- **Msg** is an enum (auto-clone). Field edits arrive as
  `Msg.EditX(ui.FieldChange)` variants; apply them with
  `TextField.apply_change`, then copy `field.value` into your model.
  Never re-sync a field from the model while the user is editing it
  (it resets the caret); sync only on selection/context changes.
- **draw** is a pure function of State: `fn draw(s: State, mut v: ui.View<Msg>)`.
  Create styles with `v.style(...)` at the top of draw and hoist them
  out of loops. Thread one explicit kit theme everywhere:
  `let th = palette(s.dark).tokens` — never hard-code `.Dark`.
- **on** must be an *inline closure* at the `ui.app.run` call site,
  inside `provide { ui.WindowHost, std.sys.Host, guikit.NativeSys }`.
  Named handler functions cannot call service functions (`needs`
  cannot be written on callback types); an inline closure in a
  `provide` block can. Keep the real work in a named
  `handle_msg(mut s, move msg, mut cmds) needs { ... }` and call it
  from the closure. Handle failures explicitly (`try { ... } catch`)
  and report them via a status string in State.

Multi-document apps: one window, one tab per document (state holds
`Vec<DocTab>`, never empty; `active` always valid). Blood's
multi-window `ui.app.Runner` is the alternative; tabs are simpler.

Keyboard shortcuts: register with `v.key(key, mods, msg)` at the root.
Field-claimed keys (printables, arrows, Cmd-A/C/X/V, etc.) still reach
fields first; `View.key` handlers fire for the rest. Escape, Enter,
Tab, Space and bare letters are *not* claimed by focused fields — that
is what makes bare-key editing (Space = complete, arrows = move,
letters = jump-to-field via `Cmds.focus`) work, but it also means a
root `v.key(Tab, ...)` preempts focus traversal; guard it with an
"editing" flag cleared on row selection.

## Writing user-facing text

Never use superfluous language in any text output — labels, hints,
status messages, errors, empty states, or documentation prose:

- Say what happened and, if action is needed, the next step. Nothing else.
- No filler, apologies, or marketing words ("just", "simply", "easily",
  "sorry", "please note", "successfully" when the status already says it).
- Errors name the operation, the target, and the cause or remedy:
  `Could not save to /path/file.json`, not
  `Sorry, we were unable to save your file at this time.`
- Hints state the control or key and its effect in one clause:
  `Tab/⇧Tab indent/outdent`, not
  `You can press Tab to indent the selected item.`
- Status messages are transient facts: `Saved <path>`, `Autosaved`,
  `Open cancelled`. Don't repeat them in two places.

## Text fields: three non-obvious fixes

1. **Shaped fields (`guikit.shaped_field`).** Caller-owned
   `ui.TextField`s are never shaped by the `ui.app` runner, so the
   engine positions selection highlights and the caret using a uniform
   per-character fallback while glyphs render at true widths —
   highlights visibly shifted from the text. `shaped_field` clones the
   field and fills its line stops from measured glyph widths before
   handing it to `kit.field`. Pass *every* field through it. (It also
   caps width at 512 bytes; longer values keep the fallback.)
2. **Double-click word / triple-click paragraph.** The engine's press
   path only places a caret — `TextField.press`'s word/line click
   logic is not wired into the desktop runner, and
   `on_click`/`on_drag` are explicit no-ops on text-field buttons.
   `guikit.field_clicks` uses `on_input` Down events (clicks counted
   by the engine: 2 = word via `ui.edit_run`, 3 = whole field),
   geometrically mapped through measured word-run widths. Also run
   `Clicks.adjust` over incoming `FieldChange`s for keyboard-driven
   selects. Attach `field_clicks` immediately after the field call.
3. **Explicit colors on custom text styles.** A `ui.Style` with unset
   `color` inherits the *window's* (dark) theme ink. In light mode
   that makes titles invisible on light backgrounds. Always set
   `color: .Some(theme.text)` (or muted) on text styles. The same
   trap applies to any style with unset `bg`: it inherits the dark
   window's button face — set `bg` explicitly on menu rows, cells,
   and circles too.

## Layout rules that are easy to get wrong

- `ui.Box` defaults to `w: .Fill`. A container you expect to hug its
  children (tab chips, popovers) must say `w: .Hug` explicitly.
- Disclosure triangles in outline/sidebar rows: parents (button) and
  childless rows (spacer) must occupy the same fixed slot width or
  titles misalign. Use `guikit.disclosure_button` /
  `guikit.disclosure_spacer` (`DISCLOSURE_SLOT` wide), never a
  hug-width kit button next to a fixed spacer.
- The macOS traffic lights overlay the top-left of the content area.
  Give the root a top inset (`pad.top ≈ 38`) so the toolbar row
  doesn't sit under them.
- Kit `Primary` buttons are red in both stock token themes. For a
  blue primary, use `button_box` with a custom style (see example).
- `kit.field` labels are accessibility labels; they may not render
  visually. Don't rely on them as visible captions.

## Floating panels (context menus, pickers)

`kit.popover`/`menu_with` are **not anchored to their button** — they
dock to a window corner (side/align spacers). For a panel at the
cursor or under a control, use `guikit.floating_panel`:

- Wrap the whole window content in `v.stack("rootstack", ...)` and
  render panels as siblings of the content column. Inside a column,
  an overlay stack is allocated flow space (the "panel at the bottom
  of the screen" bug).
- Position comes from stored coords: capture them from `on_input`
  Down events (`ev.rect.x + ev.x`, `ev.rect.y + ev.y`) for button-
  anchored panels, or from `NativeSys.last_right_click` for
  right-click panels. Clamp with `guikit.clamp_to_window`.
- Backdrop click and Escape dismiss; picking an item closes in your
  handler.

## Native macOS integration (the shim)

Blood's macOS host installs fixed App/Edit/View/Window menus and
forwards right-mouse events straight to AppKit — there is no Blood
API for custom menu items, app icons, or right-clicks. `guikit`'s
Objective-C shim (`mac/guikit_mac.m`, FFI via `NativeSys`) fills the
gaps; adapt the File-menu template in that file to your app:

- **File menu**: `install_menu()` inserts a native File menu whose
  items post their key chords (⌘P, ⌘S, ⇧⌘P/M/O by default) back as
  synthetic key events, reusing your `View.key` handlers. Items
  carry no key equivalents (AppKit would intercept the chord and
  re-trigger the action in a loop). Call it pre-run and on the first
  messages — it is idempotent and waits for `NSApp.mainMenu`. The same
  applies to `install_icon`: a pre-run call returns 0 because `NSApp`
  does not exist yet, so retry both from the draw closure (or first
  message handler) until they stick.
- **App icon**: `install_icon(label)` draws a rounded tile with the
  given label and calls `setApplicationIconImage`.
- **System theme**: `system_dark()` reads
  `NSApp.effectiveAppearance`. Refresh it on every message so the app
  follows system switches live. The window chrome stays dark —
  `ui.app.run` only opens dark-standard windows.
- **Executable directory**: `guikit.executable_dir()` returns the
  running executable's directory. Bundle-launched apps run with CWD
  `/`, so resolve relative argv/resource paths against it (for a
  bundle at `MyApp.app/Contents/MacOS/exe`, the project dir is three
  levels up from the executable directory).
- **Right-click**: the shim overrides `UiMetalView.rightMouseDown:`
  to synthesize a left click at the same spot (engine hit-test/selection
  works as usual) followed by a ⌘⌥R chord. Handle ⌘⌥R in Blood to open
  your context panel for the (newly selected) row under the cursor;
  read the flipped point from `last_right_click` for panel placement.
- **TCC-protected folders** (`~/Documents`, `~/Desktop`, `~/Downloads`):
  an unsigned, rebuilt binary gets writes denied there even when
  launched from a granted terminal, and a save panel alone does not
  confer lasting access. Call `NativeSys.access_path(picked)` after a
  panel pick (starts security-scoped access, idempotent per path) and
  retry the write; for unsandboxed binaries the durable fix is a
  TCC grant (System Settings → Privacy & Security → Files and
  Folders / Full Disk Access for the launching terminal or binary).
  Established documents should overwrite directly: try the write,
  then access+retry, and only then fall back to a dialog.
- **Printing**: `print_pdf_at` opens the PDF in Preview and sends
  ⌘P via AppleScript `keystroke`, which needs Accessibility
  permission for your app; without it, the PDF is left open in
  Preview with instructions. Preview's own `print` AppleScript verb
  spools straight to the default printer with no dialog — don't use it.

## Clocks

`std.perf.now_ns()` is a monotonic elapsed timer, *not* epoch time —
dividing it by nanoseconds-per-day yields 1970. For civil dates use
`std.sys.Clock.wall()` (nanoseconds since epoch, i64) plus
`zone_offset` for local time. `draw` cannot call services (no `needs`
on callbacks): cache "today" into State on launch and refresh it in
`handle_msg` (which can declare `needs { std.sys.Clock }`).

## Persistence patterns

- Save format: `@derive(std.Json)` on your model structs gives you
  plain pretty JSON for free (`std.json.encode` + `format_pretty`).
  A flat preorder list with a `depth` field is the simplest outline
  model that round-trips through JSON/OPML/Markdown converters.
- Format detection by content sniff (`<`, `{`) then extension.
- File open/save UX without native dialogs: a path text field +
  Open/Save buttons (works everywhere, fully testable). For native
  dialogs, `ui.desktop` provides `open_files`/`save_file` services —
  call them from the inline `on` closure via `needs` helpers.

## Testing GUI code

- Pure logic: test `handle_msg` directly with
  `provide { std.sys.Host, guikit.NativeSys }` (Host includes MemFs
  alternatives via `provide { std.sys.MemFs }` for IO helpers).
- Rendering: headless `ui.Scene.open` + `ui.Window.headless(.Dark)`
  + `step_with(state, mut sh, ui.OutlineText {}, draw)` smoke-tests
  draw (including overlays/pickers open states) with no display.
- Key/pointer routing: `w.input_with(mut state, .Key { key: .Tab }, draw, on)`
  exercises real engine dispatch (field claims, `View.key` slots,
  focus). Note `input_with`'s `on` takes `move Cmds` and returns it.
- PDF output: parse it back with `pkg/pdf` (`parse_doc`,
  `collect_pages`, `extract_all_text`) and assert on extracted text.
- Screenshots: `screencapture` (after bringing the window frontmost
  via System Events) is the ground truth for contrast/layout bugs —
  several issues above were only visible that way.
- `blood check` after each change; `blood test` for suites;
  `blood build -o app entry.main` for binaries. Cache: first checks
  of a fresh tree can take ~2 minutes (ui compilation).

## License

MIT — see `LICENSE`.

## Known limitations

- Single window only (`ui.app.run`); multi-window needs the lower-level
  `ui.app.Runner` API.
- Window chrome theme is always dark (see Theming).
- No native file dialogs in the core pattern (path field instead, or
  `ui.desktop`).
- Right-click and menu-bar customization require the macOS shim;
  other platforms get the keyboard equivalents only.
- `measure_text` returns fallback widths on cache miss — warm the
  cache by measuring during normal draws (as `field_clicks` does)
  before relying on widths in event handlers.
