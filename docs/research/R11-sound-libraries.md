# R11 — Royalty-free sound libraries & licences (D32–D34)

Thread R11, 2026-12-05. Fills proposed new SPEC section **14. Sounds & licences**.
Experiment: `experiments/R11-sound-libraries/`.

## 1. Answer in 5 lines

1. Ship two network sources at the start. **Openverse** needs no key and already indexes about 592k Freesound sounds plus Wikimedia audio and Jamendo. **Freesound** gives richer search (BPM, pitch, similarity) and, with the user's OAuth login, original-quality files.
2. **Pixabay has no audio API.** The official API covers only images and videos, and its terms forbid scraping. Pixabay stays out until it publishes one (D33's condition is not met).
3. Each library is a **source plugin**: one interface with search, preview, fetch and licence normalisation. Results flow into ⌘K, the browser and MCP. Offline packs (e.g. Sonniss GDC) arrive through a "local pack" source the user points at a folder. We never bundle or auto-download those packs.
4. Every imported sound gets a **licence record** stored in the project (source, id, author, page URL, normalised licence, SHA-256). Export writes `CREDITS.md`/`.json`. It warns on NC/SA and blocks ND or unknown licences until the user overrides.
5. Two terms questions need Jorik and a mail to Freesound/UPF before release: the Freesound API's terms say it is free **for non-commercial use only** and **one key per application** (§6).

## 2. Findings with sources

### Freesound API v2 — https://freesound.org/docs/api/
- **Auth.** Token auth (header `Authorization: Token <key>` or `?token=`) is enough for search, sound details and **previews**. **OAuth2 is required** for original-file download (`/apiv2/sounds/<id>/download/`), packs, uploads, ratings and bookmarks. Source: authentication.html, overview.html.
- **OAuth2.** Authorization-code flow with **PKCE S256 required**; apps registered before Nov 2026 are temporarily exempt. Authorize URL `https://freesound.org/apiv2/oauth2/authorize/`, token URL `.../oauth2/access_token/`. Codes live 10 min and access tokens 24 h; refresh tokens rotate. Apps are **public clients**, so the secret is optional. The docs say not to embed a secret in distributed compiled apps. A Bearer token also works on every token-auth endpoint.
- **Rate limits.** 60 requests/min and 2000/day for normal calls. Downloads and writes: 30/min and 500/day. Over the limit returns HTTP 429. Higher limits are available on request.
- **Search.** `GET /apiv2/search/`, `query=`, Solr filter syntax `filter=license:"Creative Commons 0" duration:[0.1 TO 2] bpm:[118 TO 122] tag:kick`. Filterable fields include `bpm`, `pitch`, `note_name`, `note_midi`, `samplerate`, `channels`, `type`, `pack`, `username`, `gen_ai_preference`. Sort by score, duration, created, downloads or rating. `page_size` ≤ 150. Always set `fields=` to avoid extra calls per result. **Similarity search:** `similar_to=<id|vector>` with spaces `laion_clap` (512-d) and `freesound_classic`, plus `/sounds/<id>/similar/`. Descriptor values (bpm, pitch) are estimates, and the docs say they "might not be always accurate".
- **Previews.** `preview-hq-mp3` (~128k), `preview-lq-mp3`, `preview-hq-ogg` (~192k), `preview-lq-ogg`. Waveform and spectrogram PNGs are also provided.
- **Licences.** CC0 1.0, CC-BY 4.0, CC-BY-NC 4.0 for current uploads. Legacy sounds can be CC-BY/BY-NC 3.0 or **Sampling+ 1.0** (help/faq). The FAQ asks users to credit title, author, link and licence, and Freesound hosts an attribution list.
- **API terms** (https://freesound.org/help/tos_api/ and https://freesound.org/docs/api/terms_of_use.html). The licence is "temporary", revocable and non-transferable. "You can use the Freesound API for free only for non-commercial purposes." Commercial terms are negotiated with UPF. "One Access Key per Application", and keys "may be revoked if you share them". Cached copies are allowed only "as necessary"; no full-database copies and no scraping. Credit "Freesound and sound creators in accordance with the sounds' licenses."

### Pixabay — https://pixabay.com/api/docs/
- The API intro covers "royalty-free images and videos". The only endpoints are `/api/` (images) and `/api/videos/`. **No audio, music or SFX endpoint exists.** "music" appears only as an image category.
- Terms §8 prohibit "scraping and the use of programs or robots for automatic data collection" and bulk copying. The API itself asks users to "cache requests for 24 hours" and to avoid systematic mass downloads.
- The Pixabay Content License does cover "Audio" (terms §2). Commercial use is allowed; selling content standalone or unaltered is not. **Decision: no Pixabay source.** Re-check yearly.

### Openverse — https://api.openverse.org/v1/ (WordPress.org)
- **No key needed.** Measured response headers: `x-ratelimit-limit-anon_burst: 100/min`, `anon_sustained: 1000/day`. Registering (OAuth2 client_credentials, `/v1/auth_tokens/token/`) unlocks the "standard" tier; the docs give no number for it.
- Audio search params, from the live OpenAPI schema `/v1/schema/`: `q, source, excluded_source, license, license_type (all|all-cc|commercial|modification), category (audiobook|music|news|podcast|pronunciation|sound_effect), length (shortest|short|medium|long), extension, mature, filter_dead, page_size` (default 20).
- Sources (`/v1/audio/stats/`, measured): wikimedia_audio 4.01M, jamendo 645k, freesound 592k.
- Each result has `license`, `license_version`, `license_url`, `creator`, `creator_url`, `foreign_landing_url`, a ready-made **`attribution` string**, a preview `url`, `alt_files` (for Freesound: the OAuth original URL), `duration` (ms), `waveform` endpoint, and `audio_set` (the pack).
- **Gotcha (measured):** `category` is `null` on every Freesound item, so `category=sound_effect` silently drops all of Freesound. Filter by `source=freesound,wikimedia_audio` instead.
- Terms (docs.openverse.org/terms_of_service.html): apps must "prominently indicate" they use Openverse, must respect the rate limits and must not scrape. Openverse "does not verify" licence status, so the user stays responsible. Fees for heavy or commercial use are possible.

### Other sources
| Source | API | Licences | Fit for 3DAW |
|---|---|---|---|
| **Wikimedia Commons** | MediaWiki Action API, `prop=imageinfo&iiprop=extmetadata` (no key; descriptive User-Agent) | per file: CC0/PD/CC-BY/BY-SA; `extmetadata` holds licence + artist as HTML | Reached through Openverse already; a direct source is v2 work |
| **Internet Archive** | `advancedsearch.php?output=json`, `licenseurl` is a returnable field; bots must send a descriptive User-Agent and honour 429/Retry-After | per item; many items have no licence → exclude | v2 source; mostly long recordings, low value for samples |
| **Jamendo** | API v3, registered app (client id) | CC per track; free API tier is **non-commercial apps, 35k req/month**; commercial via Jamendo Licensing | full songs, not samples; reachable via Openverse `--music` |
| **Sonniss GDC bundles** | none (download from sonniss.com) | Licence v2.0 (27 Aug 2026): royalty-free, commercial OK, no attribution required; **may not be redistributed "as sound effects"**, including inside an SDK or sample pack; **no AI training** | "Local pack" source only: user downloads, 3DAW indexes the folder; record licence = "Sonniss GDC v2.0" |
| **BBC Sound Effects** | not verified — the site refused the fetch tool, so its RemArc terms were not read | widely reported as personal/educational/research only; commercial via a third party | **not integrated** until someone reads the terms by hand |
| Splice, Looperman, Sample Focus, FMA | no public API known (not verified) | — | do not scrape; out |

## 3. Options compared + recommendation

**Which Freesound auth to ship**
| Option | Pros | Cons |
|---|---|---|
| A. Embed our API key (token auth) | zero-click search | the token *is* the client secret; open source = public key = shared key → revocable (ToS); one shared 2000/day quota for all users |
| **B. OAuth2 + PKCE, public client (client_id only)** | no secret in the repo; per-user quota; also unlocks original downloads | user must log in to Freesound once |
| C. User pastes their own API key | works offline of our app registration | friction; keys in settings files |

**Recommendation:** B by default, with C as an advanced setting (env `FREESOUND_API_KEY` or keychain). Before login, Freesound content is still searchable and previewable through **Openverse** (no key). The ⌘K/browser experience therefore works on first launch, and logging in adds BPM/pitch filters, similarity search and lossless originals.

**Preview vs original:** preview MP3/OGG for auditioning and for "quick drag" (marked `quality: preview` in the record). Fetch the original on drop when the user is logged in, or replace the preview later with "Upgrade to original". Never export a preview-quality file silently: export lists any previews still in use.

**Caching:** content-addressed by `sha256(source:id)`, under `~/Library/Caches/3DAW/sounds/<source>/` with a `.licence.json` sidecar. Search responses get a 10-minute in-memory LRU. Previews go to a disk LRU (default 2 GB) that is evictable, which matches Freesound's "only as necessary". **Imported** files are copied into the project's media folder, never just the cache, so projects stay portable and sync over iroh-blobs (D15). We never prefetch or mirror (both ToS forbid bulk copies).

## 4. Experiment

**Built:** `experiments/R11-sound-libraries/sounds.py`, a stdlib-only Python CLI (no dependency licences to check). It has `Source` plugins `Openverse` and `Freesound`, a licence normaliser to SPDX-style ids with flags (attribution / noncommercial / sharealike / noderivs → severity `ok | credit | warn | block`), a preview cache with sidecar licence records, and a credits writer (`CREDITS.md` + `CREDITS.json`).

**Run:**
```
cd experiments/R11-sound-libraries
python3 -I sounds.py search "kick drum" -n 10
python3 -I sounds.py fetch 1 6
python3 -I sounds.py credits 1 2 6 --title "R11 demo"
```

**Result (2026-12-05):** `FREESOUND_API_KEY` was **not set**, so the Freesound source was skipped with a message and **only Openverse ran**. The Freesound code path is written to the documented API but is **untested**.
- Openverse search: 10 results in 600–1100 ms (5 runs), anonymous quota headers read live.
- "kick drum" → 8 × CC0, 2 × CC-BY-NC-4.0 (all Freesound via Openverse).
- `--commercial` "rain" → CC-BY-4.0 and CC0 only.
- First run with `category=sound_effect,music` returned only Jamendo songs, several CC-BY-NC-ND (→ `block`). That is how the category gotcha above was found.
- `fetch` cached 2 previews (6.4 kB, 10.5 kB MP3) with licence sidecars.
- `credits` wrote a 3-line credits file plus an NC condition note, and printed `WARNING [warn] … CC-BY-NC-4.0 — NonCommercial`.
- The licence normaliser maps 13 sample inputs (Openverse codes, Freesound names, CC URLs, Sampling+, PDM, ND, garbage) correctly. Unknown inputs → `block`.
- Logs: `out/run-2026-12-05.txt`, `out/CREDITS.md`.

## 5. Proposed SPEC text — 14. Sounds & licences

### Behaviour
- **Sources.** A sound *source* is a plugin module. v1 ships `local` (user folders and packs, e.g. Sonniss GDC; files are never bundled), `openverse` (no login) and `freesound` (optional login). Settings › Sounds lists the sources with on/off, login state and quota left.
- **⌘K.** Typing a query shows local actions first (instant). Sound results stream in under a **Sounds** group as each source answers. Sounds are ranked local library → logged-in Freesound → Openverse, and duplicates are removed by landing-page URL, preferring the direct source. Each row shows name, author, duration, licence badge (`CC0`, `BY`, `BY-NC` …, with a warning tint for NC/SA and red for ND/unknown), source and BPM/key when known. ↑/↓ moves through results; **auditioning follows the selection** (preview starts on select, stops on leave, no motion per D36). ⏎ imports into the selected track at the playhead. ⌥⏎ adds to the browser's Favourites.
- **Filter chips / syntax:** `lic:cc0`, `lic:commercial` (CC0/BY/PD only), `dur:<2s`, `bpm:120`, `src:freesound`, `similar:` (Freesound, logged in).
- **Browser area editor "Sounds"** (D27): the same search with a result list, waveform image, licence panel (author, link, licence text summary, attribution line) and pack/related tabs.
- **Preview in project key/tempo.** A toggle ("Sync") previews at the project tempo, using the source's BPM when given, otherwise our own onset/tempo estimate on the preview, warped by the engine's time-stretch. Pitch-shifting to the project key uses the detected root (Freesound `note_name` or our own estimate). Detected values are shown as estimates and editable.
- **Drag to timeline.** Dragging a result creates a clip at once with the preview file and a "fetching original" badge. When the original arrives (Freesound login), the clip's media is swapped sample-exactly (same length after resample), and the undo history treats it as a single step.
- **Licence check at import.** Importing an `ND` or `unknown` sound asks once ("cannot be modified / licence unknown — import anyway?"). NC/SA import silently but show the badge.
- **Export (D34).** Every export (audio, stems, `.als`, project) writes `<name>.credits.md` and `<name>.credits.json` next to the output, listing every sound used (directly or inside frozen or resampled clips) with title, author, link, source and licence. Sounds with no attribution obligation are listed too. If any used sound is NC, SA, ND, unknown or still preview-quality, a single warning sheet lists them grouped by reason, with actions *Replace…*, *Remove*, *Export anyway*. Override sets a per-export flag that is written into the credits JSON. Commercial-release presets (e.g. "Master for distribution") fail on NC until overridden.
- **Attribution to services.** About › Credits states "Sound search powered by Openverse and Freesound" (Openverse terms).

### Data model
Per project, CRDT-safe (D14): `sounds: Map<SoundRef, SoundRecord>`, where clips reference a `SoundRef` instead of copying the metadata.
```
SoundRecord {
  ref: "freesound:274775" | "openverse:<uuid>" | "local:<sha256>"
  source, source_id, upstream            // openverse items keep their upstream (freesound/jamendo/wikimedia)
  title, author, author_url, page_url
  licence { id (SPDX-style: CC0-1.0, CC-BY-4.0, CC-BY-NC-4.0, Sampling+-1.0, PDM-1.0, LicenseRef-Sonniss-GDC-2.0, UNKNOWN),
            url, attribution, noncommercial, sharealike, noderivs }
  quality: preview | original
  media_sha256, fetched_at, est { bpm?, root? }, user_override?: { reason, by, at }
}
```
Records are append-only per ref. Replacing media keeps the same ref and updates `quality` and `media_sha256`.

### Engine
Preview playback goes through the normal audition bus (not the audio thread's allocation path). Decoding and stretching happen on a worker, and the engine receives a ready buffer via the lock-free command queue (R3). Network, decode and licence work never run on the audio thread.

### UI
The licence badge uses tokens `licence.ok`, `licence.credit`, `licence.warn`, `licence.block` (R9 to add). Overlay transparency follows D26 (⌘K is an overlay). Everyday UI has no animation (D36).

### MCP (D13, D32 — every palette action is a tool)
- `sounds.search {query, sources?, licence?: "any"|"commercial"|"cc0", duration?, bpm?, page?} → [{ref, title, author, licence, duration, preview_url, bpm?}]`
- `sounds.preview {ref, sync?: bool, stop?: bool}` (audition bus)
- `sounds.import {ref, track?, position_beats?, quality?: "preview"|"original"} → {clip_id}`
- `sounds.licence {ref} → SoundRecord`
- `project.credits {format: "md"|"json"} → text` and `project.licence_check → [{ref, severity, reasons}]`
- `sounds.sources → [{id, enabled, logged_in, quota_left}]`
- Resource: `3daw://project/sounds` (the record map).
Mod-supplied sources register through the native plugin API with the same interface:
```
SoundSource { id, display_name, needs_login,
  search(q, filters, page) -> Result[], preview(ref) -> url|bytes,
  fetch(ref, quality) -> file, normalise_licence(raw) -> Licence, terms_url }
```

### Tests
- Golden licence-normaliser table (Openverse codes, Freesound names, CC URLs, Sampling+, PDM, ND, garbage → block).
- MCP workflow: search → import → export, then assert the credits file contents and that the warning sheet appears for an NC fixture.
- Recorded-HTTP fixtures per source (no live network in CI).
- Dedupe of the same Freesound sound arriving through two sources.
- The preview→original swap keeps clip length and undo as a single step.

### Experiment
`experiments/R11-sound-libraries/` (Openverse verified live, Freesound path untested without a key).

## 6. Open questions / new decisions needed

1. **Freesound commercial clause.** The API terms say it is free "only for non-commercial purposes". 3DAW is free AGPL software with no revenue, which plausibly counts as non-commercial. Any paid tier, hosted service or sponsorship should be cleared with UPF first. → *Proposal:* email UPF (freesound contact form) describing 3DAW before public release. This is an outward-facing step, so it needs Jorik's OK (Stop-and-ask).
2. **Freesound key in an open-source app.** We propose OAuth2 PKCE with a public `client_id` and no secret in the repo. Confirm with UPF that one registered client_id shared by all installs is OK under "one key per application". → new decision D3x.
3. **Pixabay:** no audio API, so D33's Pixabay clause is not met. Record that as a decision ("no Pixabay until an official audio API exists").
4. **BBC Sound Effects:** terms not read (site refused automated fetch). Someone reads the RemArc licence by hand. Default: not integrated.
5. **Export gate strength:** is "warn + override" enough for NC in commercial presets, or should those presets hard-block? Proposed: warn + logged override.
6. **AI features:** Sonniss forbids AI training, and Freesound exposes `gen_ai_preference`. If 3DAW ever trains on or generates from library sounds, filter on these flags. A decision is needed only when such a feature is proposed.
7. **Multiplayer (R6):** sound records are CRDT data. Does a collaborator need their own Freesound login to fetch originals, or do they get them via iroh-blobs from the peer who imported them? The latter is redistribution between project members. CC allows it, but it should be checked against the Freesound API ToS "no distribution from any location other than your Application". The proposed answer is that it's fine, because it happens inside our application.
