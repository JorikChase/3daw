//! src/io — WAV read/write, MediaStore, project folder save/load (WS-A for M1).
//! `summary.zig` (waveform/spectral summaries, D49) is owned by the UI workstream.
const std = @import("std");
pub const core = @import("core");

pub const wav = @import("wav.zig");
pub const media = @import("media.zig");
pub const project_file = @import("project_file.zig");
pub const summary = @import("summary.zig");
pub const als = @import("als.zig");
pub const smf = @import("smf.zig");
pub const patterns = @import("patterns"); // D94: its own module (shared with ui), tests in test-patterns
pub const inst_preset = @import("inst_preset.zig");
pub const specimen_file = @import("specimen_file.zig");
pub const als_write = @import("als_write.zig");
pub const cfb = @import("cfb.zig");
pub const aaf_store = @import("aaf_store.zig");
pub const aaf = @import("aaf.zig");
/// D111: AIFF and FLAC writers (render dialog).
pub const pcm_out = @import("pcm_out.zig");
pub const mp3 = @import("mp3.zig");
/// D120: find missing media again (fingerprints, folder search, matching).
pub const media_search = @import("media_search.zig");
/// Read-only plug-in check for Live sets (docs/plugcheck.md).
pub const plugcheck = @import("plugcheck.zig");
pub const plugcheck_cli = @import("plugcheck_cli.zig");
/// D181: Open .dawproject 1.0 XML/ZIP interchange reader & writer.
pub const dawproject = @import("dawproject.zig");

pub const MediaStore = media.MediaStore;
pub const Buffer = media.Buffer;

test {
    _ = wav;
    _ = media_search;
    _ = media;
    _ = project_file;
    _ = summary;
    _ = als;
    _ = als.plug;
    _ = als.plug.builtin;
    _ = @import("als_shaperbox.zig");
    _ = @import("als_kirchhoff.zig");
    _ = smf;
    _ = inst_preset;
    _ = specimen_file;
    _ = als_write;
    _ = cfb;
    _ = aaf_store;
    _ = aaf;
    _ = pcm_out;
    _ = mp3;
    _ = plugcheck;
    _ = plugcheck_cli;
    _ = dawproject;
}
