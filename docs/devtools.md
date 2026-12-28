# Developer panels: Inspector, Command line, System log, Share tickets

Three editors that live in areas like any other panel. Open them from **Layouts › Tools**. The
first one splits off the right third of the window; the next ones stack under it in the same
column. Each panel has an inline **Share** strip (note + Share, no popup: D112) that files a
ticket on the 3die API; tickets are listed at **dash.3die.fr/3daw/**.

Code:
- UI: `src/ui/devtools/` (`panels.zig`, `cmdline.zig`, `logfilter.zig`, `scrub.zig`, `srcmap.zig`);
- app: `src/app/devtools_ctl.zig`, `src/app/ticket_png.zig`;
- build: `tools/ui_srcmap_gen.zig`;
- server: `~/Desktop/code/iori` branch `claude/3daw-tickets` (`api/daw.py`, `dash/3daw/index.html`).

## Inspector

**Pick element.** Then hover anything:
- The element under the pointer is outlined, with its UI-tree id and size.
- The panel shows its id, role and name, bounds and states, read from the same UI tree MCP uses
  (`ui_get_tree`).
- The smallest visible node under the pointer wins, and the devtools panels themselves are
  never picked.

**Click** pins the element. The click is not passed on, so pinning Play does not start playback.
**Esc** leaves pick mode.

**Element tab** shows the source that draws the element as `file:line` with a code excerpt:
- The map is built at build time by `tools/ui_srcmap_gen.zig`. It scans `src/ui` for id
  literals and id format strings such as `arrangement.track.{d}.header.gain`.
- It is embedded, so it works in a packaged app and in the web build with no source files around.
- Ids assembled from parts (e.g. `ctx_menu.item.3.5`) fall back to the longest matching prefix.
- **Open in editor** uses VS Code / Cursor (`code -g file:line`) when it is on PATH, else the
  default text editor. Setting `TDAW_NO_OPEN=1` disables it, for tests and unattended runs.
- The code is read-only, and the panel says so: Zig is compiled, so code can't be hot-reloaded.

**Tokens tab** edits these live, through the same theme patch as `ui_theme_patch`, on the current
look only:
- colours: accent, bg.app, surface.panel/raised, text.primary/secondary, line.divider,
  state.play/record, automation;
- corner radii sm/md.

You can type `#rrggbb` (Enter applies) or use −/+ to darken/lighten or shrink/grow.
- **Reset** returns to the look's own values.
- **Save to theme** writes `<prefs>/themes/<look>-edited.json`: a theme file that `extends` the
  current look and carries the edits.
- To use the saved file, copy it into `design/themes` (the theme store reads one folder; a user
  themes folder is a follow-up).
- Sizes, spacing and fonts are fixed per look by the layout lock (`theme.lockLayout`), so they are
  not live-editable. The panel says this.

## Command line

`tool key=value …` or `tool {json}` runs any MCP tool in-process: the same parser and executor as
the MCP server, no HTTP.
- **Values:** JSON literals pass through as they are (numbers, true/false/null, "strings",
  [arrays], {objects}). Anything else is a string.
- **Tab** completes tool names, then argument names (from the tool's input schema). An ambiguous
  prefix stops at the common part.
- **↑ / ↓** walk the history.
- **help** lists the tools.
- **Output** appears inline. Long results are cut at 4 000 characters and 60 lines.
- **Built-in** `tickets_config url=… key=…` sets the ticket endpoint and per-install key. It is
  saved to `<prefs>/tickets.zon`, mode 0600.

## System log

The app log (`~/Library/Logs/3DAW/3daw-*.log`), tailed live (every 150 ms, the last 96 KB at
start, 1 024 lines kept).

Filter by:
- **minimum level:** debug / info / warn / error;
- **category:** audio device, dropouts, timing, plug-ins (keyword match);
- **search**, case-insensitive.

Audio dropouts, which the engine only counted before, are now written to the log as warnings
(`audio: N dropout(s) (xruns), M since start; slowest block took A ms of B ms`). The last part
tells a block that took too long from one that macOS started late
([dropouts](perf/2026-12-dropouts.md)).

## Share → ticket

A ticket carries:
- the note;
- the panel's content (the Inspector: element, source, excerpt, live token edits; the Command
  line: the session; the System log: the filtered lines);
- a screenshot of the window, 1×, deflated (about 100–150 KB);
- the app version (`build_id`) and git hash;
- the OS.

**Scrubbing:** before anything leaves, the home folder path, the user name (as a word, also
inside paths) and per-user temp folders are replaced (`src/ui/devtools/scrub.zig`). The server
scrubs home paths again. A screenshot is pixels and can't be scrubbed, so each Share strip has a
screenshot toggle (on by default, D98).

**Delivery:**
- `POST <url>/3daw/tickets` with an `X-3DAW-Key: <key>` header, sent from a worker thread.
- Every ticket is written to `<prefs>/tickets-queue/` first. It is deleted once sent, retried
  every minute while offline, and dropped on a 4xx (except 429).
- `3DAW_TICKETS_URL` / `3DAW_TICKETS_KEY` override the settings (local dev, tests).

## Report an issue from anywhere (D157)

Every right-click menu ends with **Report an issue…**: the panel menus, the lane / selection,
track, clip, pad and sample-editor menus, the area menu, the EQ band menu and a browser Place's
menu. A right-click on anything with no menu of its own (a button, empty space) opens a menu
with only that entry. The top bar's left-click dropdowns (Settings, workspaces) do not have it.

Choosing it opens an inline strip where the menu was (no popup, D112), with the focus in it:
- a description field (Enter = new line, ⌘↩ = Send, Esc = cancel);
- the screenshot: **Just this panel** (default: cropped to the bounds of the panel that was
  right-clicked) or **Whole window**, and the D98 **screenshot** switch (off = none);
- **Cancel** / **Send**. Nothing leaves before Send, and an empty description is not sent.

Send files the ticket through the same path as Share (scrubbing, the queue, the key, the
`3DAW_TICKETS_URL` / `3DAW_TICKETS_KEY` overrides). The ticket's `panel` is the panel id
(`arrangement`, `arrangement/headers`, `browser`, `device_chain/eq` …); `content` adds the menu,
the panel's bounds, the click point, the window size, the look and the screenshot kind;
`source` is `"report"` and `screenshot_kind` `panel` / `window` / `none`. The strip is hidden
while the screenshot is taken. Results (filed / saved for later / refused) show in the strip.

Code: `src/ui/devtools/report.zig` (the strip), `ctx_menu.zig` (`report_label`, `reportAt`,
`.report_only`), `app/devtools_ctl.zig` (`Origin`, `screenshotFor`). MCP ids: `report`,
`report.note`, `report.shot.panel`, `report.shot.window`, `report.screenshot`, `report.send`,
`report.cancel`, `report.status`. User test: `scripts/usertest_report_issue.py` →
`docs/tests/report-issue/` (against a local fake ticket server).

## The ? button: Report a problem and the guides (D166)

The top bar's **?** (right of the workspace grid) opens a menu (D112: no popup):
- **Report a problem…** opens the D157 strip under the button. "Just this panel" is the panel the
  user last clicked (the focused area); Whole window and the screenshot switch as in D157. Nothing
  is sent before Send; the ticket goes the same way (`dt_report`, scrubbed, queued).
- **Resume: …** when a guide was left with Exit (kept in `<prefs>/guides.zon`).
- **Guide: …** one per file in `design/guides/` (checked once finished): interactive workflow
  guides over the real UI, see `design/guides/README.md`.
- **Keyboard shortcuts ⌘?** the existing overlay.

Code: `src/ui/guide_ui.zig` (button, menu, guide engine, card), `src/ui/guide_test.zig`,
`design/guides/*.zon` (embedded by `design/guides/lib.zig`). MCP ids: `transport.help`, `guide`,
`guide.say`, `guide.target`, `guide.back`, `guide.skip`, `guide.show`, `guide.exit`,
`guide.close`. User test: `scripts/usertest_help_guides.py` → `docs/tests/help-guides/`; UX
findings: `docs/ux-review-2026-12.md`. Test hook: `TDAW_NO_CLIPBOARD=1` keeps "Copy code" off the
real clipboard.

## Server (iori repo, branch `claude/3daw-tickets`, not deployed)

- **`api/daw.py`**, mounted in `api/main.py`:
  - `POST /3daw/tickets` (per-install key);
  - `GET /3daw/tickets` (status/panel/search filters);
  - `GET` / `PATCH /3daw/tickets/{id}` (open → doing → done);
  - admin `GET/POST/DELETE /3daw/keys`.
- **Keys:** only a key's SHA-256 is stored. `DAW_DEV_KEYS` lets a local API accept dev keys and
  is never set in production.
- **Screenshots** go to `MEDIA_DIR/3daw/<random>.png`, which is public at an unguessable name.
  Note and content are visible only to logged-in dash users.
- **`dash/3daw/index.html`:** open/doing/done columns, screenshots, panel filter, search, a
  detail view with the content, and status moves. It uses the dash's normal login.
- **Tests:** `api/test_3daw.py`, 8 tests over HTTP (TestClient), pytest-style. They also run
  without pytest, which is not installed in the API venv: `api/venv/bin/python api/test_3daw.py`.

## What Jorik needs to do (nothing is deployed, no real key exists)

1. **Review and merge** the two branches:
   - 3DAW `claude/feedback`;
   - iori `claude/3daw-tickets`.
2. **Deploy the API and dash** with the existing `server_setup.sh` flow (it rsyncs `api/` and
   `dash/` and restarts `iori-api`). The new SQLite tables are created on start. No Caddy change:
   `api.3die.fr` already proxies to the API, and `dash.3die.fr` already serves `dash/`, so the
   page is at `https://dash.3die.fr/3daw/`.
3. **Mint a per-install key:** log in to the dash as `iori` (admin), then
   `POST https://api.3die.fr/3daw/keys {"label":"Jorik's MacBook"}`. The browser console works:
   `fetch("https://api.3die.fr/3daw/keys",{method:"POST",credentials:"include",headers:{"Content-Type":"application/json"},body:JSON.stringify({label:"Jorik's MacBook"})}).then(r=>r.json())`.
   The key is shown **once**.
4. **Put the key into 3DAW:** Layouts › Tools › Command line, then
   `tickets_config url=https://api.3die.fr key=3daw_…`. It is saved to
   `~/Library/Application Support/3DAW/tickets.zon` (0600).
5. **Optional:** revoke a key with `DELETE /3daw/keys/<id>`.

## Findings (not fixed here)

- **Zig 0.16 `std.http.Client` never writes `privileged_headers`.** It keeps them only to strip on
  a cross-domain redirect. So `sounds/net.zig`'s `authorization` was never sent.
  - Fixed for requests with a body (they follow no redirects): their private headers now go out
    as normal headers.
  - Authenticated **GETs** (online sound libraries) still send no `Authorization`. The fix there
    needs a redirect-safe design: send auth in `extra_headers` and follow redirects by hand,
    dropping auth on a host change.
- **`main` d1b63fe already failed** `responsive_test` (D96): the 3MAGIC goldens lack the new
  `transport.layouts` button. This is unrelated to this branch; it fails the same on a clean
  checkout of d1b63fe. Refresh with `RESPONSIVE_GOLDEN=1 zig build test-ui` after a look.
- The **D97 GitHub-issue relay** (`services/feedback-relay/`) stays on this branch, tested but not
  wired into the app. The modal Report sheet was dropped for D112 (menus over popups); tickets now
  go to the 3die API instead. Either relay can be the target later.

## Tests

- **`zig build test-ui`** runs `src/ui/devtools_test.zig`, covering:
  - Layouts › Tools;
  - Inspector hit-testing: pick, pin with no click-through, source;
  - token edits: live / invalid / reset / save;
  - the command line: parse / complete / history / Space is text;
  - log filters;
  - Share.

  It also runs the unit tests in `scrub.zig`, `cmdline.zig`, `logfilter.zig` and `srcmap.zig`.
- **`zig build test-app`** includes `ticket_png.zig` (stored PNG → deflated 1×).
- **`scripts/usertest_inspector.py`** is the user test plus A/B (D112). Results are in
  `docs/tests/inspector/` (`report.md`, `results.json`, `shots/`).
