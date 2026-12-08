# Linux and Windows ports (D66)

This is the groundwork for 3DAW on Linux and Windows. macOS stays the reference platform: its
code paths are unchanged (CoreAudio, CoreMIDI, Cocoa, Metal via Dawn). The other platforms sit
behind interfaces of the same shape, the way the web build does. Linux and Windows render the
UI with **wgpu-native** (chosen by Jorik on 2026-12-08, option B below); macOS keeps Dawn.

## Status

| | macOS (reference) | Linux x86_64 / aarch64 | Windows x86_64 |
|---|---|---|---|
| Libraries | builds, tested | **all build** (the app links every module) | **core, dsp, io, platform, engine, mcp, sounds, ui (headless part)** build as test binaries; the full ui, appcore and collab are only reached through the app, which is not built |
| App `3daw` | window + headless | **builds with the GPU window** (wgpu-native: Vulkan, else GL); glibc ≥ 2.30 | not built: the app shell is POSIX (see below) |
| Plugin helper `3daw-plughost` | yes | **builds** (CLAP; VST3 needs the shim, below) | not built |
| Audio device | CoreAudio | **PipeWire, then ALSA** (dlopen) | WASAPI **stub** (no device) |
| MIDI input | CoreMIDI | **ALSA sequencer** (dlopen) | none yet |
| Window + input | Cocoa | **Wayland, X11** (`src/platform`), drawn by `GpuWindow` through `src/ui/os_platform.zig`; no detached area windows, cursors or decorations yet | Win32 **stub** |
| Clipboard | NSPasteboard | X11 selection; Wayland via `wl-copy` | stub |
| File dialogs / reveal | `open -R` | zenity / kdialog; `xdg-open` | `explorer /select,` |
| Plugin hosting | CLAP, VST3 + AU (JUCE shim), sandbox | **CLAP** (native, `.so`), sandbox; VST3 via the shim once built for Linux; editors as X11 windows | none (stub) |
| Audio file decode (non-WAV) | AudioToolbox | **libsndfile** (dlopen) | libsndfile (dlopen), untested |
| Collaboration | libcollab (Rust) | stub: sessions report "unavailable" | stub |
| Headless tests (core, dsp, io, platform, engine, mcp, sounds, ui) | `zig build test` | **compiled** (`zig build test-linux`), not run here | compiled (`zig build ports`) |

**Nothing on Linux or Windows has run yet.** There was no Linux machine, qemu or docker on the
build Mac. Every backend compiles, and the pure parts have unit tests that pass on macOS. The
system-facing parts have not been exercised against a real PipeWire, ALSA, X11 or Wayland.
The constants written from headers are listed under "Check on a Linux box" below.

## Building

```sh
src/ui/fetch-deps-ports.sh                 # wgpu-native for the three targets (pinned, sha256-checked)
zig build -Dtarget=x86_64-linux-gnu        # app (GPU window) + plugin helper for Linux
zig build -Dtarget=aarch64-linux-gnu
zig build -Dtarget=x86_64-windows-gnu      # nothing to install yet (app shell not ported)
zig build ports                            # headless test binaries (core, dsp, io, platform,
                                           # engine, mcp, sounds, ui) → zig-out/ports/<triple>/
zig build test-linux                       # the Linux ones; run natively on Linux or with -fqemu
```

Besides Zig, the build needs only wgpu-native in `src/ui/deps/wgpu/` (without it, Linux builds
the no-GPU window and runs headless). Every other Linux system library is opened with
`dlopen` at run time (`src/platform/dl.zig`), so a missing one degrades instead of failing to
start:

| Library | For | Without it |
|---|---|---|
| `libpipewire-0.3.so.0` (≥ 0.3.49) | audio | ALSA is tried |
| `libasound.so.2` | audio fallback, MIDI input | no audio device (offline render, MCP still work), no MIDI |
| `libwayland-client.so.0` | window on Wayland | X11 (XWayland) is tried |
| `libxkbcommon.so.0` | key text / layouts on Wayland | US-layout keysyms for the basic keys |
| `libX11.so.6` | window on X11, plugin editors | no editors |
| `libvulkan.so.1` (wgpu-native loads it; GL/EGL otherwise) | the GPU window | wgpu falls back to OpenGL ES; with neither, the window fails and the app runs headless |
| `libsndfile.so.1` | MP3 / FLAC / Ogg / AIFF import and previews | WAV only (the built-in reader) |
| `zenity` or `kdialog`, `xdg-open`, `wl-copy` | dialogs, reveal, Wayland clipboard | the feature is unavailable |

`TDAW_AUDIO=alsa|pipewire`, `TDAW_ALSA_DEVICE=hw:1`, `TDAW_WINDOW=x11` and `TDAW_SCALE=2`
override the automatic choices.

## The platform layer

`src/platform/` is a new module with no dependencies:

* `audio.zig`: `open(cfg, callback) → Stream`. The backend runs its own realtime thread and calls
  back once per period with deinterleaved input, a stereo output block (at most `max_block`
  frames) and the host time. `pipewire.zig` uses a `pw_stream` with `RT_PROCESS` and a format
  POD built by hand. `alsa.zig` uses blocking `readi`/`writei` on a SCHED_FIFO thread, with
  linked capture. `wasapi.zig` is a stub that contains the implementation plan. On non-macOS
  targets the engine calls `Engine.startPlatform` and runs the same `cycle` the CoreAudio IOProc
  runs. CoreAudio stays inside the engine because aggregate devices and the IO workgroup the
  parallel renderer joins exist only there. Off macOS, rendering is single-threaded for now.
* `window.zig`: `Window.create/poll/wait/native/setTitle/copyToClipboard`. It reports
  platform events (pointer, scroll, keys as keysyms + UTF-8, resize, focus, close) and the
  native handles a GPU surface needs (X11 display+window, Wayland display+surface, HWND).
  * `x11.zig`: Xlib through dlopen, with WM_DELETE_WINDOW, CLIPBOARD ownership and wheel buttons.
  * `wayland.zig`: libwayland-client through dlopen. The xdg-shell interface tables are written
    out the way wayland-scanner would generate them. Input comes from wl_seat, with xkbcommon
    for text. Until a GPU draws, a wl_shm buffer fills the window with the background colour.
  * `win32.zig`: a stub.
* `files.zig` provides file dialogs and reveal-in-file-manager.
* `dl.zig` fills dlopen tables, plus `monotonicNs`.

Other OS-specific changes:

* **MIDI** (`src/engine/midi_in.zig`): `midi_in.Input` is CoreMIDI on macOS and the ALSA
  sequencer on Linux. It subscribes to every readable port, follows hot-plugs through the
  system announce port, decodes events back to bytes, and parses them with CoreMIDI's `Parser`.
* **Plugins**:
  * `src/plugins/sys.zig` has Linux layouts (`stat` via statx, `dirent`,
    `posix_spawn_file_actions_t`, `O_*`, `/proc/self/exe`, SIGPIPE).
  * The search paths are `/usr/lib/{clap,vst3}`, `/usr/local/lib/…` and `~/.{clap,vst3}`, plus
    `CLAP_PATH`. The cache is `~/.cache/3DAW/plugins`.
  * Editors live in `editor.zig`: `editor_cocoa.zig` on macOS, `editor_x11.zig` on Linux
    (CLAP "x11"), `editor_none.zig` elsewhere.
  * `meta.zig` makes the AU and CFBundle reads macOS-only.
* **Clock**: `core.rt.clockNs` replaces the direct calls to `clock_gettime_nsec_np` in ui and dsp.
* **Collaboration**: `src/collab/unavailable.zig` exports libcollab's C ABI, with `c3d_open`
  returning null. Cargo builds libcollab only for the native macOS target.
* **UI**: `gpu.zig` makes surfaces from a `SurfaceSource` (CAMetalLayer, Xlib, Wayland, HWND)
  and lets the implementation pick the backend off macOS. `window.zig`'s `GpuWindow` takes its OS
  layer from `objc.zig` on macOS and `os_platform.zig` elsewhere: the same calls, with keysyms
  mapped to `ui.Key`, **Ctrl acting as ⌘ and Super as Ctrl**, Ctrl+V through
  `wl-paste` / `xclip` / `xsel`, and a timer for frame pacing (`vsync_timer.zig`). Docked plugin
  editors work on X11 (child windows of the app window); on Wayland `contentView` is null and
  docking reports Unsupported.
* **Build**: macOS frameworks are linked only for macOS targets. `have_gpu` means Dawn on macOS
  and wgpu-native (static, plus Zig's libc++/libunwind for Rust's unwinder) on Linux.
  `buildcfg/ports.zig` adds `ports` and `test-linux`.

## GPU: wgpu-native (decided)

The UI renders through WebGPU (Dawn on macOS, D40). For Linux and Windows Jorik chose option B,
wgpu-native, on 2026-12-08. `src/ui/fetch-deps-ports.sh` downloads the three archives below,
pinned to the tag and checked against the release's SHA-256 digests, into
`src/ui/deps/wgpu/<target>/` (git-ignored). The options as they were compared, with metadata
read from the GitHub releases API on 2026-12-08:

**A. Dawn, same tag as macOS (`v20261204.172925`, google/dawn, BSD-3-Clause)**, from
`https://github.com/google/dawn/releases/download/v20261204.172925/`:

| File | Size | Covers |
|---|---|---|
| `Dawn-46a766f6195ba35f28cf7aa1baa7e344cdfa1375-ubuntu-latest-Release.tar.gz` | 25,793,875 B (24.6 MiB) | Linux x86_64 (Vulkan) |
| `Dawn-46a766f6195ba35f28cf7aa1baa7e344cdfa1375-windows-latest-Release.tar.gz` | 109,434,227 B (104.4 MiB) | Windows x64 (D3D12), **MSVC-built** |

There is no aarch64 Linux prebuilt: Dawn would have to be built from source on an aarch64 Linux
machine (cmake, about 1–2 GB of checkout and dependencies, as `src/ui/fetch-deps.sh` does for
older macOS). The Windows archive is an MSVC C++ library. It links with
`-Dtarget=x86_64-windows-msvc`, which needs the Windows SDK libraries, so it cannot be
cross-linked from this Mac with `x86_64-windows-gnu`.

**B. wgpu-native `v29.0.1.1` (gfx-rs/wgpu-native, MIT/Apache-2.0, 2026-06-23)**, with the
same `webgpu.h` C API, from `https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/`:

| File | Size | Covers |
|---|---|---|
| `wgpu-linux-x86_64-release.zip` | 15,962,605 B (15.2 MiB) | Linux x86_64 |
| `wgpu-linux-aarch64-release.zip` | 15,755,874 B (15.0 MiB) | Linux aarch64 |
| `wgpu-windows-x86_64-gnu-release.zip` | 15,532,029 B (14.8 MiB) | Windows x64, **MinGW ABI** (matches `x86_64-windows-gnu`) |

**Recommendation (taken):** use B for Linux and Windows. It covers all three targets with prebuilts,
including aarch64, it cross-links from this Mac, and it totals about 45 MiB. macOS keeps Dawn.
Both speak `webgpu.h`. The differences (Dawn-specific extensions in `src/ui/gpu.zig`, WGSL
feature checks) turned out to be none: `gpu.zig` compiles and links against wgpu-native's
`webgpu.h` unchanged except for the surface source. A is closer to the reference but leaves
aarch64 to a source build and Windows to an MSVC toolchain.

The Windows archive is fetched too, but not linked yet: the Windows app shell is not ported.

The fonts (Inter) are already in `src/ui/deps/fonts` and are platform-independent.

**Collaboration** needs Rust's standard library for each target, a download through rustup
(`rustup target add x86_64-unknown-linux-gnu aarch64-unknown-linux-gnu x86_64-pc-windows-gnu`),
plus a C cross-linker for cargo. That is not approved either. Until then the stub stands in.

## Next steps

1. **GPU window on Linux: run it.** It builds and links; it has not been shown on a screen. Then:
   * detached area windows (D68) as more `platform.window` windows;
   * cursors (X11 cursor font, `wp_cursor_shape_v1`);
   * the refresh rate from XRandR / `wl_output` (now `TDAW_HZ`, default 60);
   * Reduce motion from the desktop's animation setting;
   * window resize from the app (`setContentSize`).
2. **Wayland polish**:
   * decorations (zxdg_decoration_manager_v1 on KDE/wlroots, libdecor on GNOME);
   * key repeat (`wl_keyboard.repeat_info`);
   * output scale (`wl_output.scale` / fractional-scale-v1);
   * wl_data_device clipboard and drag-and-drop.
3. **VST3 on Linux.** The JUCE shim (`src/plugins/fetch-deps.sh`, cmake) is built as
   `libtdaw_pluginhost.so`, and the shim embeds editors with `kPlatformTypeX11EmbedWindowID`.
   AU stays macOS-only.
4. **Parallel render off macOS.** Linux has no audio workgroup, so the workers would run
   SCHED_FIFO at the device thread's priority (`par.zig` is macOS-only now).
5. **Windows.** Port the app shell:
   * `log.zig` (CreateFile), pids/signals, the MCP discovery file, the per-session folder;
   * `%APPDATA%` / `%LOCALAPPDATA%` paths;
   * the plugin sandbox (CreateProcess, file mappings, named events);
   * then WASAPI and the Win32 window, following the plans in their stubs.
6. **Packaging.** An AppImage or Flatpak for Linux (Flatpak's PipeWire portal and
   `org.freedesktop.portal.FileChooser` would replace zenity), and an MSIX or zip for Windows.

## Check on a Linux box

These constants were written from headers without a Linux machine. Verify them first; each is
small to fix:

* `SPA_AUDIO_FORMAT_F32_LE = 0x11b` and the `pw_stream_flags` bits (`pipewire.zig`).
* The Xlib event offsets for LP64 (`x11.zig`).
* The `snd_seq_event_t` layout (28 bytes, checked by a test).
* glibc `posix_spawn_file_actions_t` = 80 bytes and `struct passwd` without the BSD fields (`src/plugins`).
* The scroll direction and size on X11 and Wayland against the macOS feel (`x11.zig`, `wayland.zig`).

The first run should be `zig build test-linux` on a Linux machine, then
`3daw --headless --port 7878` with `TDAW_AUDIO` set to each backend in turn, then `3daw` with
the window, under Wayland and with `TDAW_WINDOW=x11`.
