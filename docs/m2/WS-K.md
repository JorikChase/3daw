# WS-K — sounds (`src/sounds/`)

R11 port for ⌘K + sounds (D32–D34, A12). Status 2026-12-06: delivered, not wired.

## API (root.zig)
- `Source` (ptr + vtable; `Source.from(T, impl, kind)`):
  `search(arena, query, Filters{licence: any|commercial|cc0, min/max_duration, page, page_size}) ![]Result`,
  `preview(gpa, *Result) !PreviewAudio`, `download(gpa, *Result, dest: Io.Dir) !LocalFile`.
- Sources: `Openverse` (no key; searches `source=freesound,wikimedia_audio`, never `category=`),
  `Freesound` (`Auth.api_key` from `FREESOUND_TOKEN` for dev; `Auth.bearer` after OAuth → originals),
  `Local` (folder; `<file>.licence.json` sidecar or `LicenseRef-User`).
- OAuth2 + PKCE (public client, no secret): `freesound.Pkce.generate`, `authorizeUrl(client_id, redirect, pkce)`,
  `Loopback.listen(io, 53682)` + `waitForCode(state, timeout)`, `exchangeCode`, `refresh`.
  Redirect: `http://127.0.0.1:53682/freesound/callback` — register exactly this with Freesound.
  Client id comes from env `FREESOUND_CLIENT_ID` (`Config.fromEnv`). Token storage (Keychain) is not done.
- `Search` (one per query): `run(query, filters, Callback)` queries all sources concurrently
  (`Io.Group`), streams `Event{batch, superseded, failed, done}` serially; dedup by landing URL
  (scheme/www/trailing slash/case ignored), higher rank wins: local → Freesound → Openverse. When a
  better duplicate arrives later, the earlier row comes back in `superseded` (remove it).
  `results(gpa)` = ranked merged list. To cancel, run `run` in `io.concurrent` and cancel it.
- `Library.create(gpa, io, Config.fromEnv())` wires net + cache + sources; `setFreesoundAuth` after login.
- `Cache`: `~/Library/Caches/3DAW/sounds/<source>/<key16>.<ext>` (+ licence sidecar) and
  `search/<key16>.json` (10-min TTL); `prune(max_bytes)` evicts oldest.
- `Net`: shared `std.http.Client`, UA `3DAW/0.2`, total timeout per request (request races a timer,
  loser canceled), body limit, credentials only in privileged headers (dropped on cross-host redirects).
- `Licence` record → `<file>.licence.json` {licence_id, licence_url, author, title, source, source_id,
  upstream, landing_url, attribution, flags, quality, sha256, fetched_at}. `licence.normalise` covers
  Openverse codes, Freesound names, CC URLs, Sampling+, PDM; anything else = `UNKNOWN` (block).
- `credits.writeFile(gpa, io, project_dir, used)` → `CREDITS.txt`; `credits.check(gpa, used)` →
  `Warnings` (NC/SA/ND/unknown/preview-quality, counts, `worst`); `credits.collect` reads sidecars.

## Preview decoding (gap)
No MP3/OGG/FLAC decoder in pure Zig here. `PreviewAudio` decodes WAV via `io.wav`; everything else
returns the encoded bytes + `url` + `cache_path` with `needs_decoder = true`. Freesound previews are
chosen as MP3 (`preview-hq-mp3`) so macOS AudioToolbox (`ExtAudioFileOpenURL` on `cache_path`) can
decode them in phase B; Ogg Vorbis (some Wikimedia files) would still need a decoder (stb_vorbis or skip).

## Tests
`zig build test-sounds` once wired. Offline: licence golden table, sidecar round trip, fixtures
(`testdata/*.json`, synthetic), filters, dedup/ranking/streaming with fake sources, failing source,
credits text + check, cache TTL/prune, loopback timeout, PKCE RFC 7636 vector, loopback OAuth redirect,
local source end to end. Network opt-in: `SOUNDS_NET=1` (Openverse; Freesound also needs `FREESOUND_TOKEN`).
Run 2026-12-06: offline 26 pass / 2 skip; `SOUNDS_NET=1` 27 pass (Openverse 10 results ~0.2–1 s,
MP3 preview cached, download + CREDITS.txt written), Freesound skipped (no token).

## Integrator steps
1. `buildcfg/ctx.zig`: add `sounds: *std.Build.Module = undefined,`.
2. `build.zig`: `@import("src/sounds/build_part.zig").add(b, &c);` after io.
3. Phase B: MCP tools `sounds.search/preview/import/licence`, `project.credits`, `project.licence_check`
   on top of `Library`/`Search`/`credits`; About › Credits "powered by Openverse and Freesound".
