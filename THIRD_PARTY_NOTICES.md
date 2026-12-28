# Third-party software in 3DAW

3DAW itself is AGPL-3.0-or-later (DECISIONS D4). These are fetched by the `fetch-deps.sh`
scripts into git-ignored `deps/` folders (nothing below is committed to this repository) and
built or linked into 3DAW:

| Component | Version (pinned) | Licence | Where | Used for |
|---|---|---|---|---|
| [Ableton Link](https://github.com/Ableton/link) | `Link-4.1.1` (commit `5ba907ae027a8c2ec8824463e37296dcefc5e9be`) | GPL-2.0-or-later | `src/link/fetch-deps.sh` → `src/link/deps/link` | Tempo, beat phase and start/stop shared with Link apps on the network (D139). Compiled from its `abl_link` C binding into the 3DAW binary. |
| [asio standalone](https://think-async.com/Asio/) (Link's submodule) | `asio-1-38-2` (commit `8806a6803cde7054c3049d3666d3ec36786568c5`) | BSL-1.0 | `src/link/deps/link/modules/asio-standalone` | Link's networking. |
| [Surge XT](https://github.com/surge-synthesizer/surge) engine | `v1.4.1` (commit `0e34802f99ecba745c374294f853ed0a860a510c`) | GPL-3.0-or-later | `src/synth/fetch-deps.sh` → `src/synth/deps/surge` | Sound engine of the Synth Station (D194), without its GUI, patches or wavetables. Changed by `src/synth/patches/*.patch`. |
| Surge's source submodules | as pinned by that commit | sst-basic-blocks, sst-cpputils, sst-effects, sst-filters, sst-plugininfra, sst-waveshapers: see each folder's licence (GPL-3.0 / MIT); Eurorack DSP (Plaits, Clouds), fmt, simde, tuning-library, r8brain, binn, MTS-ESP client: MIT or similar; PFFFT: BSD-like; zstd: BSD-3-Clause | `src/synth/deps/surge/libs/*` | Filters, effects, oscillators, resampling, FFT and tuning used by the engine. |
| [JUCE](https://github.com/juce-framework/JUCE) | 9.0.6 (`654bdbc7a9db0dae90849b44abe91f339e9f0768`) | AGPL-3.0-only (D42) | `src/plugins/fetch-deps.sh` | VST3 / AU plug-in hosting (`libtdaw_pluginhost.dylib`). |
| VST3 SDK (bundled with JUCE) | 3.8 | MIT | with JUCE | VST3 hosting. |
| [Dawn](https://dawn.googlesource.com/dawn) | `v20261204.172925` | BSD-3-Clause (+ Abseil, SPIR-V Tools: Apache-2.0) | `src/ui/fetch-deps.sh` | WebGPU on macOS (D40). |
| [Inter](https://github.com/rsms/inter) | 4.1 | SIL OFL 1.1 | `src/ui/fetch-deps.sh` | UI font. |
| [stb](https://github.com/nothings/stb) | vendored | MIT / public domain | `src/ui/vendor` | Image loading. |

## Licence compatibility

- **Ableton Link** is GPL-2.0-*or-later*; 3DAW is AGPL-3.0-or-later. A binary with Link is
  distributed under the AGPL-3.0 as a whole, which the GPL-3.0 (that "or later" allows) permits
  (GPLv3 §13). The complete corresponding source of 3DAW is this repository; Link's is the tag
  above. Ableton's "Link" name and logo are Ableton's trademarks: 3DAW says it is compatible with
  Ableton Link and follows Ableton's
  [Link guidelines](https://github.com/Ableton/link/blob/master/Ableton%20Link%20Guidelines.pdf).
- **Surge XT** is GPL-3.0-or-later, which combines with AGPL-3.0-or-later (GPLv3 §13). Our changes to
  it are the patches in `src/synth/patches`, under the engine's licence. "Surge" is its authors'
  name: 3DAW calls the instrument "Synth Station" and credits the engine. Without
  `src/synth/deps`, and on the web build, the engine is not in the program.
- Without `src/link/deps` the build has no Link (`link.available = false`) and contains no GPL
  code; the web build never has it.

Packaged apps carry this file, 3DAW's `LICENSE` and the licence texts above in
`3DAW.app/Contents/Resources/licenses/`.
