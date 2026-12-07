# Pro-R 2-style algorithmic reverb: research notes

Compiled 2026-12-07. Every claim has a URL. **[unverified]** marks something no source here confirms; check it in the plug-in before you copy it.

Main sources:
- P2-HELP = Pro-R 2 online help, https://www.fabfilter.com/help/pro-r/ (pages linked below)
- P2-PROD = product page, https://www.fabfilter.com/products/pro-r-2-reverb-plug-in
- P1-MAN = Pro-R 1 PDF manual, https://www.fabfilter.com/help/ffpror-manual.pdf. Most v1 help text is reused word for word in v2.

---

## Part A: FabFilter Pro-R 2

### A0. Release and context
- Released November 2023 at $169 / £144. Formats: VST, VST3, AU, AAX (MusicRadar news, 10 Nov 2023, https://musicradar.com/news/fabfilter-pro-r-2-reverb-plugin). CLAP and AudioSuite are listed too, plus AUv3 on iPad (P2-PROD).
- Pro-R 1 came out in 2017 at £149 / $199. Sound on Sound review by Sam Inglis: https://www.soundonsound.com/reviews/fabfilter-pro-r?amp

### A1. Main controls: ranges, units, defaults
Source unless noted: https://www.fabfilter.com/help/pro-r/using/maincontrols. FabFilter documents almost no defaults. "n/s" below means not stated.

| Control | Range / units | Behaviour (as documented) |
|---|---|---|
| **Space** | 200 ms ("very small ambience") to about 10 s ("cathedral-like ten-second reverb") | One stepless knob that sets the **room model and the decay time together**. It blends more than 12 room models with no clicks (P2-PROD; v1 has 12 models, SOS review). Clickable room icons around the knob jump to presets; there are six icons (BPB review, https://bedroomproducersblog.com/2017/02/27/fabfilter-pro-r-review/). A **yellow time label inside the Space knob** shows the final decay time. |
| **Decay Rate** | **25%–400%** of the Space decay in v2; it was 50%–200% in v1 (v2 "new" list at https://www.fabfilter.com/help/pro-r/intro/fabfilterpror; v1 range in P1-MAN) | Scales the decay without changing the room model. The Space label then shows the final time, plus the original time and the rate when the rate is not 100%. |
| **Style** | 3-way switch: **Modern / Vintage / Plate** | Modern is the Pro-R 1 algorithm, for natural spaces. Vintage gives early-digital character and is strongest in large spaces with long decays. Plate has a fast build-up and a metallic sound. |
| **Predelay** | **0–500 ms** (P2-PROD; P1-MAN) | Sync options: Off (default), Quarter, 8th, 16th, 32nd note. With sync on, **Predelay Offset** replaces the knob and scales the synced time from **50%–200%** (150% = dotted, 67% = triplet) (P1-MAN; maincontrols). In v1 predelay was a popup panel opened from a button at the bottom centre; in v2 it is a main control. |
| **Character** | 0–100% | 0% is as transparent and predictable as possible. Towards 50% it adds modulation, more pronounced early reflections and subtle late echoes. Above 50% the modulation keeps rising until it sounds like chorus at 100%. The v1 scale was labelled Clean / Lively (centre) / Chorus (SOS). |
| **Thickness** (new in v2) | n/s | Density and saturation together. Higher values are denser and more non-linear; lower values are airier and sparser. Applied mainly at the reverb input, because Freeze disables it. |
| **Distance** | 0% upwards (upper limit n/s; assumed 100% **[unverified]**) | 0% sounds close, with more pronounced and brighter early reflections. Higher values sound like walking away: a longer build-up and a more diffuse tail. SOS describes it as one control that balances ER against tail and also changes the ER character. Applied at the input, because Freeze disables it. |
| **Brightness** | n/s (bipolar, probably centred on 0% **[unverified]**) | Sets the high/low balance. Lower values mean more HF absorption, which often sounds more natural. P2-PROD says it changes the HF decay, not only the level. |
| **Stereo Width** | 0% to above 100%. One reviewer reached **150%** in v1 (BPB). | 0% is mono. At **50%, cross-feeding is at its maximum**: a sound in one input channel reverberates equally in both outputs. From 50% to 100% stereo placement gradually returns, and at **100% the channels are fully independent (multi-mono)**. Above 100% the side signal is amplified, which the help page says can help mono compatibility. It controls internal stereo linking and cross-feed, not just an output M/S matrix (P1-MAN). |
| **Ducking** (new in v2) | Sets the duck range in dB **[unverified]**; values n/s | "Intelligent" ducking that separates wet from dry, especially vocals. It is triggered by the plug-in input. Attack, release and threshold are automatic, with no user controls documented. Production Expert presents it as an alternative to predelay: https://www.production-expert.com/production-expert-1/new-features-fabfilter-pro-r-2-first-look |
| **Auto Gate** (new in v2) | On/off button with a hold time set by vertical drag, plus a host-tempo sync button | Triggered by the input, with automatic threshold, attack and release. Meant for '80s gated reverb (MusicRadar). |
| **Freeze** (new in v2) | Button: click toggles; click-and-hold freezes only while the mouse is down | Gives an endless decay by recirculating the existing tank contents. Distance and Thickness stop working, which shows they act at the input. Character, Brightness, Ducking and Auto Gate still work. |
| **Mix** | 0–100% dry/wet | Use 100% on a send. **Lock Mix** keeps the mix value when presets load; changing the lock also changes the default for new instances. |
| **Input / Output level + pan** | Values n/s | In a popup that opens when you hover the Output button at the bottom right. Input Level/Pan sits before all processing, Output Level/Pan at the end. Alt-drag moves linked knobs, such as in/out in opposite directions (https://www.fabfilter.com/help/pro-r/using/outputoptions; https://www.fabfilter.com/help/pro-r/using/knobs). |
| **Global Bypass** | | Soft bypass that avoids clicks and stays latency-compensated. While bypassed the analyzer stops and a red light glows in the button (outputoptions; P1-MAN). |

Other points:
- **No separate early-reflections level or amount control** in v1 or v2. ER level and colour come from Distance and Character; no source names an ER control.
- **No auto-gain control as such.** Post EQ changes are compensated automatically, so the reverb gain stays steady as you EQ (P1-MAN, Post EQ section).
- **No user oversampling setting** is documented in either version.
- Tape Op counts "ten knobs, four buttons" plus the display (https://tapeop.com/reviews/gear/159/pro-r-2-reverb-plug-in).
- Surround only: a **Surround Settings** panel with a **Tilt** slider per main control (front/back balance), wet-level knobs for LFE, Center and Top, and **Cross Feed** from 0% to 100% (default 100%). The LFE channel is dry by default (https://www.fabfilter.com/help/pro-r/using/surround).
- **IR import:** load a WAV/AIFF, or drag one in. It is analysed into Decay Rate EQ + Post EQ + main control settings, and Style is always set to Modern. The help calls the result "ballpark". Sine sweeps are rejected (https://www.fabfilter.com/help/pro-r/using/irimport). It is not convolution (MusicRadar).

### A2. Styles, spaces and what v2 added
- Room models: "over a dozen", from small ambiences and rooms to concert halls and cathedrals (P2-PROD). FabFilter publishes no model names, only the icons around Space. v1 had 12 models (SOS).
- Styles: **Modern** (v1 algorithm), **Vintage** ('80s/'90s digital rack reverbs), **Plate** (metallic plate) (maincontrols; MusicRadar).
- New in v2, from the help's "new" list (https://www.fabfilter.com/help/pro-r/intro/fabfilterpror):
  - Atmos support up to 9.1.6, with surround cross-feeding
  - Vintage and Plate styles
  - Ducking, Thickness, Auto Gate (with sync) and Freeze
  - IR import
  - Speakers option for EQ bands
  - **Mid/side and L/R placement per Post EQ band**
  - Preset browser with tags
  - Output level meter
  - Optional piano display scale
  - Decay Rate range widened to 25–400%

### A3. Decay Rate EQ and Post EQ
**Decay Rate EQ** (https://www.fabfilter.com/help/pro-r/using/decayrateEQ; P1-MAN):
- Up to **6 bands**, shaped **Bell, Low Shelf, High Shelf or Notch**. Parameters per band: Frequency, Decay Rate, Q.
- **Units are percent of the main decay time**, not dB. The help gives the example of a crossover with lows at 200% and highs at 50%. BPB reports the vertical axis is a percentage of the master decay and that bands reach **200% up and down to about 12%** in v1.
- Drawn as a **blue curve**, with a **blue Decay Rate scale on the left edge** of the display that lights up while you edit decay bands.
- Interaction:
  - Click the blue curve and drag to create a bell. Dragging at the far left or right creates a shelf.
  - Double-click or Ctrl/Cmd-click in the lower part of the display creates a notch.
  - Mouse wheel sets Q.
  - Alt-click a dot to bypass the band; Ctrl+Alt-click cycles the shape.
  - Dragging several selected bands scales their rates relative to each other.
- A popup "parameter value display" appears near each band with Enable (top left), Shape (bottom left), X/delete (top right), and Freq / Rate / Q values that can be typed in.
- In surround, a **Speakers** button chooses which speakers a band affects. Default: All except LFE.
- The manual illustrates it with a **waterfall diagram** of decay per frequency over time (P1-MAN).
- Brightness is a separate global control; no source says how it interacts with the Decay Rate EQ curve.

**Post EQ** (https://www.fabfilter.com/help/pro-r/using/postEQ; P1-MAN):
- Up to **6 bands**, shaped **Bell, Low Shelf, High Shelf, Low Cut or High Cut**.
- Cut slopes go **up to 96 dB/oct** (P2-PROD). Alt+Shift-click a dot cycles the slope.
- Drawn as a **yellow curve**, with a **yellow dB scale on the right edge** of the display.
- A display range button at the top of that scale picks **±30, ±18 or ±9 dB**.
- Double-click the background to create a bell; double-click at the far left or right creates a low or high cut.
- Stereo Placement per band: Stereo (default), Left, Right, Mid or Side.
- Gain is auto-compensated, as noted under A1.
- Rectangle selection picks up decay and post bands together.

**Analyzer and decay visualisation** (https://www.fabfilter.com/help/pro-r/using/spectrumanalyzer):
- A **thin white line** shows the real-time output spectrum, Pro-Q style.
- Behind it, **soft yellow curves "fall off and fade"** at the decay rate of each frequency, which shows the per-frequency decay as an animated trail.
- **There is no numeric per-frequency decay readout.** The decay is shown only graphically; the one numeric decay time is the label in the Space knob.
- Modes, chosen in the bottom bar: **Reverb+Post** (default), **Pre+Post**, Off.
- An optional **88-key piano strip** sits along the bottom. Dots on the keys snap bands to notes, and readouts then show the note name and cents offset.
- An output level meter at the far right can be toggled from the Help menu.

### A4. Visual layout and look
- **Arrangement:**
  - The **top strip** holds the main knobs with **Space as the biggest knob, in the centre**. Mix sits at the far right (BPB; overview page https://www.fabfilter.com/help/pro-r/using/overview).
  - The **interactive reverb display fills the larger lower part**, which Tape Op puts at "bottom 75%" of the GUI.
  - The **bottom bar** contains:
    - MIDI Learn (left)
    - Piano Keyboard toggle (bottom left)
    - Analyzer mode selector
    - Surround Settings (only in surround)
    - Output button with the in/out/pan popup and bypass (right)
    - Resize button (far right)
- **Top bar:** preset browser, Undo, Redo, A/B, Copy, Help menu, and a Full Screen button in the top-right corner (overview page). Resizing supports custom scaling, e.g. 150% or 300% on Retina (P1-MAN).
- **Display scales:** blue decay-rate % scale on the left, yellow dB scale on the right, frequency along the x axis.
- **Colours documented by FabFilter:**
  - Decay Rate EQ: blue
  - Post EQ: yellow
  - Output spectrum: white thin line
  - Decay trails: soft yellow
  - Space time label: yellow
  - Bypass light: red
- BPB adds that the Space knob shows the Space and Rate parameters in blue, with the resulting time in yellow.
- **Background:** dark, flat blue-grey/navy panel in FabFilter's house style **[unverified: no text source; check a screenshot]**.
- **Knobs:** "large and round", lighting up on hover with a name/value popup (knobs help). Ctrl/Cmd-click resets, Shift gives fine adjustment, double-click opens text entry. Entries like "1k", "A4", "2x" (+6 dB) and "50%" are accepted.
- **Help page names for the GUI elements:**
  - Main controls
  - Reverb display
  - Decay Rate EQ
  - Post EQ
  - Spectrum analyzer
  - Parameter value display
  - MIDI Learn
  - Input and output options
  - Full Screen mode, resizing and scaling
  - Undo, redo, A/B switch
  - Surround and Dolby Atmos
  - Impulse Response import

### A5. Behaviour notes for modelling
- **Space** steps through room size and decay time together, from 200 ms to about 10 s. The model blend is stepless and the knob shows the resulting RT60 in seconds. **Decay Rate** is a pure time multiplier on top of that (25–400%) (maincontrols).
- **Distance** shifts the ER-to-tail balance and ER brightness, and slows the build-up, giving a more diffuse onset. It works at the input stage (maincontrols; SOS).
- **Character** controls modulation depth and the prominence of ERs and late echoes: 0% is clean and static, 50% "lively", 100% chorus-like (P1-MAN; SOS). SOS also says it affects diffusion-like behaviour.
- **Width**: 0% is mono, 50% is full cross-feed, 100% is independent L/R tanks, and above 100% the side is boosted (P1-MAN). SOS found stereo patches "hold up reasonably well" when summed to mono. BPB heard a centre hole at 150%.
- **Ducking**: input-triggered, with only a depth control. The reverb sits under the source and then blooms when the input stops (Tape Op).
- **Freeze**: the tank recirculates with no loss and new input is ignored. Brightness and Character still apply, which suggests Brightness acts partly at the output or as a tone stage.

---

## Part B: Algorithm literature (annotated)

1. **Jot & Chaigne 1991**, "Digital delay networks for designing artificial reverberators", AES 90th Convention, preprint 3030. https://aes2.org/publications/elibrary-page/?id=5663
   - The general FDN: N delay lines, a unitary (lossless) feedback matrix, and an **absorption filter per line** chosen so every mode decays at the target T60(f): |H_i(f)| = 10^(−3·d_i / (fs·T60(f))), where d_i is the line length in samples.
   - Because the decay is set by these filters, the structure (diffusion, density) can be chosen separately from the decay.
   - Adds a **tone-correction filter** in series so the overall spectrum does not just follow T60(f).
   - History: https://ccrma.stanford.edu/~jos/pasp/History_FDNs_Artificial_Reverberation.html

2. **J.O. Smith, *Physical Audio Signal Processing*, FDN chapter.** https://ccrma.stanford.edu/~jos/pasp/FDN_Reverberation.html
   - Per-line gain: G(ω) = 10^(−3/N60(ω)) with N60 = T60/Ts, applied by the substitution z → G(z)·z (https://ccrma.stanford.edu/~jos/pasp/Achieving_Desired_Reverberation_Times.html).
   - Tonal correction filter: E(z) = (1 − b z⁻¹)/(1 − b), with b = (1−α)/(1+α), for first-order damping filters (https://ccrma.stanford.edu/~jos/pasp/Tonal_Correction_Filter.html).
   - Also covers multiband damping filters, delay-length choice (mutually prime, mode density, mean free path), and Zita-Rev1 as a worked design.

3. **Householder vs Hadamard feedback matrices** (Smith PASP)
   - Householder: A = I − (2/N)·11ᵀ costs **2N−1 additions and no multiplies** when N is a power of 2. Only N=4 is "balanced"; at large N it tends towards parallel combs. Jot built N=16 from four embedded A₄ blocks (https://ccrma.stanford.edu/~jos/pasp/Householder_Feedback_Matrix.html).
   - Hadamard: H₂ = (1/√2)[[1,1],[1,−1]], with Hₙ built recursively. All entries have equal magnitude, giving maximal mixing. A fast transform costs O(N log N) adds, with no multiplies in fixed point for powers of 4 (https://ccrma.stanford.edu/~jos/pasp/Hadamard_Matrix.html).
   - Choosing among lossless matrices: https://ccrma.stanford.edu/~jos/pasp/Choice_Lossless_Feedback_Matrix.html

4. **Schlecht & Habets 2017**, "Accurate reverberation time control in feedback delay networks", DAFx-17. https://dafx.de/paper-archive/details/u4PbCcuhw94HZf0EWOML-g
   - Errors in the attenuation filter's magnitude spread **non-linearly into T60 error**, and a 5% T60 error may be audible.
   - Designs the per-line proportional graphic EQ by **non-linear least squares**, so the T60 error is minimised rather than the dB error.

5. **Välimäki & Liski 2017**, "Accurate cascade graphic equalizer", *IEEE Signal Processing Letters* 24(2), 2017 **[issue and DOI unverified]**. Background: https://dafx.de/paper-archive/details/Ycir51R86FWcfPNqrjV2kQ and https://acris.aalto.fi/ws/portalfiles/portal/40860405/V_lim_ki_Neurally_Controlle_Graphic_Equalizer.08809819_1.pdf
   - One biquad peak filter per octave band (a modified Orfanidis design).
   - An **interaction matrix** B captures how each band's gain leaks into the other band centres. Optimal gains come from least squares, g = B⁺·t, with one iteration.
   - Gives about 1 dB accuracy and is the basis of the per-line absorption GEQ in items 4 and 6.

6. **Prawda, Välimäki & Schlecht 2019**, "Improved reverberation time control for feedback delay networks", DAFx-19, pp. 299–306. https://dafx.de/paper-archive/details/JbPmKKJc3yrN_fd36-MBoQ and https://cris.fau.de/publications/313585092
   - An octave GEQ **plus a high-shelf** on each line, with a new weighting function for the non-linear error propagation.
   - **Välimäki, Prawda & Schlecht 2024**, "Two-stage attenuation filter for artificial reverberation", *IEEE SPL* 31:391–395, doi 10.1109/LSP.2024.3352510, preprint https://arxiv.org/abs/2403.20090, code https://github.com/KPrawda/Two_stage_filter.
     - A low-order pre-filter fixes the DC and Nyquist decay and the overall shape.
     - A **third-octave (31-band)** GEQ then fine-tunes it.
     - More accurate and robust than earlier designs.
   - This maps naturally onto a parametric "Decay Rate EQ": evaluate the user's decay-rate curve at the band centres, then fit the GEQ.

7. **Dattorro 1997**, "Effect Design Part 1: Reverberator and other filters", *JAES* 45(9):660–684. https://ccrma.stanford.edu/~dattorro/EffectDesignPart1.pdf
   - The Griesinger-style plate:
     - Input bandwidth one-pole lowpass
     - Predelay
     - **4 series input allpass diffusers**
     - A **"figure-8" tank** of two cross-coupled halves. Each half has a modulated decay-diffusion allpass, a delay, a damping lowpass, the decay gain, a second allpass and a delay.
   - Outputs are taken from fixed taps summed with signs into L and R.
   - Published constants at fs = 29761 Hz: input diffusion 0.75 / 0.625, decay diffusion 0.70 / 0.50, excursion about 16 samples **[recalled, verify in the PDF]**.
   - A natural starting point for the Plate style.

8. **Time-varying FDNs and modulation**
   - Schlecht & Habets 2015, "Time-varying feedback matrices in feedback delay networks and their application in artificial reverberation", *JASA* 138(3):1389–1398, doi 10.1121/1.4928394. https://cris.fau.de/publications/212195437
     - Slowly rotating the orthogonal feedback matrix keeps the FDN lossless and smears the modes, reducing metallic ringing without the pitch wobble of modulated delay lengths.
   - Companion paper: "Practical considerations of time-varying FDNs", AES 138 (2015), https://aes2.org/publications/elibrary-page/?id=17679.
   - Classic alternative: modulated delay taps or allpasses, as in Dattorro's tank, and Smith's notes at https://ccrma.stanford.edu/~jos/pasp/Time_Varying_Reverberators.html.
   - This is a good basis for the **Character** control: modulation depth plus ER and echo prominence.

9. **Early reflections: Moorer 1979**, "About this reverberation business", *Computer Music Journal* 3(2):13–28. PDF: https://freeverb3-vst.sourceforge.io/doc/aboutThisReverberationBusiness.pdf
   - Puts **lowpass filters inside the comb feedback** for HF damping.
   - Models ERs with a **sparse FIR (tapped delay line)** taken from measured or image-source reflection patterns. Moorer used Boston Symphony Hall.
   - Feeds the late network from that tapped line.
   - Image-source tap times come from mirror-source distances, with gain ∝ 1/r times wall absorption.
   - Overview: https://caml.music.mcgill.ca/~gary/307/week6/reverb.html
   - **Distance** in this design would rescale the ER taps' level and brightness relative to the tail and slow the build-up.

10. **Survey: Välimäki, Parker, Savioja, Smith & Abel 2012**, "Fifty years of artificial reverberation", *IEEE TASLP* 20(5):1421–1448, doi 10.1109/TASL.2012.2189567. https://www.aminer.org/pub/53e9a7acb7602d97030e7538/fifty-years-of-artificial-reverberation
    - Covers delay networks, convolution and physical models.
    - The AES follow-up "More than 50 years…" notes the FDN is still the most popular parametric method: https://aes2.org/publications/elibrary-page/?id=18061.
    - Reading list: https://valhalladsp.com/2021/09/22/getting-started-with-reverb-design-part-2-the-foundations/

11. **Measuring T60 per band: Schroeder 1965**, "New method of measuring reverberation time", *JASA* 37(3):409–412, doi 10.1121/1.1909343.
    - **Backward integration** of the squared impulse response gives the ensemble-average decay: EDC(t) = ∫ₜ^∞ h²(τ) dτ, plotted in dB.
    - Explainer: https://vocal.com/resources/schroeder-integration-and-reverberation-time/
    - **ISO 3382-1:2009**: fit a line to the EDC from **−5 to −25 dB (T20)** or **−5 to −35 dB (T30)** and extrapolate to 60 dB. EDT uses 0 to −10 dB (https://doku.datakustik.com/CadnaR/en/Berechnung_Raumakustik.html; standard: https://standards.iteh.ai/catalog/standards/cen/14ace60d-11fd-4898-af8d-b502527c9790/en-iso-3382-1-2009).
    - Test recipe: render an impulse, apply octave or third-octave bandpass filters, compute the EDC per band, fit T20/T30, and compare with the target T60(f). Truncate before the noise floor, or apply Lundeby compensation.

12. **Stereo decorrelation, IACC and mono compatibility**
    - ISO 3382-1 defines IACC as the maximum of the normalised interaural cross-correlation over lags of ±1 ms. Measured on a binaural or dummy-head IR, often split into early (0–80 ms) and late portions **[definition recalled; ISO text not retrieved]**.
    - For a stereo plug-in, the practical metric is the **L/R normalised cross-correlation** of the wet IR, per band and over time.
      - A target of roughly 0–0.3 gives width.
      - **Mono fold-down (L+R) energy versus L and R energy** checks for comb-filter cancellation. FDN outputs taken from different lines with ± sign vectors are decorrelated but can lose energy at specific frequencies in L+R.
    - Decorrelation background: Fagerström & Meyer-Kahlen, DAFx-25, https://dafx25.dii.univpm.it/wp-content/uploads/2025/09/DAFx25_paper_80.pdf
    - Pro-R's own width scheme (input cross-feed, then independent tanks, then side boost above 100%) is in A1.

13. **Tools:**
    - Schlecht's FDN Toolbox for MATLAB, with reference implementations of 4–6 and 8: https://github.com/SebastianJiroSchlecht/fdnToolbox **[URL from memory]**
    - Faust `reverbs.lib`, which includes `zita_rev1` and Jot-style FDNs: https://ccrma.stanford.edu/~jos/pasp/FDN_Reverberators_Faust.html

---

## Gaps and open questions
- No source gives defaults for any Pro-R 2 control. It also gives no numeric ranges for Brightness, Thickness, Ducking, Auto Gate hold time, the in/out levels, or the Decay Rate EQ min/max in v2 (v1 was about 12–200% per BPB). Read these in the plug-in, e.g. hover popups or a host's generic parameter view.
- The background colour and exact hex values need a screenshot.
- Room model names are not published.
