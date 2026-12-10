//! src/platform — the OS layer of the Linux and Windows ports (D66, docs/ports/README.md).
//! macOS is the reference and keeps its own code paths (CoreAudio in src/engine, CoreMIDI in
//! src/engine/coremidi.zig, Cocoa in src/ui/objc.zig and src/plugins/editor_cocoa.zig); these
//! interfaces have the same shape so the app picks one per target:
//!
//!   * `audio`  — output (+ input) stream driving the engine: PipeWire, then ALSA; WASAPI (stub)
//!   * `alsa`   — also the sequencer API for MIDI input (src/engine/midi_in.zig)
//!   * `window` — app window + events + native handles for a GPU surface: Wayland, X11; Win32 (stub)
//!   * `x11`    — also plugin editor windows (CLAP / VST3 X11 embedding)
//!   * `files`  — zenity / kdialog dialogs and reveal-in-file-manager
//!   * `file_dialog` — the app's file dialog API (open / save; native or a test stub)
//!   * `dl`     — dlopen tables: nothing here needs an SDK or headers to build
pub const dl = @import("dl.zig");
pub const audio = @import("audio.zig");
pub const alsa = @import("alsa.zig");
pub const pipewire = @import("pipewire.zig");
pub const wasapi = @import("wasapi.zig");
pub const window = @import("window.zig");
pub const x11 = @import("x11.zig");
pub const wayland = @import("wayland.zig");
pub const win32 = @import("win32.zig");
pub const files = @import("files.zig");
/// File dialogs every "choose a file" place uses (save as, open, export, import, pick files).
pub const file_dialog = @import("file_dialog.zig");

test {
    _ = dl;
    _ = audio;
    _ = window;
    _ = files;
    _ = file_dialog;
    _ = pipewire;
    _ = alsa;
    _ = x11;
    _ = wayland;
    // On Linux, analyse every backend (a cross-compiled test binary must contain them all).
    if (@import("builtin").os.tag == .linux) {
        _ = &alsa.Stream.open;
        _ = &pipewire.Stream.open;
        _ = &x11.Window.create;
        _ = &x11.Embed.create;
        _ = &wayland.Window.create;
        _ = &window.Window.create;
        _ = &audio.open;
        _ = &files.dialog;
        _ = &files.reveal;
    }
}
