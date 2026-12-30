# R39 — 3D Protein / ATG Structural Slice Look & Genomic Sequencer (Surpassing *Genoma*)

## 1. Reference Structure Loaded in Mol* (`PDB 8EE9`, 1.22 Å)
To anchor 3DAW's bio-structural visual language in **true experimental molecular geometry** (never fake sci-fi helices), we queried RCSB PDB for ultra-high-resolution (`≤ 1.6 Å`) protein–DNA complexes containing an explicit **`5'-ATG-3'`** start-codon trinucleotide inside a double helix:

- **Selected Structure:** **`8EE9`** — *Human Transcription Factor PU.1 ETS-Domain (165–270) bound to 16-bp B-DNA `5'-AATAAAAGGA[ATG]GGG-3'`* at **1.22 Å** X-ray diffraction resolution.
- **Exact Structural Slice Coordinates (loaded & annotated in Mol*):**
  - **Sense Start-Codon Slice (`#00f0d8` bioluminescent cyan):** Chain `C`, residues `11:DA – 12:DT – 13:DG` (`5'-ATG-3'`).
  - **Antisense Base-Pair Slice (`#ff4f9a` coral-magenta):** Chain `D`, residues `21:DC – 22:DA – 23:DT` (`3'-TAC-5'`, Watson–Crick H-bond rungs: `A=T`, `T=A`, `G≡C`).
  - **Protein Readhead (`#ffb830` amber-gold):** Chain `F`, residues `222–237` (PU.1 recognition `α3`-helix docking directly into the DNA major groove over the `ATG` slice).

## 2. How to Match & Surpass Giorgio Sancristoforo's *Genoma*
*Genoma* sonifies base-4 nucleotide sequences (`A, T, C, G`) through resonators/granular/FM engines. 3DAW already has **Specimen** (`core.genome`, 4-branch organism synth), **Synth Station**, **Effect Layers**, and a native **Metal/WebGPU SDF shader pipeline (`ui.wgsl`)**. Combining them with real 3D structural biology lets us go far beyond flat 2D base-4 text:

1. **Camera-Inside-the-Groove Cross-Section Slice (3DAW Render Taste):**
   - Instead of a tiny spinning molecule on a dark plinth, place a **clipping slice plane** orthogonal to the DNA helical axis right through the **`ATG` trinucleotide** (`z ∈ [z_A - 1.7 Å, z_G + 1.7 Å]`).
   - Render the sliced cross-section with **quantized electron-density contours** (`2Fo-Fc` crystallographic density rings around the purine/pyrimidine rings and phosphate backbone) + **shallow depth-of-field** blurring the foreground/background protein ribbons (`α3` helix framing the top/right edge).
2. **Real-Time Audio ↔ Atomic Structure Coupling:**
   - **Base-Pair H-Bond Resonators:** `A=T` (2 H-bonds) and `G≡C` (3 H-bonds) directly drive harmonic partial weights and interval ratios (e.g., 2:3 fifths vs 3:4 fourths) in Specimen / MIDI FX (`src/dsp/midifx.zig`).
   - **Playhead = Helical Z-Slice Scanner:** Moving the transport playhead advances the crystallographic slice plane along the `5'→3'` DNA axis (3.4 Å / 36° twist per base-pair step), illuminating each codon (`ATG`, `GGA`, ...) and firing MIDI / granular triggers as the `α3` recognition helix sweeps past.
   - **Audio-Reactive B-Factors:** RMS / spectral flux modulates atomic thermal vibration (B-factor displacement) and thin-film electrostatic surface potential (red negative phosphate backbone ↔ blue positive arginine sidechains).
3. **Dedicated 3DAW Look Pack (`helix-slice` / `genoma-cryo`):**
   - **Surface palette:** Cryo-EM obsidian slate (`#070b10`) with translucent cryo-vitreous panels, purine/pyrimidine nucleotide clip colors (`A` cyan `#00f0d8`, `T` coral `#ff4f9a`, `G` gold `#ffb830`, `C` violet `#9d7bff`), and electrostatic contour meters.
   - **Zero-dependency mmCIF coordinate baking:** A tiny build-time Zig/Python packer extracts ~400 backbone + `ATG` heavy-atom `(x, y, z, elem, chain, res_id)` tuples from `8EE9` into a compact static table (< 8 KB) rendered directly inside a WebGPU instanced raymarched/impostor pass in `ui.wgsl` at 120 fps.

## 3. Proposed Build Phases (Ready on User Approval)
- **Phase 1 — `Helix Cryo` Look & Style Pack:** Ship the cryo-EM + `ATG` nucleotide palette theme (`design/themes/helix-cryo.json`) and Style Pack pairing with Specimen Lab.
- **Phase 2 — Live 3D `ATG` Slice Viewport (`src/ui/helix_ui.zig` + `ui.wgsl`):** Real 3D camera-inside-the-groove cross-section of `8EE9` with interactive slice-plane scrubbing, H-bond glow, and quantized electron-density contour lines.
- **Phase 3 — Genomic Codon Sequencer (`src/dsp/midifx.zig` + `.fasta`/`.cif` import):** Drop any FASTA/mmCIF sequence onto a track to sequence chords/arps/Specimen DNA genes directly from `ATG`-framed open reading frames.
