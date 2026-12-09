# 3DAW — Decision log (binding)

Settled in the grill session of 2026-12-05. Never edit a past decision; supersede it with a new
numbered one ("D30 replaces D7, because …"). Small calls made while working go under **Assumed**.

## Product & legal

D1  The product is **3DAW**, an open-source, full-featured DAW.   — Jorik, 2026-12-05, "3daw, its opensource"
D2  No decompiling or reverse engineering of Ableton Live (EULA + copyright). We learn from it clean-room: observed behaviour, manuals, videos, and `.als` (gzipped XML) for interop. Spec first, our own code after.   — Jorik, 2026-12-05 (accepted the clean-room boundary)
D3  We fork **Audacity** to jumpstart the prototype in areas not yet written in Zig, then replace its modules with Zig one by one.   — Jorik, 2026-12-05, "fork audacity base and then use that to jumpstart our prototype in areas not yet compiled and written in zig"
D4  License: **AGPL-3.0-or-later**. Follows from D3 (Audacity GPL) + D6 (JUCE 8 free tier is AGPL-3). Covers any relay/tunnel server we run.   — consequence of D3/D6, flagged to Jorik 2026-12-05
D5  Repo: private GitHub `JorikChase/3daw`, local `~/Desktop/code/3DAW`. Goes public when Jorik says.   — Jorik, 2026-12-05
D6  Look-alikes match *feature sets*, never copied art, layouts-as-trade-dress or trademarks: "FabFilter-class EQ", "hard-tune pitch correction", not "FabFilter"/"Auto-Tune"/"ShaperBox"/"Gross Beat" clones.   — flagged 2026-12-05, not contested

## Architecture

D7  Audio engine in **Zig** (I/O, graph, DSP, export).   — Jorik, 2026-12-05
D8  **JUCE is used for plugin hosting only**, behind the Zig engine via a C ABI shim. No JUCE UI.   — Jorik, 2026-12-05
D9  UI is written **once**: Zig owns the native window (transparency, framebuffer access), renders with **WebGPU** (Dawn or wgpu-native — research picks), own widget tree that MCP can read and drive.   — Jorik, 2026-12-05
D10 Base layout and styling match Ableton Live at the start (panel/module views); piano roll, animations, automation and envelopes are where we go beyond it. Over time the UI streamlines into a general tool for any sound-like media.   — Jorik, 2026-12-05
D11 Plugin formats hosted: **VST3, AU, CLAP**, plus our own **native 3DAW plugin format** (Zig, MCP access built in). No VST2, no LV2 for now.   — Jorik, 2026-12-05
D12 FX chains are **racks with a node view**: Ableton-style racks/parallel chains by default, one click flips the same rack into a node graph (routing, modulation). One data model, two views.   — Jorik, 2026-12-05
D13 **MCP server built into every 3DAW instance**, localhost by default, token required for remote. Exposes project model, engine, the full UI tree, input injection and screenshots — this is the modding SDK surface and the automated UI/UX/workflow test harness.   — Jorik, 2026-12-05

## Collaboration

D14 Multiplayer is **live co-editing** (Figma-style): everyone edits at once, changes merge via a CRDT, presence cursors; audio/media files sync P2P in the background.   — Jorik, 2026-12-05
D15 Transport is **iroh / QUIC** bundled in the install: direct peer connections, NAT hole-punching, relay fallback, join by sharing a ticket/link. No setup, no port forwarding.   — Jorik, 2026-12-05

## Built-in tools

D16 Built-in FX suite v1: delay; EQ with a FabFilter-class feature set + built-in spectrogram; compressor with sidechain; pitch correction; shaper (volume/pan/filter/time); sound-goodizer.   — Jorik, 2026-12-05 (initial brief)
D17 Shapers (ShaperBox-/Gross Beat-class) exist **both** as timeline lanes on clips/tracks (tempo-synced, drawn like automation) **and** as a rack device — same engine.   — Jorik, 2026-12-05
D18 Pitch correction: start on **pYIN detection + Rubber Band** (GPL-compatible), ship it, then replace with our own Zig DSP tuned for the classic hard-tune sound.   — Jorik, 2026-12-05
D19 Sound-goodizer = a **one-knob macro rack preset** built from our own devices (multiband comp + saturation + limiter); users can open it up.   — Jorik, 2026-12-05
D20 Export: every format Ableton Live 12 exports (audio formats, stems, MIDI) plus `.als` project read/write where feasible.   — Jorik, 2026-12-05, "export in any ableton possible formats"

## Process

D21 **Milestone 1** proves the core loop: Zig engine, arrangement timeline, record + play audio clips, one built-in FX device, MCP control of all of it.   — Jorik, 2026-12-05
D22 Spec is formed from **research and experiment threads** (see `RESEARCH.md`); every feature gets an experiment and a test before it is called done.   — Jorik, 2026-12-05, "research and experiments threads outputs form the spec as well"
D23 Docs: spec + decisions as Markdown in this repo; design palette is a live HTML page generated from `design/tokens.json`, the same token file the app will load.   — Jorik, 2026-12-05
D24 UX is inferred from research on design and transitions in audio apps; findings become motion/interaction tokens and spec rules.   — Jorik, 2026-12-05

## Later rounds

D25 Refines D2 and replaces A2. "rea" in the brief meant reverse engineering in general. Rule: **no decompiling, disassembling or debugger-tracing of proprietary binaries** (Ableton, plugins, anything), and no Ghidra/IDA/radare2 MCP in this project. **Black-box study is allowed and encouraged:** render audio through Live or a plugin and analyse the output (curves, latency, envelope shapes, filter responses), screen-record UI and measure timings, and read data files we create ourselves (`.als`, `.adg`, `.alc` are gzipped XML) for interoperability.   — Jorik, 2026-12-05, "i meant reverse engineer anything sadly"

## Design (grill round, 2026-12-05)

D26 Visual direction: **flat, dense panels** wherever you work; OS transparency/vibrancy only on overlays (⌘K palette, menus, browser drawer).   — Jorik, 2026-12-05
D27 Layout follows **Blender's area model**: split/join any area, each area picks its editor (arrange, session, mixer, piano roll, rack/node view, spectrogram, sounds …), workspace tabs on top, per-area zoom. The **default workspace reproduces Live's layout**. Replaces "fixed zones" thinking in D10 for layout mechanics; D10's Ableton look stays.   — Jorik, 2026-12-05, "both customizable maybe like blender"
D28 Audio clips: **rainbow (frequency-coloured) waveforms by default**; users can pick custom gradient ramps, presets, or a solid colour (clip colour).   — Jorik, 2026-12-05, "default rainbow but custom ramp and presets and solid colors"
D29 Themes: ship Studio Dark + Studio Light; **every colour is a token users and mods can edit live** (theme files, also over MCP); accent colour user-pickable.   — Jorik, 2026-12-05
D30 Piano roll goes beyond Live with: **semi-transparent notes from other tracks/channels overlaid** (FL-style ghosts), **per-note expression lanes** (velocity, bend, slide, pan, timbre; MPE), **scale lock + chord tools**.   — Jorik, 2026-12-05
D31 Automation & envelopes: **per-segment curve shapes** (bend, S, step, hold), shape stamps from the shaper engine (D17), LFO/envelope modulators drawable over automation; clip and track automation shown together, clearly layered.   — Jorik, 2026-12-05
D32 Navigation: **⌘K command palette** finds every action, device, preset, track **and sound**; the browser panel stays for browsing. Every palette action is also an MCP tool (D13).   — Jorik, 2026-12-05, "we integrate into command k"
D33 **Native royalty-free sound libraries** (Freesound, Pixabay if an audio API allows, others found in research) searchable inside ⌘K, the browser and over MCP, with preview and drag-to-timeline.   — Jorik, 2026-12-05
D34 Sample licences: every downloaded sound keeps its **licence and author**; export writes a **credits file** and warns before exporting with non-commercial or attribution-required sounds.   — Jorik, 2026-12-05
D35 Type & scale: **11 px Inter** default, global UI zoom 75–200 %, plus per-area zoom (D27).   — Jorik, 2026-12-05
D36 Motion: **almost none.** Everyday UI is instant (duration 0). Any animation needs its own numbered decision. Overrides R9 motion proposals that animate everyday UI.   — Jorik, 2026-12-05, "Almost none"

## Research round (R1–R10 results, 2026-12-05)

D37 Rust is allowed for **one collaboration library** (`libcollab`: CRDT + iroh + blob sync) behind a C ABI called from Zig. Everything else stays Zig. Extends D7.   — Jorik, 2026-12-05 (R6)
D38 The project CRDT is **Loro** (MIT). Extends D14.   — Jorik, 2026-12-05 (R6: 4–6 µs remote apply vs 130–180 µs)
D39 D3 is satisfied by **vendoring a whitelisted subset of Audacity 4.0.2's libraries** plus its codec dependencies, called from Zig. No fork of the Audacity app, UI or project model. Refines D3.   — Jorik, 2026-12-05 (R2)
D40 WebGPU via **Dawn** (pinned prebuilt). Code stays on standard `webgpu.h`; CI also builds wgpu-native as fallback. Settles D9's open pick.   — Jorik, 2026-12-05 (R4)
D41 Native 3DAW plugin format = **CLAP + `com.3daw.*` extensions** (MCP tools, widget-tree UI, CRDT state). The plugin **SDK is MIT** so closed-source developers can target it. Refines D11.   — Jorik, 2026-12-05 (R5)
D42 Licence wording: source files are AGPL-3.0-or-later; binaries that link JUCE are AGPL-3.0 (JUCE 9 is AGPL-3.0-only). D8/D4 now refer to JUCE 9. Refines D4.   — consequence of R5, 2026-12-05
D43 MCP on localhost stays **open, no token** (Host/Origin checks stay, so browser pages cannot drive it). Remote MCP runs **only over the iroh peer link** with a scoped token; 3DAW never listens on a LAN interface. Confirms and extends D13.   — Jorik, 2026-12-05 (R8)
D44 D10 means: **Live's topology and workflows, with an Ableton-feel token set** (flat, dense, grey), but our own colours, icons, shapes and type. Confirms D6.   — Jorik, 2026-12-05 (R1; asked for a close match first, chose this after the D6 pushback)
D45 Milestone 1's built-in device is the **EQ in zero-latency mode**. Settles D21.   — Jorik, 2026-12-05 (R7)
D46 Plugins run **in-process by default**; a plugin that crashes is moved to its own process automatically; per-plugin opt-in sandbox.   — Jorik, 2026-12-05 (R5)
D47 **Video export goes through Blender**, driven over its Python API as an add-on/separate process; 3DAW sends audio + timeline. No FFmpeg inside 3DAW. Refines D20.   — Jorik, 2026-12-05, "that is gonna use blender through api like an addon"
D48 **MIDI (and possibly other show-control) output for lasers/lights** is in scope. Protocol (MIDI, DMX/Art-Net, ILDA …) is open for research.   — Jorik, 2026-12-05, "midi for lasers as well"

## Later rounds (2)

D49 **Clip view modes**, on the same timeline: *Clip colour* (mono waveform), *Rainbow* (each slice coloured by spectral centroid through the active ramp, D28 default), *3-band* (low/mid/high energies drawn as stacked coloured layers), *Spectrogram* (log-frequency heat map inside the clip). One mode is set for the whole timeline (key cycles it); any clip or track can override it. Spectral data is computed once at import (FFT in Zig) and stored with the waveform summaries, so drawing stays as cheap as plain waveforms.   — Jorik, 2026-12-05, "different view modes on the same timeline or individual clips"

D50 **⌘K works like macOS Spotlight.** It opens as one full search over everything local: actions, devices, plugins, tracks, clips and your local samples. **Online sound libraries are never mixed into that default list.** Scope chips (All · Actions · Devices & Plugins · Tracks · Samples · Online sounds) are hidden at first and appear when the mouse moves over the palette or it is clicked. They can also be reached by shortcut: ⌘1–⌘6, or a typed prefix (`>` actions, `@` tracks, `#` devices/plugins, `s:` local samples, `o:` online sounds). Choosing a scope filters to that part only; Esc or ⌘0 returns to All. Refines D32/D33.   — Jorik, 2026-12-06, "full search until user moves the mouse or clicks or writes some shortcut to filter … so we dont mix the sound db search and full search results"

D51 **Every plugin parameter is a first-class target**, addressed as `device/param`. Automation, modulators, shaper curves, macros, MCP and collaborators all address it the same way, and changes made in a plugin's own editor are captured (touch/latch recording).   — Jorik, 2026-12-06, "plugin panels completely exposed to our backend … lfo and keyframing … as native as possible"
D52 **Modulation = modulators on top of automation** (Bitwig-style): LFOs, envelopes and shapers add a non-destructive offset to a parameter's automated value; drag a modulator onto any knob. Sample-accurate where the format allows (CLAP natively; VST3/AU via timed parameter events in the shim).   — Jorik, 2026-12-06
D53 **3DAW panels are ZON files** (Zig Object Notation): widgets bound to parameter addresses, sections, sizes; read once into typed Zig structs, hot-reloaded, resizable and themed by tokens; written by users, mods or Claude over MCP; also the UI format for native 3DAW plugins (D41). New widget types are Zig code.   — Jorik, 2026-12-06 (chose ZON over KDL and a custom DSL)
D54 **Native plugin editors dock or float**: docked inside a 3DAW area when the plugin runs in-process, a floating window when sandboxed (macOS cannot embed views across processes).   — Jorik, 2026-12-06

D55 **No Clay dependency: we write our own layout kit in Zig** (`src/ui/layout`), taking what R12 showed Clay does well — two-pass sizing (fit bottom-up, grow/percent top-down), padding/gap/alignment, row/column direction, floating elements anchored to a parent, clipped scroll areas with our own offset (no momentum, D36), text measured through our glyph atlas, a per-frame arena. Required explicit ids that are also the MCP tree ids. Used for ZON plugin panels (D53), device panels, ⌘K and dialogs; the arrangement, ruler and lanes keep their hand layout. Clay (zlib) may be studied and credited.   — Jorik, 2026-12-06, "lets not adopt it … take whatever it does nicely and rewrite it ourselves"
D56 **A full, production-grade autotune is its own focus track** (when we get to it): first research state-of-the-art pitch-correction techniques for rich, production-quality correction, then build it extendable so others can develop it further. M5 Tune (pYIN + PSOLA) is the v1 base. Refines D18.   — Jorik, 2026-12-07, "a strong fully advancable autotune ... extendable so people can develop this sophisticated tool"
D57 **The UX is reactive**: every clickable or draggable element shows hover, pressed and keyboard-focus states and the matching cursor; states switch instantly (D36).   — Jorik, 2026-12-07, "the buttons should be more interactive/hoverable and active ... we must make the ux reactive"
D58 **Base aesthetic: data + neon + brutal, sci-fi panels.** The default UI is as minimal and brutal as possible (raw data, hard edges, neon accents on a dark base), panels read like sci-fi instrument panels. Shapes the tool identity research (R14).   — Jorik, 2026-12-07, "something data with neon and brutal elements and scifi panels"
D59 **Deep theming beyond colour**: every panel and tool can be re-skinned in shape and colour (corner shapes, outlines, materials, per-tool palettes, bundle-like families) up to extreme themes (reference: 3die.fr), through a theme workflow, so the whole DAW can look like an alien workdesk on a spaceship. Extends D29 (tokens) to geometry and per-panel styles.   — Jorik, 2026-12-07, "customize all our panels into crazy 3die.fr theme with different shapes and colors for everything"
D60 **Workspace presets modelled on Ableton Live 12, FL Studio and Pro Tools layouts** (area topology, panel types and workflow), on D27's area model. For base testing and engineering the Live-style layout is matched as closely as possible. D6 still holds: topology and workflow only, never their artwork, trade dress or trademarks in the UI.   — Jorik, 2026-12-07, "for the base testing and engineering we should use the ableton and try to match the layout as closely as possible"
D61 **The native EQ and reverb are the flagship native tools and aim to work, look and feel the best in the game**: modelled closely on FabFilter Pro-Q 3 and Pro-R 2 and on Kirchhoff-EQ's principles, **including a close visual match**. Replaces D6 for these two tools (pushback on D6 given and declined): 3DAW is for Jorik and his collaborator to make music together. Revisit before any public release.   — Jorik, 2026-12-07, "i use kirchoff eq and he uses fabfilter and we like both the principles so we should just build it to work look and feel the best in the game"
D62 **Shaper tools as native modules, ShaperBox-style**: each tool (time, pitch, liquid, bitcrush, and the others it has) that we do not already have in our inventory becomes a module on our shape engine; every module plugs into the timeline (track lanes) and into individual clips, with the **rack device as the default** place. Extends D10/D16/D17.   — Jorik, 2026-12-07, "shaperbox each tool: time pitch liquid bitcrush and the other tools, only the ones we dont already have in inventory, they should be pluggable into our timeline and individual clips as well but rack as default"
D63 **The shaper is node-based**: every ShaperBox-class tool is remade as a node (reusing our DSP where it exists), with all its curves, preset curves and preset categories. Curves are nodes too and can be **driven from the timeline** (track/clip lanes and automation as inputs). Any mode/module can take a curve plugged in, and curves and keyframes stay **easy to edit** in place. As powerful, minimal and performant as possible. Builds on D12 (node view) and refines D62 (all tools become nodes, rack device stays the default entry point).   — Jorik, 2026-12-07, "we can make it node based for shaperbox remake all the tools and all the curves and preset curves and categories which can be added as input driven from the timeline"
D64 **Themes and workspaces ship as a set**: a layout + design palette for each of Ableton Live 12, FL Studio and Pro Tools (D60), and three 3DAW themes — **3DAW Default**, **3DAW 3die** (experimental, R17) and **3DAW Minimal** (D58) — plus documented layout possibilities on the area model (D27).   — Jorik, 2026-12-07, "we need to make a layout and design palette for each of these programs and 3daw default 3daw 3die and 3daw minimal theme plus layout posibilitties"
D65 **Alien Studio workspace**: a sound-design workspace for Synplant-style and other synthesizers and for autotune, fully colourful, bouncy and multi-dimensional. **Animation is allowed inside this workspace** (exception to D36; the rest of 3DAW stays instant).   — Jorik, 2026-12-07, "there will also be the alien studio which will be synplant and other types of synthesizers and autotune focused workspace as well it will be fully colorful bouncy multi dimensional"
D66 **Mission: one open DAW that speaks every DAW.** 3DAW reproduces the document model ("DOM") and layout architecture of each major DAW closely enough to ingest its formats and collaborate on those projects, ending the "can't share the project" problem; a Pro Tools-level DAW that is free for people who cannot pay, handles any DAW use, and is customisable, forkable and open source — a base people can turn into their own dream DAW. Zig for a clean, extensible, fast architecture that compiles everywhere. Format work stays clean-room (D2, D25): documented and observable file structure only, no decompiling.   — Jorik, 2026-12-07, "we should be able to build any of these programs exact dom and layout architectures ... a pro-tools level program that is free for people who dont have money but need a daw ... customizable and forkable and opensource base"
D67 **Powerful tool UIs live in full editor areas**: EQ, compressor, limiter, multiband, reverb, Tune and the shaper each open as their own resizable editor area (like the piano roll), with a compact summary in the device rack. Sets R15/R16 scope.   — Jorik, 2026-12-07 (design round)
D68 **Panels can float and detach** to another window or monitor: floating and detached areas are first-class kinds on the D27 area model; the FL- and Pro Tools-style presets use them.   — Jorik, 2026-12-07 (design round)
D69 **Track/clip model grows by linked clips + playlists**: shared/linked clips now (FL patterns import as linked clips), and one playlist model per track that also shows Live's take lanes and Pro Tools playlists; FL's channel/insert split only later if needed.   — Jorik, 2026-12-07 (design round)
D70 **Workspace presets use neutral names in the UI**: "Arrange + Session", "Patterns + Playlist", "Edit + Mix"; "Live-style" etc. appear only in docs. Settles the naming question in D60.   — Jorik, 2026-12-07 (design round)
D71 **Exchange order: .als write-back first** (patch-mode writer keeping Live's tree, R18), then FL import (.flp, R19), then Pro Tools AAF (R20). **Our native devices also ship as VST3/AU** (via a CLAP wrapper) so projects handed back to Live/FL keep them editable and sounding the same.   — Jorik, 2026-12-07 (design round)
D72 **Tune's algorithm is chosen after a large research pass** on neural and state-of-the-art pitch algorithms and their efficiency (including the predictive/estimation algorithms used in the new Freenet's routing), building the researched variants as experiments; the tool design is then decided in a discussion with Jorik. Refines D56; until then Tune stays classical DSP.   — Jorik, 2026-12-07, "we should try to build the researched and sota variants and then design the tool with a discussion for us"
D73 **The 3die theme may ship real 3die assets** (tri-chevron mark, fonts, 3D scenes) from Jorik's own label; their licence is chosen separately from the AGPL code.   — Jorik, 2026-12-07 (design round)
D74 **Live's shipped theme files may be read** (data, like .als) to measure the Live-style preset's colours; **a session may open a 3DAW-written set in Jorik's Live once**, with computer-use access approved by him at that time, to verify the .als writer.   — Jorik, 2026-12-07 (design round)
D75 **Session view comes after** built-in device mapping, clip fades, take lanes and automation (ranked by use in Jorik's sets, R18).   — Jorik, 2026-12-07 (design round)
D76 **Console is the 3DAW default look** (R14 rev 3, look C: framed instrument modules, chamfered frames, a neon per tool, LED-cell data, 7-segment readouts, glowing dials). Terminal and Field ship as built-in themes, and every other preset from D64/D65 (Minimal, 3die, the Arrange + Session / Patterns + Playlist / Edit + Mix workspaces, Alien Studio) is built, each in its own thread. Settles D58's base take.   — Jorik, 2026-12-07, "console but all the other aforementioned presets as well in their own threads"
D77 **For now the Ableton-like look stays the default, with a one-click toggle to Console.** The Live-style look uses R18's measured Live 12 palette ladder (D74); Console (D76) is built fully and selectable at any time (toggle in the top bar, ⌘K, MCP). Refines D76 on which look starts by default.   — Jorik, 2026-12-07, "but maybe for now the ableton like look as default with a toggle"
D78 **Alien Studio look = Frutiger Aero × alien terminal spaceship**: a full layout and customisation set for the D65 Alien Studio (Synplant-style and other synths, autotune) that fuses Frutiger Aero (glossy glass, bubbles, sky/water/nature, aqua-green-blue optimism) with the alien terminal/spaceship workdesk concept (D59); animation allowed there (D65).   — Jorik, 2026-12-07, "launch a fruitiger aero full layout and customizations with the concept i wrote about the alien terminal spaceship look for synplant and other synths work"
D79 The 3die look (R17) is built as a full theme: every panel gets a 3die version, plus extra analysis tools (vectorscopes/goniometer, phase correlation, spectrogram, loudness, stereo field); they must feel as native as the default.   — Jorik, 2026-12-08
D80 The command palette opens with Shift+Space (⌘K stays as an alias).   — Jorik, 2026-12-08, "could we change it to shift + space?"
D81 Right-click on any empty (inactive) part of a panel opens a context menu with a "Customize" sub-level; it stays uncluttered. A radial menu replacing the list is explored in its own thread, with Jorik to pick.   — Jorik, 2026-12-08
D82 Tune = R21 architecture B: two detectors by mode. Live/Track uses calibrated pYIN; Mix (recorded tracks) uses SwiftF0 in Zig; the graph path uses full SwiftF0 + Segmenter. TD-PSOLA stays the shifter.   — Jorik, 2026-12-08, "B: two detectors"
D83 Tune live latency target under 15 ms; Tune is used mostly for mixing, not live tracking.   — Jorik, 2026-12-08, "under 15 but we dont use it much for live as much as mixing and such"
D84 Recorded tracks default to Mix quality (65–180 ms compensated latency); armed or monitored tracks switch to the fast detector automatically.   — Jorik, 2026-12-08
D85 In noise, Tune prefers leaving uncertain frames (breaths) dry over tuning them.   — Jorik, 2026-12-08
D86 MIT-licensed weights are enough to ship (SwiftF0), with the training-data caveat noted in credits.   — Jorik, 2026-12-08
D87 Tune learns per-singer voicing calibration, stored in the project and shared in collab.   — Jorik, 2026-12-08
D88 Our own neural detector (R21 path C) comes later, after B ships and is in use.   — Jorik, 2026-12-08
D89 Panel right-click menus (D81) default to the radial style; the list stays as a setting.   — Jorik, 2026-12-08, "Radial"
D90 The repo goes public now with the D61 visuals as they are (D61 revisited and kept).   — Jorik, 2026-12-08, "kirchoff eq is completely the same and its even paid and nobody is doing anything"
D91 Linux (and later Windows) render through wgpu-native v29.0.1.1 (same webgpu.h API, MIT/Apache-2.0), fetched pinned and checksummed by src/ui/fetch-deps-ports.sh; macOS keeps Dawn.   — Jorik, 2026-12-08, "Go with option B, wgpu-native"
D92 Tune Mix quality may use 210 ms of compensated latency (refines D84's 65–180 ms) for the best detection.   — Jorik, 2026-12-09, "Accept 210 ms"
D93 Piano roll and drum machine are redesigned for accessibility and every window size: notes and pads are button-like, colourful, slightly rounded, "haptic" and satisfying (press/hover/landing feedback); fast workflows for placing and modifying single notes and patterns are researched and built.   — Jorik, 2026-12-09, "we want the notes to be button like and gamified somehow"
D94 A genre pattern library (drum + rhythm patterns) ships as ZON presets, openable from a togglable preset list that stays out of the way, and patterns can be imported/exported as .zon files.   — Jorik, 2026-12-09
D95 A couple of new theme experiments (colourful, rounded) are explored alongside the existing looks; the best may become a better theme.   — Jorik, 2026-12-09, "create a couple of experiments in our themes and or some better theme"
D96 Every panel and tool gets size and resize tests and a responsive layout pass, and is user-tested and streamlined: concise yet powerful and robust; no unnecessary labels, instead a label appears when hovering still over an item (dwell tooltip).   — Jorik, 2026-12-09, "we should not add unnecessary labels but hovering over items without moving shows the label"
D97 In-app feedback: a Report action (shortcut, help menu, right-click) captures note + screenshot + build + current panel and sends it through a small relay on the VPS (api.3die.fr) that files a GitHub issue on JorikChase/3daw with a bot token; works on desktop and web, no GitHub account needed.   — Jorik, 2026-12-09, "Via a relay on your VPS"
D98 Reports include everything by default (screenshot, build, panel, logs, project info), with untick options. Because issues are public: logs and project files are stored on the VPS and linked from the issue by an unguessable private link, and home-folder paths are redacted from anything posted publicly (A56, assumed).   — Jorik, 2026-12-09, "Everything by default"
D99 New producer workspace + theme: a modular "alchemy table laboratory" (sibling of the Alien Studio / Frutiger Aero producer workflow). It works like Potion Craft's brewing loop (ingredients → grinding/mixing → a map you steer toward a result), built so elements, items and categories are added modularly; the look is an aesthetically pleasing sci-fi altar to cybergods and cyberdemons, loosely mixing a pinball machine and Skyrim's alchemy table. Mechanics and principles only, original art, no game names or assets in the product (D6). The thread researches, designs and discusses with Jorik first; it is implemented only if Jorik likes the tests and boards.   — Jorik, 2026-12-09
D100 Milestone gate "move my whole process to 3DAW": after the current threads, an end-to-end render-parity test renders a chosen set of Jorik's existing Live projects in Ableton Live and in 3DAW and compares them (null test per stem and master, with a stated tolerance where Live's own devices or warping cannot be matched bit-exactly). Passing it makes 3DAW safe enough for Jorik to move his workflow over; then UX polish, modding, graphics quality and stability. Approach stays clean-room (no decompiling).   — Jorik, 2026-12-09, "testing the songs outputs to match exactly rendering from ableton and us on some of the projects we already have"

## Assumed (default, say if not)

A1  Platforms: macOS (Apple Silicon) first, Windows second, Linux later.
A2  Ghidra / RE MCP: not planned. Nothing in the plan needs it (`.als` is plain XML). Reopen only for interop with an undocumented format we have the right to inspect — that is a new decision. ("rea" in the brief is unresolved: REAPER? radare2? IDA?)
A3  Zig 0.16 (installed) is the toolchain; pin the version in `build.zig.zon`.
A4  Controls: small rotary knobs + vertical drag on numbers, double-click to type a value, as in Live.
A5  Presence (D14): each collaborator gets a token colour (`presence.n`) for cursor, selection outline and name tag; names show on hover in dense views. Colour is stable per user identity (hash, re-pick on collision) (R6/R9).
A6  Live is measured (D25) through **LiveBridge** (Jorik's own Live MCP): renders, bounces and audio analysis. UI-timing measurement of Live is dropped, since D36 makes it moot. Puppeteer only drives browsers.
A7  Compressor v1 includes ratios below 1 (upward expansion) (R7).
A8  Golden-audio null-test thresholds: −120 dBFS bit-exact, −90 dBFS tolerant, 0.1 dB spectral; a device may set its own (R8).
A9  Rack node-view positions live in the project (shared); chain-vs-node view mode is per user (presence) (R7/R9).
A10 Every animation token R9 proposed beyond `instant` is a proposal under D36, not active.
A11 Development builds use n0's public iroh relays (R6: allowed for development/hobby use). Running our own relays is outward-facing and needs Jorik's go.
A12 Freesound uses OAuth2 + PKCE with a public client id and no secret (R11). Registering the app with Freesound is Jorik's step; until then ⌘K searches Openverse only.


Design round 2026-12-07 defaults (from R14–R20 open questions; say if not):
A40 Glow is a token, off by default in the base look; themes may turn it on.
A41 The orange selection accent stays inside devices; final call comes with the redone base looks.
A42 Data colour: frequency colouring on by default in EQ/analyzers; pitch-class colouring on in Tune, optional in the piano roll.
A43 Theme files are JSON extending `design/tokens.json` (D29 live edit, MCP); geometry keys per R14 §5. No user WGSL shaders in theme v1; live backdrops off by default.
A44 Tool colours: each built-in tool has its own neon, grouped into families (dynamics, spectral, time, pitch) for frames; native SDK plug-ins may declare a tool neon and use theme control styles.
A45 Analyzers: on by default, post-processing (pre as an option), drawn at display rate capped at 60 fps. Tool editor areas get zoom plus size presets.
A46 Dynamic EQ: threshold + range + attack/release, ratio under "advanced". Resonance suppression is a later, separate device. Multiband ships zero-latency and linear-phase crossovers only.
A47 Auto gain on by default for EQ and multiband, off for the compressor. No character saturation inside EQ/compressor (use the Saturator). Mix stays 0-100 %. Dither is an export setting.
A48 Masking/collision default target: everything else in the same group/bus; any track selectable. Generic names avoid other products' signature terms (no "Safe").
A49 Tune: realtime device plus a separate Pitch editor area for graphical note editing (both, sharing the PitchEdit model); live latency target stays 14-33 ms until R21 reports.
A50 Shapes may grow to 128 points (project file bump allowed).
A51 3die theme: Lemon Signal palette leads; motion in the 3die theme only via its own decision (D36); the orb launcher and specimen-map view are later proposals, not v1.
A52 Theme format gets global hue/saturation/lightness/contrast transforms (FL-style), useful for every theme.
A53 FL exchange: import + tier-1 hand-back (stems + MIDI + manifest) first; native FL generators import as silent placeholders with a rendered stand-in; patch-in-place .flp writing later. A step-sequencer view works on any MIDI clip in every preset.
A54 Pro Tools preset: clip colour = track colour; window configurations per user, optionally saved in the project; per-preset key rebinding allowed. Clip gain becomes an envelope with today's static gain as its offset. Ripple/shuffle is per track (grouped tracks follow). Score editor out of scope.
A55 AAF reader/writer written in Zig from the AMWA specs (pyaaf2 as reference), not by vendoring LibAAF.
## Out of scope

- Decompiling Ableton Live or any proprietary binary.
- Copying third-party UI artwork, trade dress or trademarks.
- VST2 and LV2 hosting (for now).
- FFmpeg inside 3DAW (video goes through Blender, D47).
- Mac App Store distribution (GPL/AGPL code, R7).
- Linux in v1.

## Stop and ask if

- Work would contradict a decision above, or reality shows one cannot hold (cite which, why).
- Anything outward-facing is next: making the repo public, running public relays, publishing builds.
- A license conflict appears (a dependency incompatible with AGPL-3).
- A new decision changes cost, people, data exposure or other systems.
- Tests or experiments fail in a way this log doesn't cover.
