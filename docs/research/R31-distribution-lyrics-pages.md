# R31 — Distribution, lyrics and Resolve-style pages

Research only, 2026-12-14. Nothing was signed up for, submitted or downloaded. Sources are listed per section; facts we could not confirm on a first-party page are marked *(unconfirmed)*. R30 (other open-source DAWs) is not repeated here.

Jorik's question: can 3DAW offer distribution and lyrics as built-in services (RouteNote, or something more open and stable), and can the whole path from idea to release live on separate layouts, the way DaVinci Resolve splits work into pages?

## Answer in short

1. **Do not become a distributor and never touch money.** No consumer distributor (RouteNote, DistroKid, TuneCore, CD Baby, Amuse, Ditto …) has a public API that lets a third-party app upload releases for a user. DistroKid's terms forbid automated access outright. B2B "distribution APIs" exist (LabelGrid, Revelator, SonoSuite, FUGA), but they make *3DAW* the label or distributor of record. That brings contracts, payouts, tax forms, fraud and takedown duties, and monthly fees from $139.
2. **Recommended route: a distributor-neutral Release page plus hand-off.** 3DAW checks and packages everything a distributor asks for: masters that pass loudness and true-peak checks, validated cover art, full metadata and credits, ISRC/UPC fields, and lyrics as plain text, LRC and TTML. It exports that as a **Release Kit** folder. It then opens the distributor the artist picked, in their browser, at its upload page. The artist signs in there and pastes or drops the files. There is no OAuth and no partner deal, so 3DAW takes on no liability. Every distributor works the same way, including RouteNote.
3. **Open routes are an extra, not a replacement.** SoundCloud's public API allows OAuth (PKCE) uploads on the user's behalf. Self-hosted AGPL options (Funkwhale, and Faircamp static sites) are open-source "release your own way" routes. None of them reaches Spotify or Apple Music. Only a DDEX-speaking distributor does that.
4. **Lyrics are the part 3DAW can own completely.** Build a Lyrics page: write against the timeline, tap-sync during playback, then auto-align on the device. The vocal is split with the bundled Demucs (D182) and aligned with an Apache-2.0 forced aligner (Qwen3-ForcedAligner-0.6B), with a wav2vec2/CTC fallback. Export LRC (line and word level), Apple-style TTML and plain text. Lyrics reach Spotify and most stores through **Musixmatch**: via a distributor's Musixmatch partnership, such as DistroKid's Lyric Blaster, or the artist's own free Musixmatch verified-artist account. Apple Music also has its own route.
5. **Pages = D160 workflow presets arranged as a pipeline.** Resolve's model is one project with several fixed, task-shaped pages and a page bar to jump between them. 3DAW already has the parts: D27 areas, `design/presets/*.zon` and D160 focus presets. Proposed pages: **Sketch · Arrange · Sound · Mix · Master · Lyrics · Release**. Each is an ordinary editable workspace preset. The page bar is optional, so D122's "Live-faithful default" still holds.

## 1. Distributors

### 1.1 RouteNote first

| | finding | source |
|---|---|---|
| Company | Private UK company founded 2007 by Steven Finch, based in Truro (Cornwall). Partnered with SoundCloud in 2016 | [Wikipedia](https://en.wikipedia.org/wiki/RouteNote) |
| Tiers | **Free**: artist keeps 85 % of royalties. **Premium**: 100 %, about $10 per single plus about $9.99/year renewal per release (EP and album prices vary by selector) | [Wikipedia](https://en.wikipedia.org/wiki/RouteNote), [RouteNote Premium](https://routenote.com/premium-music-distribution), [RouteNote support: renewal](https://support.routenote.com/?p=2684); third-party price check: [Dynamoi](https://dynamoi.com/reviews/routenote) |
| Public API / developer docs | **None found.** The site has no developer section; a competitor's audit of 20 RouteNote pages also found none | [LabelGrid comparison](https://labelgrid.com/compare/routenote-alternative/) (competitor, treat as a claim) |
| White label / reseller | A `/partner` page exists in the site nav (not read). Its blog pitches RouteNote to record labels as a client, not as a white-label platform *(unconfirmed)* | [RouteNote blog](https://routenote.com/blog/the-perfect-distributor-for-record-labels/) |
| Terms for integrating apps | `/terms` returned 404 when read, so we could not confirm anything *(unconfirmed)* | — |
| Lyrics | **RouteNote does not deliver lyrics with a release.** It offers a free AI tool that makes timed-lyrics files and points artists to Musixmatch (Spotify) and Apple Music for Artists | [RouteNote Radar: Spotify synced lyrics](https://routenote.com/radar/how-to-add-synced-lyrics-to-spotify-for-free-complete-artist-guide/), [RouteNote Radar: Apple TTML](https://routenote.com/radar/how-to-add-lyrics-to-apple-music-a-guide-to-synced-lyrics-and-ttml/) |
| Reputation | Long-running (19 years), independent, and the only major distributor with a real free tier. Its marketing arm is PUSH.fm. We found no big payout scandal in what we read; Trustpilot was not checked | as above |

**Verdict on RouteNote:** it is a reasonable, independent and stable choice for artists, and it is a good *default suggestion* in a hand-off list because its free tier suits people who can't pay (D66). It offers no integration surface beyond "open its website", and it doesn't carry lyrics, so 3DAW's lyrics export plus Musixmatch fills that gap.

### 1.2 Ranked table

The ranking is for 3DAW's purpose: a trustworthy, stable place to *send artists to*, with how deeply an app can integrate given as a separate column. Trust and stability come first, then cost and rights kept, then integration. Every consumer distributor below lets artists keep 100 % of their copyright. "Rights kept" here means the royalty share.

| # | service | owner / history | cost (2026) | artist's royalty share | API / integration surface | how 3DAW could integrate | notes |
|---|---|---|---|---|---|---|---|
| 1 | **DistroKid** | DistroKid LLC (Delaware), the largest DIY distributor | $24.99 / $44.99 / $89.99 a year | 100 % | No public API. Terms bar automated access and combining the service with third-party software. Affiliate programme (Impact) and a $10 member referral | Deep link only, plus an affiliate link if Jorik wants one (§5) | **Best lyrics path**: plain lyrics on every plan, synced lyrics via Lyric Blaster (Musixmatch, renewed Nov 2026), Apple synced lyrics on Musician Plus. Releases come down if the subscription lapses. [pricing](https://distrokid.com/pricing/), [terms](https://distrokid.com/terms/), [partners](https://distrokid.com/product/partners/), [MBW on Musixmatch renewal](https://www.musicbusinessworldwide.com/musixmatch-and-distrokid-renew-lyrics-distribution-partnership-under-multi-year-deal/), [DistroKid synced lyrics](https://distrokid.com/resources/blog/you-can-now-upload-synced-lyrics-with-distrokid) |
| 2 | **CD Baby** | Downtown Music, now part of Virgin Music Group / UMG (deal completed 20 Feb 2026 per Wikipedia; EU review outcome not checked) | $9.99 per single, $14.99 per album, one-off | 91 % (9 % commission) | None public | Deep link | Releases stay up with no yearly fees, which is good for people who can't pay every year. Now owned by a major label. [pricing](https://cdbaby.com/pricing/), [Downtown Music Holdings](https://en.wikipedia.org/wiki/Downtown_Music_Holdings) |
| 3 | **RouteNote** | Private UK company, since 2007 | Free, or about $10 per release plus about $9.99/yr (Premium) | 85 % (free) / 100 % (Premium) | None | Deep link | Best for people who can't pay; independent. No lyrics delivery (§1.1) |
| 4 | **TuneCore** | Believe (bought it in 2015) | $22.99–$84.99 a year (or per release $24.99/$44.99) | 100 % | None found | Deep link | [pricing](https://www.tunecore.com/pricing), [about](https://www.tunecore.com/what-is-tunecore) |
| 5 | **Ditto Music** | UK; owner not stated on the page | $19 / $59 / $109 a year | 100 % | None; affiliate and refer-a-friend pages exist | Deep link | Has an "upload lyrics" tool (partner not confirmed). [pricing](https://dittomusic.com/en/pricing) |
| 6 | **iMusician** | Swiss company | Pay per release (10 % or 0 % commission) or AMPLIFY subscriptions | 90–100 % | None; partners page not read | Deep link | European, Swiss law. [pricing](https://imusician.pro/en/pricing) |
| 7 | **Amuse** | Amuseio AB (Sweden) | $23.99–$59.99 a year | 100 % while subscribed, **75 % after the plan ends** | None | Deep link | The free tier is gone; watch the expiry clause. [pricing](https://www.amuse.io/pricing) |
| 8 | **UnitedMasters** | US, venture-backed | Free (90 %) or SELECT $59.99/yr (100 %) | 90 / 100 % | None | Deep link | Brand-deal marketplace. Reported: cancelling a paid plan takes releases down. [launch post](https://news.unitedmasters.com/blog/unitedmasters-launches-select), [MBW](https://musicbusinessworldwide.com/unitedmasters-now-gives-artists-100-of-royalties-via-5-per-month-subscription-tier) |
| 9 | **LANDR** | Montreal | Distribution from about $27.99/yr (secondary source) | *(unconfirmed)* | **Mastering API** for partners (not distribution) and a referral programme | Deep link; mastering API not needed (D183 Matchering) | [pricing](https://www.landr.com/pricing), [LANDR lyrics help](https://support.landr.com/hc/en-us/articles/1500011080622-How-do-I-get-my-lyrics-on-streaming-platforms-like-Spotify-and-Apple-Music) |
| 10 | **Symphonic** | Tampa, label-focused | about $29.99/yr (secondary) | *(unconfirmed)* | Site blocked our reader | Deep link | For labels more than solo artists |
| 11 | **Too Lost** | New York | *(unconfirmed; site blocked our reader)* | — | — | Deep link | Not enough first-party information to rank higher |
| 12 | **Stem** | US | — | — | — | — | Site blocked our reader. It moved to invite-only label services years ago *(unconfirmed)*; not an option for DIY artists |
| ✕ | **Level Music** (Warner) | **Shut down.** Warner announced closure in Sept 2024; operations ended 31 July 2025 | — | — | — | — | Do not list. A warning for the stability score: the majors (Spinnup 2022, Level 2025) close their DIY arms. [MBW](https://www.musicbusinessworldwide.com/warner-music-group-to-shut-tunecore-rival-level-music1/), [DMN](https://www.digitalmusicnews.com/2024/09/26/warner-music-axes-distributor-level-music-as-cutbacks-continue/) |

**B2B white-label distribution APIs.** These make 3DAW the client, not the artist:

| service | owner | access | price | what it would mean for 3DAW |
|---|---|---|---|---|
| **LabelGrid** | Denver, CO | **Public REST docs**, bearer token, sandbox on every plan; white-label "Imprint" waitlist | API from **$139/month** (to $879+), 95 % royalties on standard DSPs | The only one Jorik could test without a sales call. 3DAW (or Jorik's company) becomes the label account; every artist's money flows through it. [white-label & API](https://labelgrid.com/solutions/white-label-and-api/) |
| **Revelator** | Revelator Ltd (Israel/US); delivers on Warner's DSP deals | Public docs; credentials only via a representative; partner key plus a "child account" per artist (`/partner/account/signup` creates the label, payee and contract) | Not public | The model fits a "3DAW distribution" brand exactly, which is why it is a business, not a feature. [API docs](https://api-docs.revelator.com/), [pricing](https://revelator.com/pricing/revelator-api) |
| **SonoSuite** | SonoSuite S.L. (Barcelona) | Sales only; API on plans "starting from 5,000 tracks" | Not public | Built to make new distributors. [sonosuite.com](https://sonosuite.com) |
| **FUGA** | Downtown → Virgin Music Group / UMG | Sales only | Not public | Enterprise, major-owned. [fuga.com](https://fuga.com) |

**Open and standards-based routes:**

| route | licence | reaches | integration |
|---|---|---|---|
| **DDEX ERN direct to stores** | DDEX standards are free to implement under a free DDEX implementation licence. A DPID identifies the sender | Only stores that accept you as a content provider. Spotify and Apple don't take individuals | Not viable for artists. Useful as the **internal metadata model** (§2). [ddex.net](https://ddex.net/standards/electronic-release-notification-message-suite/) |
| **SoundCloud API** | Proprietary service with a public API | SoundCloud | **Yes, real OAuth 2.1 + PKCE upload** (`POST /tracks`, up to 4 GB / 24 h per track). Needs a registered app (client id/secret). [API guide](https://developers.soundcloud.com/docs/api/guide) |
| **Audius / Open Audio Protocol** | Open protocol | Audius | REST API and JS SDK; protocol-level upload tutorial exists; third-party upload auth *(unconfirmed)*. [docs](https://docs.audius.co/) |
| **Funkwhale** | AGPL-3.0-or-later | Fediverse (self-hosted) | Has an API; same licence family as 3DAW. [NLnet](https://nlnet.nl/project/Funkwhale/), [YunoHost](https://apps.yunohost.org/app/funkwhale) |
| **Faircamp** | Open source (licence *unconfirmed*) | Your own static website (a self-hosted Bandcamp-style page) | 3DAW could write a Faircamp-ready folder. [We Distribute](https://wedistribute.org/2023/11/introducing-faircamp/) |
| **Mirlo** | Open source (licence *unconfirmed*) | Mirlo, a co-op Bandcamp alternative | Later |

**Bottom line on "more trustworthy, open and stable":** no open distributor reaches Spotify or Apple Music. The stable choices are the old independents (CD Baby 2000s, RouteNote 2007, TuneCore 2005, DistroKid) and the Europeans (iMusician, Ditto). Ownership is drifting to majors (CD Baby, FUGA → UMG; TuneCore → Believe). For a third-party app, the open part is the **files and metadata**, not the pipe. So 3DAW should own the package and stay neutral about the pipe.

### 1.3 Recommended integration route

```
          3DAW (local, offline)                                  artist's browser
┌──────────────────────────────────────────────┐      ┌──────────────────────────────────┐
│ Release page                                  │      │ distributor upload form           │
│  metadata ✓ artwork ✓ masters ✓ lyrics ✓ ──► │ Kit  │ (RouteNote / DistroKid / CD Baby │
│  checks against the chosen distributor's spec │ ───► │  / TuneCore / …) — artist signs   │
│  "Open <distributor>" button                  │      │  in, pastes, drops files          │
└──────────────────────────────────────────────┘      └──────────────────────────────────┘
              │ optional, user-opted:  SoundCloud OAuth upload · Faircamp folder · Funkwhale
              └─ lyrics: LRC/TTML for Musixmatch / Apple Music for Artists / distributor lyric form
```

- **Tier 0 (build): Release Kit export.** A folder per release: `masters/` (WAV 24-bit, per-track and full-album), `artwork/cover.png` (3000×3000 sRGB), `lyrics/*.txt|*.lrc|*.ttml`, `release.json` (our schema, mapped field for field onto DDEX ERN 4.x concepts), `credits.txt`, and `checklist.md` (what each chosen distributor will ask, in its order). Fully offline, no accounts.
- **Tier 1 (build): distributor profiles.** Small ZON files per distributor: required fields, artwork and audio rules, whether it carries lyrics, and the upload-page URL. Plus a "copy field" helper so each metadata value is one click to paste. Profiles are community-maintained like Alchemy Storage (D142), with no logos or trademarks in the UI beyond the plain name (D6).
- **Tier 2 (optional): open uploads.** SoundCloud OAuth+PKCE (the user's own account, token in the OS keychain), Faircamp folder, Funkwhale API.
- **Not recommended: partner deal / white-label** (LabelGrid, Revelator). This is only worth revisiting if Jorik ever wants to run "3DAW Distribution" as a business through a company (§5).

## 2. Standards and what the Release page must collect

**Identifiers**
- **ISRC**: one per *recording*, 12 characters: `CC-XXX-YY-NNNNN` (country + registrant prefix, year, designation). Distributors assign one free if you have none; self-releasing artists can also get their own via the International ISRC Agency's online tool. [isrc.ifpi.org](https://isrc.ifpi.org/)
- **UPC/EAN**: one per *release* (product); the distributor assigns one free, or the label buys from GS1.
- **ISWC**: for the *composition* (publishing, PRO registration). Collected, but the artist's PRO or publisher assigns it.
- **DDEX ERN**: the XML message distributors send to stores (release, resources, deals, parties). Free to implement under a DDEX implementation licence; a DPID identifies the sender. 3DAW does **not** send ERN. It uses ERN's concepts so `release.json` maps 1:1 for anyone who does (and a future "export ERN for my label" is easy). [DDEX ERN](https://ddex.net/standards/electronic-release-notification-message-suite/), [licensing](https://kb.ddex.net/general-implementation-guidance/licensing-the-standards/)

**Audio**
- Masters: WAV/FLAC, at least 16-bit/44.1 kHz; deliver 24-bit at the project rate (Apple's high-res programme takes up to 24/192 *(Apple spec page not readable, unconfirmed)*). One stereo master per track is enough for Spotify.
- **Loudness**: Spotify normalises to **−14 LUFS integrated** (ITU-R BS.1770). Keep true peak **≤ −1 dBTP**, or **≤ −2 dBTP** if the master is louder than −14 LUFS. Listener modes are Loud −11, Normal −14, Quiet −19. [Spotify loudness](https://support.spotify.com/artists/article/loudness-normalization/). The Master page shows integrated LUFS, short-term LUFS, LRA and true peak, plus the predicted gain change per platform (Spotify −14; Apple Sound Check about −16 and YouTube about −14 are widely reported but *unconfirmed* here). This fits D79's loudness tool and D174's Main meter.
- No silence padding beyond the song, no clipping. Explicit-content flag per track.

**Artwork**
- Spotify: square, 640–10 000 px, sRGB, 24-bit, JPG/PNG/TIFF, no upscaling, no embedded profile or orientation tags. [Spotify cover art](https://support.spotify.com/artists/article/cover-art-requirements/)
- Apple and most distributors: **3000×3000** is the common minimum *(Apple page not readable; widely published)*. Stores reject text other than the artist and title, URLs, social handles, logos of stores, blurry or pixelated images, and prices.
- The Release page validates the size, aspect, colour space and bit depth, and flags small text.

**Metadata the Release page must collect** (a superset of what distributors ask):

| level | fields |
|---|---|
| Release | title, version (e.g. "Remix"), primary artist(s), featured artist(s), label name (or "self-released"), release type (single/EP/album, derived from track count and length), genre and sub-genre, language of metadata, original release date, release date, pre-order date, (p) line, (c) line, UPC (optional), territories, price tier (optional), cover art |
| Track | title, version, artists (primary/featured/remixer), ISRC (optional), duration (from the render), explicit flag, language of performance, lyrics (plain + synced), preview start time, instrumental flag, composer(s), lyricist(s), producer(s), mix and mastering engineers, publisher(s) and splits (%) — for the artist's own records; distributors only take some |
| Artist | name exactly as on stores, existing Spotify/Apple artist IDs (to avoid mismatches) |
| Rights | own all rights ✓, samples cleared ✓ (3DAW knows which sounds came from Openverse/Freesound and their licences, D33/D34, and can flag non-commercial ones), AI-generated content declaration (distributors increasingly ask) |

## 3. Lyrics

### 3.1 Formats
- **Plain text**: one line per sung line, blank lines between sections, no section labels ("Chorus"), no credits. Every service accepts this.
- **LRC**: `[mm:ss.xx]line` per line, with ID tags such as `[ar:]`, `[ti:]` and `[offset:]`. **Enhanced LRC** adds word timing: `[00:00.00] <00:00.04> When <00:00.16> the …`. De-facto format for players, Musixmatch exports and many lyric sites. [Wikipedia](https://en.wikipedia.org/wiki/LRC_(file_format))
- **TTML** (W3C Timed Text): Apple's delivery format, with iTunes extensions. Line timing sits on `<p>`, and `<span>` carries **beat-by-beat (word) timing** and inset background vocals, as Apple Music Sing needs. Time-sync must match the exact audio version delivered. Apple shows synced lyrics at its editorial discretion. [Apple: TTML for lyrics](https://help.apple.com/itc/videoaudioassetguide/en.lproj/itcd7579a252.html), [Apple: submit lyrics](https://itunespartner.apple.com/music/support/5218-submit-lyrics), [Apple Music Sing](https://itunespartner.apple.com/music/support/5319-submitting-content-apple-music-sing), [Apple lyrics guidelines](https://artists.apple.com/support/676-lyrics-guidelines)

### 3.2 How lyrics reach platforms
- **Spotify**: lyrics are licensed and synced by **Musixmatch** (PetitLyrics in Japan). Verified artists add and sync lyrics free through Musixmatch's artist programme (verification takes a few working days; changes take a few days to show). There is no direct Spotify upload. [Spotify: managing lyrics](https://support.spotify.com/artists/article/managing-your-lyrics-on-spotify/)
- **Musixmatch** pushes to Spotify, Instagram, Apple Music, TIDAL, Amazon/Alexa, Shazam, Facebook, Google and others *(per RouteNote's write-up)*. Its developer API is not usable for us: the free plan reportedly returns only about 30 % of lyric text for non-commercial use, and full or synced lyrics need a paid licence *(unconfirmed; developer.musixmatch.com was not readable)*. 3DAW never *reads* lyrics from Musixmatch; it only helps the artist *submit* their own.
- **Distributor partnerships**: DistroKid (Lyric Blaster, powered by Musixmatch) is the most complete. Notes.fm also partners with Musixmatch. RouteNote does not deliver lyrics.
- **Apple Music**: Apple Music for Artists has a lyrics submission (claim the artist page, then Lyrics, then Add Lyrics). Labels and distributors deliver TTML via Transporter / iTunes Connect.
- **LyricFind**: the other big licensed lyric database (serves YouTube Music and others, per RouteNote's Korean guide). It has an artist submission route *(site not readable, unconfirmed)*. [RouteNote KR guide](https://routenote.com/kr/blog/?p=2004)
- **Genius**: crowd-sourced annotations. Its public API gives song metadata and URLs but, as far as we know, **no lyric text** (licensing) *(docs not readable, unconfirmed)*. It isn't a delivery route to streaming.

**So 3DAW's job is to produce correct, synced lyrics files and walk the artist to the right door.** A good door order: (1) the distributor's own lyric form, if it has one (DistroKid); otherwise (2) Musixmatch for Artists, which covers Spotify and most others; (3) Apple Music for Artists for Apple.

### 3.3 In-app lyrics editor: what it does

Data: a **lyric track** in the project (one per vocal, plus a "lead" flag). Lines hold words; words hold `start`/`end` in **musical time (ticks)**, so lyrics follow tempo edits and warps (R13). Seconds are computed only at export. Sections (verse, chorus) are markers that never print to exports. Stored in the CRDT document like any track (R6). Every edit is undoable (R27).

Editing modes:
1. **Write**: a plain text editor beside the arrangement; each line shows as a block on the lyric lane; drag the block edges to time it.
2. **Tap-sync**: play from a point; Space (or a key) stamps the next line, or the next word in word mode. Hold to stamp the end. Undo a tap with ⌫. Playback can slow to 50/75 % with pitch kept (the existing stretch engine).
3. **Auto-align (offline, on device)**: the vocal track, or the full mix with Demucs vocal separation (bundled, D182), goes through a forced aligner. Word timings land as editable blocks with a confidence colour; low-confidence words are highlighted for tap fixes.
4. **Transcribe (optional)**: if no text exists yet, Whisper (MIT weights) drafts the words for the artist to correct. It is marked as a draft, never auto-submitted.
5. **Checks**: no section labels or credits in the text; line length; repeated-chorus consistency; explicit words → suggest the explicit flag; timing must cover the actual rendered master (the Apple rule: sync matches the delivered audio).
6. **Export**: plain `.txt`, `.lrc` (line), enhanced `.lrc` (word), Apple TTML (line + span word timing, background vocals as a second lead flag), and SRT/VTT for lyric videos. Also a **lyric-video preview**: karaoke-style highlight in the Lyrics page, usable as a social clip later.

### 3.4 Aligner and model choice (AGPL-compatible, bundled per D182)

| tool | licence | singing? | role |
|---|---|---|---|
| **Qwen3-ForcedAligner-0.6B** | **Apache-2.0** (weights and code, per the Qwen tech report and Alibaba's blog) | Multilingual, word timestamps; ONNX, GGUF and CoreML ports exist | **First choice** for auto-align. 0.6 B parameters is small enough to bundle (D182). [tech report](https://arxiv.org/abs/2601.21337), [Alibaba blog](https://www.alibabacloud.com/blog/qwen3-asr-%26-qwen3-forcedaligner-is-now-open-sourced-robust-streaming-and-multilingual_602843), [HF](https://huggingface.co/Qwen/Qwen3-ForcedAligner-0.6B-hf) |
| wav2vec2 CTC + CTC-segmentation (the WhisperX recipe) | WhisperX code BSD-2; per-language wav2vec2 checkpoint licences vary — check each one | Works on separated vocals | Fallback / per-language. [WhisperX](https://github.com/m-bain/whisperX) |
| **SOFA** (Singing-Oriented Forced Aligner) | MIT code; pretrained models are shared in discussions (licence unclear) | **Built for singing** | Evaluate; only ship models with clear licences. [SOFA](https://github.com/qiuqiao/SOFA) |
| OpenAI Whisper / whisper.cpp | MIT (code and weights) | Transcription draft | The "Transcribe" step. [whisper](https://github.com/openai/whisper), [whisper.cpp](https://github.com/ggml-org/whisper.cpp) |
| Montreal Forced Aligner | MIT (Kaldi; model licences unconfirmed) | Speech-trained | Not first choice (conda/Kaldi stack, heavy). [MFA](https://github.com/MontrealCorpusTools/Montreal-Forced-Aligner) |
| Gentle | MIT (Kaldi) | Speech | No. [Gentle](https://github.com/lowerquality/gentle) |
| aeneas | **AGPL-3.0** (same as ours) | README says it is "not suitable for song captioning" | No. [aeneas](https://github.com/readbeyond/aeneas) |
| torchaudio MMS_FA | Licence not stated on the pipeline page; MMS weights are widely reported as CC-BY-NC | — | Avoid until the licence is verified (non-commercial would conflict with an AGPL app others may sell) |

Pipeline: `vocal stem (Demucs) → resample 16 kHz → aligner(text, audio) → word spans → snap to transients ±30 ms → ticks`. The engine runs it off the audio thread like the other bundled models (D182, R21). Expect a few seconds per song on Apple silicon *(to measure in the prototype)*.

## 4. Pages: Resolve's model and a 3DAW page set

### 4.1 How Resolve does it
- DaVinci Resolve 21 is "divided into pages": **Media, Photo (new in 21), Cut, Edit, Fusion, Color, Fairlight, Deliver**. "A single click" switches between tasks. [Blackmagic](https://www.blackmagicdesign.com/products/davinciresolve)
- A page bar sits at the bottom. Each page is a **fixed, task-shaped full-window layout** over the **same project and timeline**, so you never export between stages. Shift+1…8 jump straight to a page *(from memory; keyboard page not read)*.
- **Deliver** is the last page: a render queue, render presets, and quick export / upload to YouTube, Vimeo and X from any page. That is the analogue of our Release page, but note that Resolve uploads only to platforms with open OAuth APIs. Music distributors have none (§1).
- What makes it work: (1) one data model, many views; (2) each page hides everything irrelevant; (3) the order of the page bar *is* the workflow, left to right; (4) every page is still customisable within itself.

### 4.2 Fit with 3DAW's decisions
- D27: Blender areas with workspace tabs. Resolve pages ≈ Blender workspaces with a fixed order and a bigger, task-specific identity.
- D60/D64/D70: the Arrange + Session, Patterns + Playlist and Edit + Mix presets (`design/presets/*.zon`).
- D122: the default is the faithful Live setup; other workspaces live in one menu and the ⇧Space palette.
- D160: Production, Mixing, Mastering, Sound design (Alchemy), Recording/tracking and Editing/arranging presets, combinable and savable.
- D168: the Render dialog after Live's Export; D174: the Main meter; D79: loudness tools; D184: clip FX everywhere.

**Proposal: a "Pages" mode is D160's presets placed in pipeline order on an optional page bar.** Each page is an ordinary `3daw.workspace/1` ZON preset with a new `.page = .{ .order = n, .icon = … }` field. No new layout engine is needed. With the page bar off (the default, honouring D122), pages are just more entries in the workspace menu and palette. With it on, a slim bar at the bottom shows them left to right, and ⇧1…⇧7 jump between them (check against existing bindings).

### 4.3 Proposed page set

| page | base preset / editors | what's special |
|---|---|---|
| **Sketch** | Session-focused (`arrange-session.zon` with the session view main), browser, step sequencer / patterns, quick record | Capture ideas fast; 3MAGIC / Alien Studio one click away for sound design |
| **Arrange** | `arrange-session.zon` (the D122 default, unchanged) | Where most time goes. The default page |
| **Sound** | `alien-studio.zon` / `3magic.zon` (D65, D107) | Sound design and Specimen; animation allowed (D65) |
| **Mix** | `edit-mix.zon` with the main area swapped to the mixer, D155 width, sends, clip FX (D184) | D160 "Mixing" |
| **Master** | New: Main chain (EQ, comp, limiter, Matchering reference per D183), loudness panel (LUFS I/S/M, LRA, dBTP, per-platform gain prediction), album sequencer (track order, gaps, fades) | D160 "Mastering"; renders the masters the Release page uses |
| **Lyrics** | New: arrangement (vocal lanes + lyric lane) above a lyric text editor and a large karaoke preview | §3.3 |
| **Release** | New: release form, artwork, checks, export Kit, distributor hand-off | §1.3, §2 |

Wireframes (proportions only; drawn in the D76 Console look like the rest):

```
LYRICS ─────────────────────────────────────────────────────────────────────────
┌ control bar (transport · tempo · [Tap] [Align] [Transcribe] · word|line mode) ┐
├──────────────────────────────────────────────────────────────────────────────┤
│ ruler  | 1        | 5        | 9 Chorus  | 13                                │
│ Vocal  ▓▓▓▓▓▓░░▓▓▓▓▓▓▓▓░░░░▓▓▓▓▓▓▓▓▓▓▓▓▓▓▓░▓▓▓▓▓▓ (waveform, separated stem) │
│ Lyrics [When the][night][falls] [over the][city]   [I ][hear ][you ]…        │
│        ^ word blocks, drag edges · colour = aligner confidence               │
├────────────────────────────────────┬─────────────────────────────────────────┤
│ TEXT (edit freely)                 │ PREVIEW (karaoke, as Spotify/Apple show)│
│ [Verse 1]  ← marker, not exported  │                                         │
│ When the night falls over the city │      When the night falls               │
│ I hear you …                       │      over the city                      │
│ ! line 7: section label in text    │   ▸  I hear you calling                 │
├────────────────────────────────────┴─────────────────────────────────────────┤
│ Export: [.txt] [.lrc] [.lrc words] [TTML] [SRT]   Send: Musixmatch ↗ Apple ↗ │
└──────────────────────────────────────────────────────────────────────────────┘

RELEASE ────────────────────────────────────────────────────────────────────────
┌ Release: "Untitled EP" ▾   Distributor profile: [RouteNote ▾]   Status: 3 ✗  ┐
├───────────────┬─────────────────────────────────────┬────────────────────────┤
│ ARTWORK       │ TRACKS (order = Master page order)  │ CHECKS                  │
│ ┌──────────┐  │ 1 Intro      2:11 ISRC auto ✓ E ✗   │ ✓ masters −14.2 LUFS    │
│ │  3000²   │  │ 2 Night      3:48 ISRC auto ✓ E ✓   │ ✗ track 2 −0.3 dBTP     │
│ │  sRGB ✓  │  │ 3 City       4:02 lyrics ✓ synced ✓ │ ✗ cover has a URL?      │
│ └──────────┘  │                                     │ ✓ samples: all CC0/CC-BY│
│ drop/replace  │ RELEASE  title · artist · genre ·   │ ✗ composer missing (3)  │
│               │ date · (p)/(c) · label · UPC        │                         │
├───────────────┴─────────────────────────────────────┴────────────────────────┤
│ [Export Release Kit…]  [Open RouteNote upload ↗]  [Copy field ▸]  SoundCloud │
└──────────────────────────────────────────────────────────────────────────────┘

PAGE BAR (optional, bottom; off by default per D122)
   Sketch   Arrange   Sound   Mix   Master   Lyrics   Release
```

Rules: a page never owns data, it only shows it (the same project and the same undo tree). Leaving the Release page keeps the release data in the project (`release.json` inside the project bundle). A project can hold several releases (single first, then the EP).

## 5. Business and legal

- **AGPL allows charging and fees.** Nothing in AGPL-3.0 stops 3DAW from earning affiliate fees or selling services. The licence covers the code, not business arrangements. Anyone may fork and strip the links out, so affiliate income is fragile by design.
- **Partner and affiliate programmes found:** DistroKid (affiliate via Impact, creators via creator.co, $10 member referrals), Ditto (affiliates, refer-a-friend), LANDR (referral). Others are unconfirmed. An affiliate link means accepting that programme's terms (disclosure rules, no misleading claims) and receiving payments, which needs a payee entity and tax reporting.
- **Neutrality matters more than the fee.** If 3DAW ranks or preselects a distributor that pays it, it stops being a neutral tool. Recommendation: show the distributor list ordered by the artist's own needs (free tier, keeps releases up without fees, lyrics support), not by commission. Disclose any affiliate link in the UI, or don't use any.
- **Handling payouts is a different world.** Collecting royalties and paying artists makes you a money intermediary. In the EU that is payment-services regulation (PSD2/PSD3 licence or an agent of a licensed provider); in the US, state money-transmitter rules. You also take on KYC/AML checks, tax forms and reporting (W-9/W-8BEN, 1099s, DAC7 in the EU), withholding, royalty statements, chargebacks and fraud (artificial streaming), and takedown and rights disputes. B2B distribution partners (LabelGrid, Revelator) push most of that onto *you* as the label of record. *This is a general summary, not legal advice.*
- **Recommended default (agrees with the brief): never touch money.** 3DAW prepares files and opens doors; the artist contracts with the distributor directly; no account, token or payout passes through 3DAW or Jorik's VPS (D97's relay is for bug reports only). Opt-in SoundCloud/Funkwhale tokens stay on the user's machine.

## 6. Top 5 next steps (effort for one focused thread)

| # | step | effort |
|---|---|---|
| 1 | **Lyric track + Lyrics page v1**: data model in ticks, text editor, lyric lane blocks, tap-sync, LRC/enhanced-LRC/TTML/txt export, golden tests on export | 4–6 days |
| 2 | **Auto-align prototype**: Demucs vocal → Qwen3-ForcedAligner-0.6B (ONNX or GGUF from Zig) on 3 test songs; measure word error and timing error against hand-tapped truth; confirm the licence on the official model card | 3–4 days (experiment, `experiments/R31-align/`) |
| 3 | **Master page loudness panel**: BS.1770 integrated/short-term LUFS, LRA, true peak (4× oversampling), per-platform gain prediction; album sequencer | 3–5 days (shares D79/D174 work) |
| 4 | **Release page + Release Kit export**: `release.json` schema (ERN-shaped), artwork validator, checks list, Kit folder writer, 5 distributor profiles (RouteNote, DistroKid, CD Baby, TuneCore, iMusician), "open upload page" and copy-field helper | 5–7 days |
| 5 | **Pages mode**: `.page` field in workspace ZON, optional bottom page bar, ⇧-number jumps, presets for Sketch/Master/Lyrics/Release; MCP ids for every page (D13) | 2–3 days |

Later (not top 5): SoundCloud OAuth upload; Faircamp folder export; lyric-video render; Whisper transcription draft; a DDEX ERN XML export for labels.

## 7. Questions for Jorik

1. **Money:** confirm "3DAW never touches money and never runs a distribution business". White-label (LabelGrid/Revelator) stays off the table unless you start a company for it.
2. **Affiliate links:** none at all (neutral), or disclosed affiliate links (for example DistroKid) to fund the project?
3. **Default distributor suggestion:** list them neutrally, or recommend RouteNote (free tier, fits D66 "free for people who can't pay") first?
4. **Pages:** is an optional Resolve-style page bar (off by default, D122) right, or should the page bar *replace* the workspace menu when on? Are the seven pages (Sketch, Arrange, Sound, Mix, Master, Lyrics, Release) the right cut — e.g. should Recording/tracking (D160) be its own page?
5. **Lyrics models:** bundle Qwen3-ForcedAligner (about 0.6 B parameters, several hundred MB) in the main download per D182, or ship it in a "vocal tools" model pack?
6. **Open routes:** build the SoundCloud OAuth upload (needs a registered 3DAW app with SoundCloud, i.e. a developer account in your name), and/or Faircamp/Funkwhale export?
7. **Lyric hand-off:** should 3DAW only export files and open Musixmatch / Apple Music for Artists, or also prepare a guided checklist per destination (no automation, no accounts)?
