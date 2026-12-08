# R16 Shaper v2: survey of existing curve-driven shapers (cited fact sheet)

Compiled 2026-12-07. Each bullet carries a source. Tags:
- **[UNVERIFIED]**: no vendor confirmation; source is a review, a retailer listing, a forum post or memory.
- **[NOT FOUND]**: looked for and not found in the cited source.

Vendor manuals were preferred where text could be pulled. The ShaperBox 3 manual v3.6.3 PDF, the Gatekeeper v1.3.5 PDF, the Effectrix2 PDF and the Tremolator v5 PDF were read in full text.

Short source keys used below:
- **SB3M**: ShaperBox 3 Manual v3.6.3, https://downloads.cableguys.com/Cableguys-ShaperBox-3-Manual.pdf?v=3.6.3 (page numbers refer to this PDF)
- **GKM**: Gatekeeper User Manual v1.3.5, https://polyversemusic.com/downloads/manuals/Gatekeeper%20Manual.pdf
- **EFXM**: Effectrix2 manual, https://downloads.sugar-bytes.de/manuals/Effectrix2.pdf
- **TRM**: Tremolator v5 manual, https://www.soundtoys.com/wp-content/uploads/Tremolator-Manual.pdf
- **ALM-M4L**: Live 12 manual, Max for Live Devices, https://www.ableton.com/en/live-manual/12/max-for-live-devices/
- **BWM**: Bitwig user guide, Modulators, https://www.bitwig.com/userguide/latest/modulator
- **BWU**: Bitwig user guide, Unified Modulation System, https://www.bitwig.com/userguide/latest/the_unified_modulation_system/

---

## 1. Cableguys ShaperBox 3

The reference design: a serial rack of per-effect "Shapers", each driven by a drawn LFO wave.

**Modules and stacking**
- There are 11 Shapers: Time, Pitch, Drive, Noise, Reverb, Filter (FilterShaper Core 3), Liquid (flanger/phaser), Crush, Volume, Pan and Width. There are also two Tools: Compressor and Oscilloscope. (SB3M p.2-3; https://www.cableguys.com/shaperbox)
- Shapers process in series. You drag them in the Shaper Bar to reorder ("filtered stutter or stuttered filter"). (SB3M p.29, p.46)
- Several Shapers have two independently modulated parameters, each with its own LFO and Envelope Follower:
  - Crush: Bits and Resample (SB3M p.24)
  - Noise: noise volume and pitch (SB3M p.16)
  - Reverb: Send and Volume (SB3M p.19)
  - Each LFO also has its own automation parameter, e.g. "Filter Cutoff High Wave" (SB3M p.35).

**Per-module notes**
- **Volume**
  - The graph works in dB: -inf at the bottom, -6 dB at the centre, 0 dB at the top.
  - Trim gives ±24 dB of headroom, so the wave can boost transients.
  - There is no envelope follower in VolumeShaper, by design ("envelope follower on volume = compressor"), so the Compressor is a separate Tool.
  - (SB3M p.25)
- **Pan**
  - Pan laws: Stereo Balance at 3, 4.5, 6 or 0 dB, or Stereo Combined.
  - A Pan/Haas blend crossfades between level panning and delay panning.
  - Haas Range is 0-40 ms, default ~2 ms.
  - A vectorscope is included.
  - (SB3M p.26-27)
- **Width**
  - Modulates only the Side signal, so mono compatibility is never harmed.
  - Range is 0-200%, with a Gain control to compensate.
  - (SB3M p.28)
- **Time**
  - Works by scrubbing a buffer. The Y axis is the time offset (look-back), and a diagonal "buffer start reference line" is drawn on the graph.
  - Time Range options:
    - Linked = LFO length
    - Beat = 1, 2, 4 or 8 bars
    - Fine = 2.5, 10 or 20 ms, for wow, vibrato and chorus
  - Step Mode Smooth (a micro fade-in before hard steps) vs Instant. This replaces the generic Smooth knob for TimeShaper.
  - (SB3M p.10-11)
- **Pitch**: Complex, Vocals, Drums and Vintage algorithms, ±24 semitones, and Formant in Vocals and Drums modes (SB3M p.12)

**Shape editing**
- Breakpoints come in three weights, set from the right-click menu:
  - Hard: sharp angle, may click
  - Medium: slightly rounded, so an "instant" jump without a click
  - Soft: a smooth curve
  - (SB3M p.37)
- Pointer gestures:
  - click = line
  - drag on a line = curve
  - click a point = toggle line/curve
  - double-click = delete
  - Shift-click = soften
  - Ctrl-click = soft point
  - drag on empty space = marquee select
  - hold Shift = temporary snap
  - (SB3M p.39)
- Three "Pens" stamp shapes: Line, Arc and S-curve. They work like this (SB3M p.40):
  - Click once to stamp the shape at the preview position.
  - Click again without moving to repeat it right after.
  - Drag to set length and height; dragging left past the start flips the shape.
  - Pens always snap to the grid.
- Selection box (SB3M p.39):
  - Drag the box or its handles to move or scale.
  - Alt = axis lock; Alt while stretching = scale about the centre.
  - Ctrl+side handle = skew.
- Control strip (SB3M p.38-39):
  - Delete
  - Randomize: moves existing points only, snaps to the grid if on, and keeps the selection edges' x fixed. Shift = vertical only, which keeps the rhythm.
  - 2x (Shift = 3x) "double-time"
  - Nudge left/right by one grid cell (Shift = 1/16 cell)
  - Undo/redo per Shaper and per band
- Wave menu (SB3M p.40):
  - Move points to grid
  - Flip horizontal / flip vertical
  - Copy/paste wave across Shapers, bands, instances and other Cableguys plug-ins. Shift-paste rescales to the current wave's height.
  - Grid options: Triplet; "Snap on by default"
- Snap is a global setting, except PitchShaper, which keeps its own default (semitone lock) (SB3M p.38, 40-41).

**Rate and trigger**
- LFO Mode (SB3M p.41-42):
  - Bars/Beats: Straight, Triplet or Dotted, with Loop Length 1/128-32 bars and quick 1/4, 1/2 and 1 buttons
  - Hertz/ms: 0.02 Hz-5.24 kHz, i.e. audio-rate. It is "synced to project position once when you hit play".
  - Pitch: rate = frequency of the MIDI note, transposable ±3 octaves, for ring-mod/AM
- Trigger Mode (SB3M p.42):
  - Sync (default)
  - MIDI: any note restarts the wave
  - Audio: a transient restarts the wave
- Looping (SB3M p.42-43):
  - On: loops, and resets on a trigger
  - Off (1-Shot): plays once, then holds at a draggable End Marker
- LFO Link shares mode, length and trigger across bands. Unlinked, each band can run its own length (SB3M p.42-43).

**Audio trigger** (global for all Shapers; SB3M p.44-45)
- Settings:
  - Threshold (dB)
  - External sidechain on/off
  - Monitor Input: listen to what the detector hears
  - High/Low filter range for the detector (e.g. 200-300 Hz for snare)
- Detection:
  - Algorithms: Drums, General, Complex
  - Detail: sensitivity, for ghost notes and rolls
  - Trigger Shift: ±4 ms nudge
- MIDI Out: emits a chosen note per detected transient, so you can record it and then retrigger from MIDI.
- Latency (SB3M p.61):
  - Audio trigger adds 14 ms (24 ms with Complex).
  - VolumeShaper "Anti-Click Trigger Smoothing" adds 6 ms of lookahead in Audio and MIDI modes; it is on by default (SB3M p.33).

**MIDI pattern switching**
- The Wave Palette holds 9 waves stored inside the preset. With MIDI Switch on, notes C#-A load waves into their origin Shaper/band, and C stays reserved for retrigger, so both features work at once (SB3M p.35-36).
- Palette switching is also automatable per LFO (SB3M p.36).

**Smoothing / declick**
- A per-LFO Smooth knob rounds hard angles.
- An animated "Modulation Trace" behind the drawn wave shows the actual smoothed output, combined with the envelope follower (SB3M p.37, p.42).

**Multiband**
- Every Shaper has up to 3 bands, with split slopes of 6, 12 or 24 dB/oct.
- The Bands panel shows the spectrum and per-band modulation level, with per-band solo.
- Per-band waves are allowed.
- (SB3M p.45-46)

**Visual feedback**
- Each Shaper has a sample-accurate oscilloscope behind the wave: input in grey, processed output in colour. That is the "before/after".
- Scope modes: Stereo, Combined, Magnitude, Auto.
- The scope temporarily shows the filtered sidechain when hovering threshold controls.
- (SB3M p.36-37, p.41)
- VolumeShaper "Show External Sidechain" overlays the sidechain waveform (e.g. the kick) on the main input (SB3M p.25).
- The Help Bar shows a hovered point's position in beats and ms and the parameter value (SB3M p.34).

**Presets**
- Three layers:
  - Library presets, with cloud sync, favourites and search
  - Per-Shaper categorized "Wave Presets", e.g. Volume: Sidechain, Trimming, Rhythmic, Basic. Shift-load keeps the current depth.
  - Per-Shaper "Favorite Waves" shared across instances, with import/export
  - (SB3M p.30-35)
- Quick Presets on the selection screen: Half-time, Sidechain, Trim, Send (SB3M p.29)

**Envelope follower interplay**
- Envelope followers exist in Drive, Pitch, Filter, Crush, Noise, Pan and Width.
- An Add/Multiply mode decides how the follower combines with the LFO (SB3M p.47-50).

## 2. Cableguys VolumeShaper / PanShaper / FilterShaper / HalfTime / Kickstart 2

**VolumeShaper 7** (still sold standalone)
- Same editor as ShaperBox: curved, stepped and ramped waves; flip, resize, move and randomize; 2x/3x (https://www.cableguys.com/volumeshaper).
- Three bands, each with its own LFO and per-band dry/wet (https://www.cableguys.com/volumeshaper).
- Sync with sample accuracy, MIDI and audio triggers, external sidechain (https://www.cableguys.com/volumeshaper).
- Lookahead trigger pre-smoothing (https://www.cableguys.com/volumeshaper).
- Oscilloscope with Magnitude mode and Freeze (https://www.cableguys.com/volumeshaper).
- 9 custom wave slots saved with the patch (https://www.cableguys.com/volumeshaper).
- **PanShaper / FilterShaper**: the product pages give no standalone detail. They are documented as the ShaperBox Pan and Filter Shapers (SB3M p.21, p.26). Whether FilterShaper XL differs is **[NOT FOUND]**.

**HalfTime** (https://www.cableguys.com/halftime)
- Speeds: 2x (half speed), 1.5x and 4x.
- Loop length 1/16-8 bars.
- Smooth modes: Percussive, Sustain, FX, Swell.
- Fade In/Out up to 16 bars.
- Band Split (slow only lows, mids or highs) and Band Solo.
- Dry/Wet mix.

**Nicky Romero Kickstart 2** (https://www.kvraudio.com/news/cableguys-release-nicky-romero-kickstart-2---instant-sidechain-effect-54645)
- 16 fixed curves with a draggable slope to fit kick length; no point editing.
- Sync rates: 1/8, 1/4, 1/2, 1/1.
- Triggers: Audio (follows any kick pattern) and MIDI.
- A "Band" button limits ducking to the low end.
- One "Big Mix" amount knob.
- Anti-click trigger smoothing.
- "Kick view" shows kick and bass waveforms together.

## 3. Image-Line Gross Beat

- **Model**
  - A 2-bar rolling buffer (https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/plugins/Gross%20Beat.htm).
  - The Time envelope's Y axis is "how far back in time": the top is real time, and lower values are earlier in the buffer, labelled in beats (https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/plugins/GrossBeat_EnvelopePanel.htm).
  - Grey diagonal guides mark the normal-speed reverse slope (same URL).
  - Slope semantics (same URL):
    - horizontal = normal playback
    - upward = faster
    - downward = slower
    - matching the safety line = pause
  - A "safety line" over the first 4 beats warns where mapping would read silence, because the buffer is not yet filled (same URL).
- **Slots**
  - 36 Time slots and 36 Volume slots, each holding one envelope.
  - Slots can be renamed, reordered and linked, so a Time and a Volume preset form one combo.
  - Live switching from MIDI notes or automation.
  - The manual gives conflicting key ranges: Volume from C1 or C2, Time from C4 or C5.
  - (Gross Beat main page and https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/plugins/GrossBeat_TimeSettings.htm)
- **Segment types** (per point pair, chosen by right-clicking the right point; tension handle per segment; GrossBeat_EnvelopePanel):
  - Single curve, Double curve, Alt single, Alt double
  - Hold
  - Stairs and Smooth stairs (step count set by tension)
  - Pulse and Wave (frequency set by tension)
  - Half sine
- **Edit gestures and snap** (GrossBeat_EnvelopePanel)
  - Snap options: off, 1/16 … 1/3 beat.
  - Alt = bypass snap; Shift/Ctrl = axis lock.
- **Tools menu** (GrossBeat_EnvelopePanel)
  - Flip, Scale, Normalize, Decimate points, Smooth abrupt changes, All points smooth
  - "Create sequence" (envelope sequencer)
  - "Analyze audio file", which converts a file's loudness into a volume envelope
- **Smoothing / trigger** (Gross Beat main page)
  - Volume ATT 0-500 ms and REL 0-1000 ms, Tension, and Mix.
  - Click-reduction and "smoothing attack compensation" options.
  - Trigger Sync and Position Sync: off or 1/4-4 beats.
  - Slots can be key-held or one-shot.
- **Scratch and hold** (GrossBeat_TimeSettings)
  - A scratching clock: drag vertically to offset time; linkable to controllers.
  - A Hold button repeats the last or next bar.
  - The Time Mix knob is recommended over a host dry/wet to avoid phasing.
- **Visual**
  - A green playback locator line (GrossBeat_EnvelopePanel).
  - A waveform behind the envelope is **[NOT FOUND]** in the manual.
- **Timeline integration**
  - Automate slot selection through FL automation clips (Gross Beat main page).
  - FL automation clips share the same segment-type vocabulary: Single, Double, Hold, Stairs, Smooth stairs, Alt variants (https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/playlist_automationclip.htm).

## 4. Kilohearts Trance Gate (and Disperser)

**Trance Gate** (https://kilohearts.com/products/trance_gate)
- A step pattern editor: click toggles a step, drag ties steps together.
- 8 pattern slots chosen by "Pattern Select", which is automatable/modulatable in the Kilohearts host (automatable is an **[UNVERIFIED]** assumption).
- Resolution sets the step length.
- An ADSR is applied to each gated note, plus a Mix control.
- Step count 2-64 **[UNVERIFIED]**: user post at https://itch.io/t/3951561/feature-request-variable-number-of-trance-gate-steps
- No swing **[UNVERIFIED]**: KVR user review, possibly outdated, https://www.kvraudio.com/product/trance-gate-by-kilohearts

**Disperser** (https://kilohearts.com/products/disperser)
- An all-pass transient smearer with Frequency, Amount and Pinch.
- **Not a curve shaper**, so it does not apply to this survey.
- A kHs "Slice" product was **[NOT FOUND]**.

## 5. Xfer LFO Tool

- **Graphs**
  - 12 graphs per preset.
  - Up to 4 run at once on the destinations Volume, Pan, Cutoff and Reso, plus a filter "Var" slider. Each destination picks which graph number drives it.
  - (https://www.xferrecords.com/products/lfo-tool; https://blog.faderpro.com/plugins/how-to-use-xfer-records-lfo-tool/)
- **Editing**
  - A point + tension-curve editor (xferrecords).
  - Double-click to add a point; drag a segment to curve it (https://musicradar.com/reviews/tech/xfer-records-lfotool-444811).
  - Snap grid (faderpro):
    - Ctrl-click places a node on a grid line.
    - Shift-click creates two nodes at a grid line, for instant steps and gates.
  - A shape preset menu and save-to-disk; copy/paste between graphs (musicradar).
- **Global controls** (shared by all graphs) (faderpro, musicradar)
  - Rate: BPM with dotted/triplet, or Hz
  - Swing: needs the Anchor and BPM modes enabled **[UNVERIFIED]**, flashcards only
  - Phase
  - PWM: warps shape and timing
  - Smooth
  - Anchor: locks to song position
  - Per-graph "Warp multiplier" speed
- **MIDI** (musicradar, faderpro)
  - Note number switches the routed graph.
  - Note-On retriggers.
  - "Envelope Mode" = one-shot, via a second click on Retrig (faderpro).
  - Note Gate stops on note-off.
  - Velocity drives PWM; pitch can drive Rate.
  - Cutoff can be sent out as MIDI CC.
- **Waveform display**: a sidechain/waveform overlay is **[NOT FOUND]** in the sources read.

## 6. Devious Machines Duck / Duck 2

Vendor site unreachable (DNS failure), so press coverage is used.

**Duck v1** (https://www.kvraudio.com/news/45183)
- A draw-your-own curve, 8 quick preset curves and 72 patches.
- Modes: Repeat, sidechain audio trigger, MIDI trigger.
- A smoothing control with "pre-smoothing" in LFO mode.
- Two bands with an adjustable crossover.

**Duck 2** (March 2026, https://www.kvraudio.com/news/devious-machines-releases-duck-2-66374)
- Curve types: spline and "2D bend".
- Editing:
  - randomise
  - rotate, duplicate, invert
  - brush tools
  - multi-point select
  - copy/paste, including from Infiltrator
- **Envelope tracing**: builds a curve from an imported audio file or the sidechain input.
- Triggering:
  - Loop and release modes: the shape holds while the trigger is active and releases when it ends.
  - MIDI velocity sets the ducking depth.
  - A threshold meter and a trigger LED.
  - A trigger-settings lock survives preset browsing.
- Old lookahead and offset are merged into one continuous **Offset** control (ms or samples), allowing negative (look-ahead) and positive times **[UNVERIFIED]**: sign range inferred.
- Multiband:
  - 2 or 3 bands, each with an optional own envelope.
  - Crossover slopes of 12, 24 or 48 dB/oct.
  - Linear-phase mode and a spectrum analyser.
- Output gain-reduction metering.
- An unsynced Hz mode and better non-4/4 support.

## 7. Soundtoys Tremolator (v5)

- **Rhythm Editor** (TRM p.16-17)
  - Works like a drum-machine pattern: each placed event plays one full cycle of the LFO shape.
  - The Grid menu sets the event length (e.g. 1/8 or 1/16), and a slot must be empty to add one.
  - Num Bars, Beats/Bar and a Bar selector for multi-bar patterns.
  - Rhythm presets can be saved.
- **Shape Editor** (TRM p.14-15)
  - Click to add points, Alt-click to remove; save custom shapes into the Shape menu.
  - A global "Smoothing Mode" sets how points connect: Linear, Sine, Exp, Sym, Rev.
  - A Smoothing amount runs from 0 (stair-step) to max (fully smooth).
- **Groove / Feel / Accent** (TRM p.6-7)
  - Groove = shuffle/swing; centre = none, with triplet groove at the extremes.
  - Feel = shifts the whole effect before or after the beat (push/pull).
  - Accent: "Sync" or "Max" types that emphasise the downbeat.
- **Dynamics ("Tweak" menu)** (TRM p.9-13)
  - Threshold (dB), Attack, and Release 0-5000 ms.
  - Mode Env (proportional) vs Gate (on/off).
  - Rate Mod is bipolar, in octaves, and can push into audio-rate ring-mod; it re-locks to MIDI sync when the input falls.
  - Depth Mod is bipolar.
- **Other**: Width (past 3 o'clock uses out-of-phase "super-stereo"), 7 Analog Styles (Clean … Pump), and a MIDI-clock sync toggle (TRM p.8, p.13).
- **Retrigger**: MIDI note retrigger is **[NOT FOUND]**. Sync is via MIDI clock/host only (TRM p.8).

## 8. Polyverse / Infected Mushroom Gatekeeper

- **8 envelopes**
  - Each can be enabled on its own.
  - "Show All Enabled Envelopes" draws a background overlay of all of them.
  - Combine them for panning, polyrhythms and layering.
  - (GKM p.13)
- **MIDI Note Learn per envelope**
  - Each envelope responds only to its learned keys, or to any key if none are learned.
  - One key can fire several envelopes.
  - (GKM p.13)
- **Trigger modes** (GKM p.14-15)
  - AutoPlay = host-synced loop that ignores MIDI.
  - Sustain Loop: Loop Start/End must sit on nodes, and both snap to the same amplitude to avoid clicks.
    - With MIDI, the envelope plays to the loop, loops while the note is held, then plays the tail.
    - Without a sustain loop, it is a one-shot that ignores note-off.
  - Overlapping notes do not retrigger (legato).
- **"Envelope Mode" edit behaviour** (GKM p.14)
  - On: moving a node ripples all later nodes (like an envelope).
  - Off: a node is confined between its neighbours.
  - Maximum gap between nodes is 10 s.
- **Grid** (GKM p.15)
  - 1 bar … 1/128, or TIME in seconds (which disables BPM sync).
  - Dotted (D) and Triplet (T) modifiers, plus Grid Swing.
  - Swing shifts the grid, not the nodes; Quantize (Q) snaps nodes to it.
- **Tools** (GKM p.16-18)
  - Edit: right-click-drag a segment = curve.
  - Scale a selection by Shift-dragging an end node.
  - Copy (C), Paste (V) between two nodes, Duplicate (D).
  - Boost x10 node: overdrive, used with the Clip stage.
  - Load an envelope from another preset.
  - **Paint tool with 30 brush shapes.** Any copied shape with fewer than 8 nodes becomes a new brush.
  - Eraser.
  - Up to 1024 nodes **[UNVERIFIED]**: retailer listing, https://www.pluginboutique.com/product/2-Effects/20-Gate/5126-Gatekeeper?a_aid=dtmprice
- **Per-envelope controls** (GKM p.19-20)
  - SMOOTH = a filter on the envelope "as fast as the audio allows without clicks".
  - TIME 0.1-10x, AMP, PAN.
  - Time, Amp and Pan can be modulated by note Velocity, Note (key position), Random or Alt (alternating).
- **I/O** (GKM p.21-22)
  - Manual Trigger button (hold = note on).
  - Input/Output gain to ±12 dB, Wet, and meters.
  - Ping-pong delay, Clip/saturation stage.
  - MIDI CC and CV out.

## 9. Sugar Bytes Effectrix 2 (time/stutter lens)

- **Matrix**
  - Effect sequencer, one lane per effect (EFXM "Effect Sequencer").
  - Draw steps with drag, right-click to erase, drag a centre to move, drag an end to resize, so steps are variable-length.
  - Lane menu: Random, and Fill steps of length 1, 2, 4 or 8.
  - Effect order is reorderable, with a "Reset Effect Order" command.
- **Clock / loop**
  - Host sync, or a manual PLAY button that can be MIDI- or automation-triggered.
  - Tempo sets the step resolution.
  - A Loop Bar sets the playback range; Clear, Copy/Paste and dice-randomize apply inside it.
  - Global Swing.
  - (EFXM)
- **Per-step parameter modulation** ("Modulation Sequencer", EFXM)
  - Each step can carry its own mod source/curve for any effect parameter.
  - Sources: Raw value, From→To ramp (Target, Slope, up to 4 repeats per step), Stepsequencer (with Smooth), Steptrain (per-substep attack/decay, ×2/×3 repeats), Envelope Follower, Envelope (attack/release), LFOs (sine, square, triangle, saw, random with Smooth).
- **Time effects** (EFXM)
  - Looper A:
    - Size can be Sync Plain, Sync All (adds dotted and triplet) or ms.
    - Size+/- changes the loop size on each repeat.
    - Play modes: Regular, Reverse, Double/Triple/Long Reverse, Get Slow, Get Fast, Wonky.
    - Pitch per repeat: Updown, Static, Wonky.
    - Pan, Decay, Swing.
  - Looper B:
    - Speed Start → Speed End with a Slope curve, for tape-stop and vinyl ramps.
    - Modes Loop, Continues (continuous recapture) and Endless.
    - Decay.
  - Also Vinyl (with Scratch), Grain, Ring, Spectrum, Tonalizer, Crush, Filter, Phaser, Modulation, Delay, Reverb, Level.
- **Patterns**
  - 12 patterns, each a full sequencer setup, selected by Pattern Keys or by MIDI notes (C = pattern 1 at a configurable octave). Copy/paste/clear by right-click (EFXM "Header").
  - Presets via Program Change from a "MIDI Programs" folder (EFXM).
- **MIDI**
  - "Assign MIDI per step": CCs can map to per-step parameters.
  - A MIDI CC Recall Lock keeps CC maps across presets.
  - (EFXM "General Settings")

## 10. Wavesfactory Trackspacer (relevance: low)

- Ducks a track using a sidechain's spectrum: a 32-band EQ applies the inverse curve in real time.
- Controls: Amount, low/high-cut on the processed range, Stereo/Mid/Side/L/R, Attack/Release.
- The display shows the sidechain spectrum and the reduction curve.
- **No drawn curve**, so it is not a shaper; noted only as "spectral ducking" prior art.
- (https://www.wavesfactory.com/trackspacer/)

## 11. Bitwig Studio: Curves, Segments, Steps, Grid

- **Curves (LFO)** (BWM)
  - A freely drawn, segmented LFO.
  - Rate 0.2-50 with a Timebase: Hz, kHz, bars/beats, Pitch of the note, or Hold. Rate and timebase can be modulated per note.
  - Trigger modes:
    - Free: never resets
    - Note: resets to Phase per voice
    - Sync: follows transport
    - Grv: transport + groove
    - Rnd: random phase per note
  - Optional smoothing with time in ms or s; Bipolar; Amount.
- **Segments (MSEG envelope)** (BWM)
  - Play modes: One-shot; Hold (one point is sustain); Looping and Ping-Pong (between two chosen points, which must be existing edit points).
  - Timebase: min, s, ms, bars, Pitch or Hold. Adding a point at "4" extends the shape to 4 bars.
  - Scrolling, zoomable editor with a ruler.
  - "Single Trigger" stops overlapping notes from retriggering.
  - Smoothing.
- **Shared curve editor** (BWU)
  - Tools: Pointer, Pencil, Step, Half Step, Saw Up, Saw Down, Triangle (shape stamps).
  - Grid is x-by-y; triplet subdivisions via Alt+. / Alt+,; S toggles snap (shape tools still use the horizontal division).
  - Gestures:
    - Alt-drag a segment = bend
    - Alt-drag a point = inverse S-curve
    - Alt+Shift = identical curves
    - Ctrl-drag a point = move all following points
  - Curve browser with name, description, category and tags; the BWCURVE file format (BWM).
  - The pop-out editor is shared by all MSEG devices (https://www.soundonsound.com/reviews/bitwig-studio-5-1).
- **Steps** (BWM)
  - Bipolar step sequencer: step count; forward, backward or ping-pong; polarity; Phase.
  - Trigger modes: Transport, with Groove, Free, Note/Restart, Note/Random, Note/Advance.
  - Right-click: copy/paste, Generate preset pattern, Transform.
- **"Mod Sequencer"**: no Bitwig modulator by that name **[NOT FOUND]**. The closest is ParSeq-8, where each step is a modulation source, with step-disable, a "fermata" hold, and per-step depth (BWM).
- **Modulation routing** (BWU)
  - Any modulator goes to any parameter with a drag-set amount; ranges are relative and may exceed the parameter's range.
  - Transfer functions per routing: Linear, Positives, Negatives, Absolute, Toward Zero, Exp, Log.
  - Another source can scale the routing depth.
  - Per-voice toggle: blue = mono, green = poly.
  - Live modulation shows as cyan markers on parameters.
- **Grid**
  - All Grid signals are stereo and run at 4x the sample rate, enabling audio-rate modulation.
  - Device-level modulators entering the Grid are mono, at the project rate.
  - (https://www.bitwig.com/userguide/latest/on_grid_signals)
- **Audio-driven**
  - Audio Sidechain modulator: any track source; gain, averaging modes, HP/LP filters, attack/release.
  - Envelope Follower: the same controls, on the device's own input.
  - A threshold-based transient retrigger is **[NOT FOUND]** (BWM).

## 12. Ableton Live 12: Shaper / Shaper MIDI / LFO / Auto Pan-Tremolo / envelopes

- **Shaper (M4L audio)** (ALM-M4L)
  - Breakpoints: click to add, Alt-drag a segment to curve it, Shift-click to delete.
  - Clear, plus 6 starting presets.
  - A Grid slider sets divisions; Snap.
  - A small output oscilloscope.
  - Jitter and Smooth.
  - Phase with an R retrigger (disabled in Sync).
  - Offset and Depth.
  - Trigger modes: Loop, 1-Shot (mappable T button), Manual (scrub with the Manual knob).
  - Rate in Hz or synced divisions.
  - Up to 8 map targets: modulation or remote, bipolar or unipolar.
- **Shaper MIDI** (ALM-M4L)
  - One envelope per note, scaled by velocity.
  - A single sustain breakpoint (Ctrl/Cmd-click) holds while the note is held.
  - Loop (repeat while held).
  - Echo (feedback) + Time.
  - A trigger LED.
- **LFO (M4L)** (ALM-M4L)
  - 9 waveforms: Sine, Up, Down, Triangle, Square, Random, Bin, Stray, Glider.
  - Shape (bend/skew).
  - Steps (quantise to ≤24 steps).
  - Jitter, Smooth; Hz ×10 or synced.
  - Phase, Hold (freeze), R (retrigger), 8 targets.
- **Envelope Follower / Envelope MIDI** (ALM-M4L)
  - Envelope Follower:
    - Rise and Fall.
    - Delay in time or beats.
    - External sidechain (pre-FX, post-FX or post-mixer) with a mix knob.
  - Envelope MIDI:
    - ADSR with slopes.
    - Loop modes: Free, Sync, Loop, Echo.
- **Auto Pan-Tremolo (Live 12.3)** (https://www.ableton.com/en/live-manual/12/live-audio-effect-reference/; release notes https://www.ableton.com/en/release-notes/live-12/)
  - Modes: Panning (2 LFOs) and Tremolo (1 LFO).
  - Waveforms: Sine, Triangle, Shark Tooth, Saw Up/Down, Square, Random, Wander, S&H.
  - Time modes: Rate (Hz), Time (100 ms-200 s), Synced, **Dotted, Triplet**, 16th.
  - Phase/Spin stereo offset, plus Phase Offset against the beat grid.
  - Shape morph; at the extremes it becomes ramps for gating, or pumping with **Invert**.
  - Tremolo-only options:
    - Harmonic: alternating lo/hi split at 600 Hz
    - Vintage
  - **Attack Time**: ramps the modulation in after each detected onset, so transients pass untouched.
  - **Dynamic Frequency Modulation**: input level changes the rate.
- **Automation envelopes** (https://www.ableton.com/en/live-manual/12/automation-and-editing-envelopes/)
  - Alt-drag a segment = curve.
  - Draw Mode paints grid-wide steps; Alt/Cmd = freehand.
  - The right-click "insert shape" menu fills a time selection:
    - sine, triangle, saw, inverse saw, square
    - two ramp sets
    - ADSR
  - Selection handles stretch, and corners skew; Alt mirrors to the opposite handle.
  - Simplify Envelope reduces breakpoints.
  - **Lock Envelopes** switch: automation follows the clip by default, or locks to song time.
- **Clip envelopes** (https://www.ableton.com/en/live-manual/12/clip-envelopes/)
  - Modulation envelopes (blue) are **relative** to the knob value, while automation (red) is absolute.
  - Arrangement clips carry only modulation envelopes.
  - Envelopes can be **unlinked** from the clip, with their own loop length (odd lengths allowed) and their own loop on/off, so they act as LFOs.
  - Linked envelopes follow Warp Markers.
  - Envelopes survive sample replacement.
  - **Sample Offset** envelope (Beats warp mode only) = time remap:
    - ±8 sixteenths, grid = 1/16
    - a downward "escalator" repeats steps
    - downward ramps slow time

## 13. FL Studio controllers (brief)

**Fruity Peak Controller** (https://www.image-line.com/fl-studio-learning/fl-studio-online-manual/html/plugins/Fruity%20Peak%20Controller.htm)
- Peak section:
  - Base, Volume (bipolar; negative = ducking), Tension, Decay.
  - Only input above -50 dB is used.
- LFO section: Base, Volume, Tension, Shape (sine, triangle, square, saw, random), Speed, Phase.
- Link outputs: Peak, LFO, or Peak+LFO.
- A Ramp switch declicks.
- Formula Controller: not researched (judged low relevance).

## 14. Gaps / unverified items

- PanShaper and FilterShaper (Core/XL) standalone specifics: only covered via ShaperBox.
- Gaps in the Kilohearts Trance Gate docs:
  - The official manual page returned 404.
  - Swing and step count are unverified.
- The Kickstart 2 manual PDF returned 404, so its details come from KVR news.
- The Devious Machines site was unreachable. Duck/Duck 2 details come from the KVR news pages; the Offset sign range is inferred.
- LFO Tool facts rest on reviews and a tutorial, since no official manual was found online. Swing's Anchor requirement is unverified.
- A Bitwig "Mod Sequencer" does not exist under that name.
- Whether Bitwig Grid modules expose per-voice signals in every module is unconfirmed.

---

## Synthesis

### Common patterns: everyone has these

1. **Breakpoint curve editor.** Every editor has:
   - click to add, drag to move, double-click or modifier-click to delete
   - a drag or Alt-drag on a *segment* to bend it (tension/curvature lives on the segment, not the point)
   - box selection with move and scale
2. **Grid + snap.** All of them have:
   - straight note values, with triplet available almost everywhere and dotted often
   - a modifier to override snap temporarily
   - a "quantize points to grid" command
3. **Tempo-synced loop length or rate, plus a free Hz mode.**
   - Loop lengths reach from very short (1/128) to multi-bar (8-32 bars).
   - Many have a sync-to-song-position/"anchor" option, so playback is repeatable from any start point.
4. **Retrigger modes.** Sync/transport; MIDI note restart; and a one-shot vs loop choice. One-shot holds the final (or end-marker) value.
5. **Declick smoothing.** A single "Smooth" amount that rounds hard steps, sometimes with a separate attack/release on gain changes.
6. **Shape presets.**
   - Basic waves (sine, saw, square, ramps) plus categorized musical presets (sidechain, trance gate, stutter).
   - Users can save their own shapes.
   - Copy/paste between lanes.
7. **Flip / invert / randomize / double-time** as one-click transforms.
8. **Live playhead** sweeping across the shape.
9. **Depth/Mix and offset** controls applied after the shape. Shape × depth + offset is the universal mapping.
10. **Sidechain audio as an alternative driver.** This is either an envelope follower (continuous) or ducking-shape triggering (discrete).

### Distinctive ideas worth noting (generic descriptions)

- **Point "weights" instead of per-segment tension** (hard / medium / soft corner). Medium gives a declicked "instant" step without a global smoothing knob.
- **Stamp/pen tools that repeat on successive clicks.**
  - A line, arc or S-curve (or one of ~30 brush shapes) is dropped on each click, advancing by its own length.
  - Dragging sets length and height; dragging past the start flips it.
  - Any small copied selection becomes a new brush.
- **Rich per-segment curve types**, beyond a single tension:
  - hold, stairs and smooth stairs (count set by tension)
  - pulse/wave (frequency set by tension)
  - asymmetric S, half-sine
  - a global "how points connect" mode: linear, sine, exp, symmetric, reverse-exp
- **Randomize with constraints**: vertical-only (keeps the rhythm), snaps to the grid, keeps selection edges fixed.
- **Modulation trace**: the actual post-smoothing, post-follower output is drawn behind the user's drawn shape.
- **Input (grey) and output (coloured) oscilloscope behind the curve**, sample-accurate, with stereo, combined and magnitude views. A sidechain overlay appears on hover, or for ducking alignment.
- **Time-remap curve semantics.**
  - The Y axis means "how far back into the buffer".
  - Reference diagonals show normal-speed reverse; the slope sets speed.
  - A "safety line" shows where the buffer is not yet filled.
  - Fine ranges in ms turn the same tool into wow, vibrato or chorus.
  - A dedicated "smooth step" micro-fade replaces generic smoothing for time jumps.
  - A Time-mix knob avoids comb filtering.
- **Pattern banks switched by MIDI notes.**
  - Bank sizes: 8, 9, 12 or 36 slots.
  - One key is reserved for retrigger, so switching and retrigger coexist.
  - Slots can be linked across lanes (time + volume combo).
  - Bank selection is also an automatable parameter.
- **Audio-transient retrigger.**
  - Threshold, detector band-limit filters, algorithm choice (drums / general / complex), and a sensitivity "detail".
  - A ±ms trigger-shift nudge.
  - **Monitor what the detector hears.**
  - Emit MIDI per detected transient, so it can be recorded.
  - Costs: 14-24 ms latency; ~6 ms of lookahead for declicking.
- **One continuous offset control** that spans lookahead (negative) through delay (positive), in ms or samples, instead of separate lookahead and nudge.
- **Envelope tracing.** Generate the shape from an audio file's loudness, or from the live sidechain.
- **Sustain loop / release semantics** for note-triggered shapes:
  - Loop between two nodes while the note is held, then play the tail.
  - Legato: overlapping notes don't retrigger.
  - An "Envelope edit mode" ripples later nodes when you move one.
- **Per-note modulation of the shape's playback**: velocity, key position, random or alternate can drive time-scale, depth or pan, per trigger.
- **Rhythm-editor layer above the shape.** A step pattern places whole cycles of the drawn shape on chosen grid cells, with per-step length. Shapes and rhythms are presets saved separately.
- **Per-step modulation sources** (step-sequenced multi-effect): each step carries its own from→to ramp or mini-LFO for an effect parameter. Steps have variable length and are drawn like clips.
- **Groove vs feel vs accent** as three separate macro controls:
  - groove = swing
  - feel = whole-pattern early/late push
  - accent = emphasise downbeats
- **Dynamics-driven rate/depth.** Input level above a threshold speeds up or deepens the modulation, in Env (proportional) or Gate (on/off) mode. An "attack after onset" mode lets transients through unmodulated.
- **Multiband per lane.**
  - 2-3 bands with a selectable crossover slope (6-48 dB/oct, linear-phase option).
  - Each band can have its own shape and loop length (polymetric), or be linked.
  - Band solo.
- **Audio-rate and pitch-tracked rate.** The rate follows the played MIDI note's frequency, with octave transpose, for ring-mod/AM.
- **Relative vs absolute timeline lanes.**
  - Clip-attached envelopes act as *relative modulation* on top of the knob value.
  - They can be **unlinked** from the clip loop (own length, own loop on/off), so they run as polymetric LFOs.
  - A "lock envelopes to song vs follow clip" switch.
  - A *sample-offset* clip envelope acts as a limited time-remap lane.
- **Insert-shape-into-selection.** A context menu fills a time range in an automation lane with sine, saw, square, ramps or ADSR, scaled to the selection. Selection handles stretch and skew. "Simplify" reduces the point count.
- **Per-routing transfer functions** (abs, positive-only, exp/log) and modulation-of-depth. This lets one curve drive several targets differently.
- **Wave favourites shared across instances**, separate from full-preset libraries. "Load wave but keep current depth" (scale to the existing height) is a recurring nicety.
