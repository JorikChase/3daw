# Developer panels: user test + A/B (D112)

Run 2026-12-10 04:51:34, 126.9 s, **35/35 checks passed**. Driven over MCP by `scripts/usertest_inspector.py`; the app ran with a scratch HOME, `--no-audio --no-plugin-scan`, and tickets went to the iori API running locally (dev key, throwaway DB). Nothing was deployed or sent off the machine.

## Checks

- ✅ Layouts > Tools opens Inspector, Command line, System log as areas
- ✅ Pick element: picking on
- ✅ hover transport.play: inspector shows it
- ✅ hover transport.tempo: inspector shows it
- ✅ hover arrangement.track.2.header: inspector shows it
- ✅ click pins the element and leaves pick mode
- ✅ the pinning click did not press Play
- ✅ source file:line shown
- ✅ code excerpt shown
- ✅ accent changed live (#ffd854) in 0.07 s for 2 clicks
- ✅ Save to theme writes <prefs>/themes/<look>-edited.json
- ✅ command `status_get`: result shown inline
- ✅ command `track_add`: result shown inline
- ✅ command `ui_theme_list`: result shown inline
- ✅ track_add ran in-process (track Vox added)
- ✅ Tab extends an ambiguous prefix to the common part (transport_lo: locate/loop)
- ✅ Tab completes the one match
- ✅ log: 5 lines, 0 at warn+, 2 matching 'devtools'
- ✅ Share from inspector: ticket filed in 0.3 s, 3 user actions
- ✅ Share from cmdline: ticket filed in 0.3 s, 3 user actions
- ✅ Share from syslog: ticket filed in 0.29 s, 3 user actions
- ✅ 3 tickets in the API
- ✅ ticket #3 (syslog): screenshot, version 7454a8e-20261210, git 7454a8e, OS
- ✅ ticket #3: no home path / user name reached the server
- ✅ ticket #2 (cmdline): screenshot, version 7454a8e-20261210, git 7454a8e, OS
- ✅ ticket #2: no home path / user name reached the server
- ✅ ticket #1 (inspector): screenshot, version 7454a8e-20261210, git 7454a8e, OS
- ✅ ticket #1: no home path / user name reached the server
- ✅ ticket screenshot is a PNG of 111 KB (deflated, 1x)
- ✅ dash /3daw/ page served
- ✅ dash page rendered (DOM dump empty; judged by the screenshot, see shots/09)
- ✅ dash page screenshot (headless Chrome)
- ✅ A/B scrubbing: 3 private strings in the panels/notes, 0 on the server
- ✅ 3DAW quit cleanly (shutdown complete in its log)
- ✅ no new 3daw crash report in ~/Library/Logs/DiagnosticReports

## A/B 1: reporting a bug, the old way vs Share

| | old way (manual screenshot + description) | Share (new) |
|---|---|---|
| user steps | 14 | 3 |
| information always captured (of 7) | 2 | 7 |
| description | yes | yes |
| screenshot | yes | yes |
| app version | only if the reporter looks it up | yes |
| git hash | no | yes |
| OS | only if the reporter looks it up | yes |
| panel content (element id/source, command output, log lines) | only if copied by hand | yes |
| home path + user name removed | only if the reporter edits them out | yes |

Old-way steps (modelled): press Shift-Cmd-4, drag over the window; find the screenshot on the Desktop; open the browser / tracker; New issue; type the description; drag the screenshot in; open 3DAW's About / title to read the version; type the version; open About This Mac; type the OS version; open the log folder in Finder; open the newest log, select + copy the relevant lines; paste the lines; submit.
Share steps (measured): click the note field; type the note; click Share. Seconds to a filed ticket: {'inspector': 0.3, 'cmdline': 0.3, 'syslog': 0.29}.

**Verdict:** Share takes 3 actions instead of 14, and every ticket carries the version, git hash, OS and the panel's own content, which the manual way only has when the reporter remembers to add them.

## A/B 2: scrubbing off vs on

| private string | in the panels + notes (would leave with scrubbing off) | on the server (scrubbing on) |
|---|---|---|
| /Users/<user> | 1 | 0 |
| <scratch HOME> | 1 | 0 |
| <user> | 1 | 0 |

**Verdict:** with scrubbing on, none of these strings reached the server. pixels are not scrubbed: the screenshot can be unticked per panel (D98).

## Shots

- ![01-panels.png](shots/01-panels.png)
- ![02-hover-outline.png](shots/02-hover-outline.png)
- ![03-pinned-source.png](shots/03-pinned-source.png)
- ![04-accent-live.png](shots/04-accent-live.png)
- ![05-command-line.png](shots/05-command-line.png)
- ![06-system-log.png](shots/06-system-log.png)
- ![07-shared.png](shots/07-shared.png)
- ![08-ticket-screenshot.png](shots/08-ticket-screenshot.png)
- ![09-dash-3daw.png](shots/09-dash-3daw.png)
