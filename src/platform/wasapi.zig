//! WASAPI (Windows) — a stub that compiles: `open` reports no device, so the engine runs without
//! one (offline render, MCP) until this is written. Plan (docs/ports/README.md):
//!   CoInitializeEx(MULTITHREADED) → CoCreateInstance(CLSID_MMDeviceEnumerator) →
//!   GetDefaultAudioEndpoint(eRender, eConsole) → Activate(IID_IAudioClient3) →
//!   InitializeSharedAudioStream at the smallest period ≥ buffer_frames (event-driven,
//!   AUDCLNT_STREAMFLAGS_EVENTCALLBACK, float32 stereo via AUTOCONVERTPCM) → IAudioRenderClient
//!   GetBuffer / ReleaseBuffer on a thread registered with AvSetMmThreadCharacteristicsW("Pro Audio").
//!   Capture: the same with eCapture + IAudioCaptureClient, through a ring like PipeWire's.
const std = @import("std");
const audio = @import("audio.zig");

pub const Stream = struct {
    pub fn open(_: std.mem.Allocator, _: audio.Config, _: audio.Callback) audio.Error!*Stream {
        return error.NoAudioDevice;
    }
    pub fn close(_: *Stream) void {}
    pub fn name(_: *const Stream) []const u8 {
        return "WASAPI";
    }
    pub fn bufferFrames(_: *const Stream) u32 {
        return 0;
    }
};
