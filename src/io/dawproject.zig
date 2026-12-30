//! Open `.dawproject` 1.0 XML/ZIP interchange reader & writer (D181).
//!
//! Clean-room standalone implementation (`@import("std")` only) of the open Bitwig / PreSonus
//! DAWproject 1.0 interchange format (`project.xml` + `metadata.xml` inside a standard PKZIP
//! container). Uses uncompressed STORE (method 0) ZIP entries with IEEE CRC-32 so exported
//! `.dawproject` files open directly in Bitwig Studio, Studio One, Cubase, and openDAW with
//! zero external C libraries.
const std = @import("std");

pub const TrackKind = enum {
    audio,
    notes,
    hybrid,
    master,

    pub fn xmlContentType(k: TrackKind) []const u8 {
        return switch (k) {
            .audio => "audio",
            .notes => "notes",
            .hybrid => "hybrid",
            .master => "audio notes",
        };
    }

    pub fn fromXml(content_type: []const u8, role: []const u8) TrackKind {
        if (std.mem.eql(u8, role, "master")) return .master;
        const has_audio = std.mem.indexOf(u8, content_type, "audio") != null;
        const has_notes = std.mem.indexOf(u8, content_type, "notes") != null;
        if (has_audio and has_notes) return .hybrid;
        if (has_notes) return .notes;
        return .audio;
    }
};

pub const EqBandType = enum {
    bell,
    low_shelf,
    high_shelf,
    low_cut,
    high_cut,
    notch,
    band_pass,

    pub fn toXml(t: EqBandType) []const u8 {
        return switch (t) {
            .bell => "bell",
            .low_shelf => "lowShelf",
            .high_shelf => "highShelf",
            .low_cut => "highPass",
            .high_cut => "lowPass",
            .notch => "notch",
            .band_pass => "bandPass",
        };
    }

    pub fn fromXml(s: []const u8) EqBandType {
        if (std.mem.eql(u8, s, "lowShelf")) return .low_shelf;
        if (std.mem.eql(u8, s, "highShelf")) return .high_shelf;
        if (std.mem.eql(u8, s, "highPass") or std.mem.eql(u8, s, "lowCut")) return .low_cut;
        if (std.mem.eql(u8, s, "lowPass") or std.mem.eql(u8, s, "highCut")) return .high_cut;
        if (std.mem.eql(u8, s, "notch")) return .notch;
        if (std.mem.eql(u8, s, "bandPass")) return .band_pass;
        return .bell;
    }
};

pub const EqBand = struct {
    enabled: bool = true,
    band_type: EqBandType = .bell,
    freq: f64 = 1000.0,
    gain: f64 = 0.0,
    q: f64 = 0.707,
};

pub const MidiNote = struct {
    /// Start time in beats relative to the clip start.
    time: f64 = 0.0,
    /// Note duration in beats.
    duration: f64 = 0.5,
    /// MIDI note number `0..127`.
    key: u8 = 60,
    /// Normalized velocity `0.0..1.0`.
    vel: f32 = 0.8,
    /// MIDI channel `0..15`.
    channel: u8 = 0,
};

pub const AudioClip = struct {
    name: []const u8 = "",
    /// Timeline start position in beats.
    time: f64 = 0.0,
    /// Timeline duration in beats.
    duration: f64 = 4.0,
    /// Offset into the source file (seconds or beats depending on clip).
    play_start: f64 = 0.0,
    fade_in: f64 = 0.0,
    fade_out: f64 = 0.0,
    /// Relative or external file path referenced in `<File path="..."/>`.
    file_ref: []const u8 = "",
    sample_rate: u32 = 48000,
    channels: u8 = 2,
};

pub const MidiClip = struct {
    name: []const u8 = "",
    /// Timeline start position in beats.
    time: f64 = 0.0,
    /// Timeline duration in beats.
    duration: f64 = 4.0,
    play_start: f64 = 0.0,
    notes: []const MidiNote = &.{},
};

pub const Track = struct {
    id: []const u8 = "",
    name: []const u8 = "Track",
    /// Hex RGB color string (e.g. `"#ff6b6b"`).
    color: []const u8 = "#4c9bff",
    kind: TrackKind = .audio,
    /// Linear channel gain (`1.0` = 0 dB).
    gain: f32 = 1.0,
    /// Stereo pan in `-1.0 .. 1.0` (`0.0` = center; mapped to DAWproject `0.0 .. 1.0` normalized).
    pan: f32 = 0.0,
    mute: bool = false,
    solo: bool = false,
    audio_clips: []const AudioClip = &.{},
    midi_clips: []const MidiClip = &.{},
    eq_bands: []const EqBand = &.{},
};

pub const DawProject = struct {
    title: []const u8 = "Untitled",
    tempo_bpm: f64 = 120.0,
    time_sig_num: u16 = 4,
    time_sig_den: u16 = 4,
    tracks: []const Track = &.{},
    /// Internal arena set when returned by `parseProjectXml` / `readZip`.
    /// Call `deinit()` to release all parsed memory.
    arena: ?std.heap.ArenaAllocator = null,

    pub fn deinit(self: *DawProject) void {
        if (self.arena) |*a| a.deinit();
        self.arena = null;
        self.tracks = &.{};
    }
};

pub const Error = error{
    InvalidXml,
    InvalidZip,
    UnsupportedCompression,
    CrcMismatch,
    MissingProjectXml,
    OutOfMemory,
};

// ============================================================================
// XML Serialization (`project.xml` and `metadata.xml`)
// ============================================================================

/// Emit well-formed, XML-escaped DAWproject 1.0 `project.xml`.
pub fn writeProjectXml(gpa: std.mem.Allocator, proj: *const DawProject) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.appendSlice(gpa, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try out.appendSlice(gpa, "<Project version=\"1.0\">\n");
    try out.appendSlice(gpa, "  <Application name=\"3DAW\" version=\"0.1\"/>\n");

    // <Transport>
    try out.appendSlice(gpa, "  <Transport>\n");
    try appendFmt(&out, gpa, "    <Tempo max=\"666.0\" min=\"20.0\" unit=\"bpm\" value=\"{d:.4}\"/>\n", .{proj.tempo_bpm});
    try appendFmt(&out, gpa, "    <TimeSignature denominator=\"{d}\" numerator=\"{d}\"/>\n", .{
        @max(@as(u16, 1), proj.time_sig_den),
        @max(@as(u16, 1), proj.time_sig_num),
    });
    try out.appendSlice(gpa, "  </Transport>\n");

    // <Structure>
    try out.appendSlice(gpa, "  <Structure>\n");
    for (proj.tracks, 0..) |tr, ti| {
        var id_buf: [32]u8 = undefined;
        const tid = trackId(tr.id, ti, &id_buf);
        const role: []const u8 = if (tr.kind == .master) "master" else "regular";

        try out.appendSlice(gpa, "    <Track contentType=\"");
        try out.appendSlice(gpa, tr.kind.xmlContentType());
        try out.appendSlice(gpa, "\" id=\"");
        try appendXmlEscaped(&out, gpa, tid);
        try out.appendSlice(gpa, "\" loaded=\"true\" name=\"");
        try appendXmlEscaped(&out, gpa, tr.name);
        if (tr.color.len > 0) {
            try out.appendSlice(gpa, "\" color=\"");
            try appendXmlEscaped(&out, gpa, tr.color);
        }
        try out.appendSlice(gpa, "\">\n");

        try appendFmt(&out, gpa, "      <Channel audioChannels=\"2\" id=\"chan-{d}\" role=\"{s}\">\n", .{ ti + 1, role });
        try appendFmt(&out, gpa, "        <Volume id=\"vol-{d}\" unit=\"linear\" value=\"{d:.6}\"/>\n", .{ ti + 1, tr.gain });
        const norm_pan = std.math.clamp(0.5 + 0.5 * tr.pan, 0.0, 1.0);
        try appendFmt(&out, gpa, "        <Pan id=\"pan-{d}\" unit=\"normalized\" value=\"{d:.6}\"/>\n", .{ ti + 1, norm_pan });
        try appendFmt(&out, gpa, "        <Mute id=\"mute-{d}\" value=\"{s}\"/>\n", .{ ti + 1, if (tr.mute) "true" else "false" });
        try appendFmt(&out, gpa, "        <Solo value=\"{s}\"/>\n", .{if (tr.solo) "true" else "false"});

        if (tr.eq_bands.len > 0) {
            try out.appendSlice(gpa, "        <Devices>\n");
            try appendFmt(&out, gpa, "          <Equalizer deviceName=\"EQ\" deviceRole=\"audioFX\" id=\"eq-{d}\">\n", .{ti + 1});
            for (tr.eq_bands) |band| {
                try appendFmt(
                    &out,
                    gpa,
                    "            <Band enabled=\"{s}\" freq=\"{d:.3}\" gain=\"{d:.3}\" q=\"{d:.4}\" type=\"{s}\"/>\n",
                    .{
                        if (band.enabled) "true" else "false",
                        band.freq,
                        band.gain,
                        band.q,
                        band.band_type.toXml(),
                    },
                );
            }
            try out.appendSlice(gpa, "          </Equalizer>\n");
            try out.appendSlice(gpa, "        </Devices>\n");
        }

        try out.appendSlice(gpa, "      </Channel>\n");
        try out.appendSlice(gpa, "    </Track>\n");
    }
    try out.appendSlice(gpa, "  </Structure>\n");

    // <Arrangement>
    try out.appendSlice(gpa, "  <Arrangement id=\"arr-1\">\n");
    try out.appendSlice(gpa, "    <Lanes timeUnit=\"beats\">\n");
    for (proj.tracks, 0..) |tr, ti| {
        if (tr.audio_clips.len == 0 and tr.midi_clips.len == 0) continue;
        var id_buf: [32]u8 = undefined;
        const tid = trackId(tr.id, ti, &id_buf);

        try appendFmt(&out, gpa, "      <Lanes id=\"lanes-{d}\" track=\"", .{ti + 1});
        try appendXmlEscaped(&out, gpa, tid);
        try out.appendSlice(gpa, "\">\n");
        try out.appendSlice(gpa, "        <Clips>\n");

        for (tr.audio_clips) |clip| {
            try appendFmt(
                &out,
                gpa,
                "          <Clip duration=\"{d:.6}\" fadeInTime=\"{d:.6}\" fadeOutTime=\"{d:.6}\" name=\"",
                .{ clip.duration, clip.fade_in, clip.fade_out },
            );
            try appendXmlEscaped(&out, gpa, clip.name);
            try appendFmt(&out, gpa, "\" playStart=\"{d:.6}\" time=\"{d:.6}\">\n", .{ clip.play_start, clip.time });
            try appendFmt(
                &out,
                gpa,
                "            <Audio channels=\"{d}\" duration=\"{d:.6}\" sampleRate=\"{d}\">\n",
                .{ @max(@as(u8, 1), clip.channels), clip.duration, @max(@as(u32, 1), clip.sample_rate) },
            );
            try out.appendSlice(gpa, "              <File external=\"false\" path=\"");
            try appendXmlEscaped(&out, gpa, clip.file_ref);
            try out.appendSlice(gpa, "\"/>\n");
            try out.appendSlice(gpa, "            </Audio>\n");
            try out.appendSlice(gpa, "          </Clip>\n");
        }

        for (tr.midi_clips) |clip| {
            try appendFmt(&out, gpa, "          <Clip duration=\"{d:.6}\" name=\"", .{clip.duration});
            try appendXmlEscaped(&out, gpa, clip.name);
            try appendFmt(&out, gpa, "\" playStart=\"{d:.6}\" time=\"{d:.6}\">\n", .{ clip.play_start, clip.time });
            try out.appendSlice(gpa, "            <Notes>\n");
            for (clip.notes) |note| {
                try appendFmt(
                    &out,
                    gpa,
                    "              <Note channel=\"{d}\" duration=\"{d:.6}\" key=\"{d}\" time=\"{d:.6}\" vel=\"{d:.4}\"/>\n",
                    .{ note.channel, note.duration, note.key, note.time, note.vel },
                );
            }
            try out.appendSlice(gpa, "            </Notes>\n");
            try out.appendSlice(gpa, "          </Clip>\n");
        }

        try out.appendSlice(gpa, "        </Clips>\n");
        try out.appendSlice(gpa, "      </Lanes>\n");
    }
    try out.appendSlice(gpa, "    </Lanes>\n");
    try out.appendSlice(gpa, "  </Arrangement>\n");
    try out.appendSlice(gpa, "</Project>\n");

    return out.toOwnedSlice(gpa);
}

/// Emit DAWproject `metadata.xml` document.
pub fn writeMetadataXml(gpa: std.mem.Allocator, title: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    try out.appendSlice(gpa, "<MetaData>\n");
    try out.appendSlice(gpa, "  <Title>");
    try appendXmlEscaped(&out, gpa, title);
    try out.appendSlice(gpa, "</Title>\n");
    try out.appendSlice(gpa, "  <Application name=\"3DAW\" version=\"0.1\"/>\n");
    try out.appendSlice(gpa, "</MetaData>\n");
    return out.toOwnedSlice(gpa);
}

fn trackId(existing: []const u8, index: usize, buf: *[32]u8) []const u8 {
    if (existing.len > 0) return existing;
    return std.fmt.bufPrint(buf, "track-{d}", .{index + 1}) catch "track";
}

fn appendFmt(list: *std.ArrayList(u8), gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    var stack_buf: [512]u8 = undefined;
    if (std.fmt.bufPrint(&stack_buf, fmt, args)) |slice| {
        try list.appendSlice(gpa, slice);
    } else |_| {
        const dyn = try std.fmt.allocPrint(gpa, fmt, args);
        defer gpa.free(dyn);
        try list.appendSlice(gpa, dyn);
    }
}

fn appendXmlEscaped(list: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try list.appendSlice(gpa, "&amp;"),
            '<' => try list.appendSlice(gpa, "&lt;"),
            '>' => try list.appendSlice(gpa, "&gt;"),
            '"' => try list.appendSlice(gpa, "&quot;"),
            '\'' => try list.appendSlice(gpa, "&apos;"),
            else => try list.append(gpa, c),
        }
    }
}

// ============================================================================
// Zero-Dependency, Fuzz-Safe XML Parser
// ============================================================================

const XmlAttr = struct {
    name: []const u8,
    raw_value: []const u8,
};

const XmlToken = union(enum) {
    open: struct { name: []const u8, attrs_slice: []const u8, self_closing: bool },
    close: []const u8,
    text: []const u8,
    eof,
};

const XmlScanner = struct {
    src: []const u8,
    pos: usize = 0,

    fn next(s: *XmlScanner) Error!XmlToken {
        while (s.pos < s.src.len) {
            if (s.src[s.pos] == '<') {
                if (s.pos + 1 >= s.src.len) return Error.InvalidXml;

                // Comment <!-- ... -->
                if (std.mem.startsWith(u8, s.src[s.pos..], "<!--")) {
                    const end = std.mem.indexOfPos(u8, s.src, s.pos + 4, "-->") orelse return Error.InvalidXml;
                    s.pos = end + 3;
                    continue;
                }
                // CDATA <![CDATA[ ... ]]>
                if (std.mem.startsWith(u8, s.src[s.pos..], "<![CDATA[")) {
                    const start = s.pos + 9;
                    const end = std.mem.indexOfPos(u8, s.src, start, "]]>") orelse return Error.InvalidXml;
                    s.pos = end + 3;
                    return .{ .text = s.src[start..end] };
                }
                // Processing instruction <? ... ?>
                if (s.src[s.pos + 1] == '?') {
                    const end = std.mem.indexOfPos(u8, s.src, s.pos + 2, "?>") orelse return Error.InvalidXml;
                    s.pos = end + 2;
                    continue;
                }
                // DOCTYPE / declaration <! ... >
                if (s.src[s.pos + 1] == '!') {
                    const end = std.mem.indexOfScalarPos(u8, s.src, s.pos + 2, '>') orelse return Error.InvalidXml;
                    s.pos = end + 1;
                    continue;
                }
                // Closing tag </name>
                if (s.src[s.pos + 1] == '/') {
                    const start = s.pos + 2;
                    const end = std.mem.indexOfScalarPos(u8, s.src, start, '>') orelse return Error.InvalidXml;
                    const name = std.mem.trim(u8, s.src[start..end], " \t\r\n");
                    if (name.len == 0) return Error.InvalidXml;
                    s.pos = end + 1;
                    return .{ .close = name };
                }

                // Opening or self-closing tag <name ...>
                const tag_start = s.pos + 1;
                const tag_end = findTagEnd(s.src, tag_start) orelse return Error.InvalidXml;
                const inner = s.src[tag_start..tag_end];
                s.pos = tag_end + 1;

                var trimmed = std.mem.trimEnd(u8, inner, " \t\r\n");
                var self_closing = false;
                if (trimmed.len > 0 and trimmed[trimmed.len - 1] == '/') {
                    self_closing = true;
                    trimmed = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 1], " \t\r\n");
                }
                if (trimmed.len == 0) return Error.InvalidXml;

                var name_end: usize = 0;
                while (name_end < trimmed.len and !isSpace(trimmed[name_end])) : (name_end += 1) {}
                const name = trimmed[0..name_end];
                if (name.len == 0 or !isValidTagNameStart(name[0])) return Error.InvalidXml;
                const attrs_slice = std.mem.trimStart(u8, trimmed[name_end..], " \t\r\n");
                return .{ .open = .{ .name = name, .attrs_slice = attrs_slice, .self_closing = self_closing } };
            } else {
                const start = s.pos;
                const end = std.mem.indexOfScalarPos(u8, s.src, start, '<') orelse s.src.len;
                s.pos = end;
                return .{ .text = s.src[start..end] };
            }
        }
        return .eof;
    }
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}

fn isValidTagNameStart(c: u8) bool {
    return (c >= 'A' and c <= 'Z') or (c >= 'a' and c <= 'z') or c == '_' or c == ':';
}

/// Find the closing `>` of a tag while ignoring `>` inside single- or double-quoted attribute values.
fn findTagEnd(src: []const u8, start: usize) ?usize {
    var i = start;
    var quote: u8 = 0;
    while (i < src.len) : (i += 1) {
        const c = src[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else {
            if (c == '"' or c == '\'') {
                quote = c;
            } else if (c == '<') {
                return null; // unexpected '<' inside tag
            } else if (c == '>') {
                return i;
            }
        }
    }
    return null;
}

const AttrIter = struct {
    s: []const u8,
    pos: usize = 0,

    fn next(it: *AttrIter) Error!?XmlAttr {
        while (it.pos < it.s.len and isSpace(it.s[it.pos])) : (it.pos += 1) {}
        if (it.pos >= it.s.len) return null;

        const name_start = it.pos;
        while (it.pos < it.s.len and !isSpace(it.s[it.pos]) and it.s[it.pos] != '=') : (it.pos += 1) {}
        const name = it.s[name_start..it.pos];
        if (name.len == 0) return Error.InvalidXml;

        while (it.pos < it.s.len and isSpace(it.s[it.pos])) : (it.pos += 1) {}
        if (it.pos >= it.s.len or it.s[it.pos] != '=') return Error.InvalidXml;
        it.pos += 1;

        while (it.pos < it.s.len and isSpace(it.s[it.pos])) : (it.pos += 1) {}
        if (it.pos >= it.s.len) return Error.InvalidXml;
        const quote = it.s[it.pos];
        if (quote != '"' and quote != '\'') return Error.InvalidXml;
        it.pos += 1;

        const val_start = it.pos;
        while (it.pos < it.s.len and it.s[it.pos] != quote) : (it.pos += 1) {}
        if (it.pos >= it.s.len) return Error.InvalidXml;
        const val = it.s[val_start..it.pos];
        it.pos += 1;
        return .{ .name = name, .raw_value = val };
    }
};

fn getAttrRaw(attrs_slice: []const u8, wanted: []const u8) Error!?[]const u8 {
    var it = AttrIter{ .s = attrs_slice };
    while (try it.next()) |a| {
        if (std.mem.eql(u8, a.name, wanted)) return a.raw_value;
    }
    return null;
}

/// Validates all attribute syntax on a tag so malformed attributes are rejected cleanly.
fn validateAttrs(attrs_slice: []const u8) Error!void {
    var it = AttrIter{ .s = attrs_slice };
    while (try it.next()) |_| {}
}

fn unescapeXml(alloc: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    var i: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            if (std.mem.indexOfScalarPos(u8, raw, i + 1, ';')) |semi| {
                const ent = raw[i + 1 .. semi];
                if (std.mem.eql(u8, ent, "amp")) {
                    try out.append(alloc, '&');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "lt")) {
                    try out.append(alloc, '<');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "gt")) {
                    try out.append(alloc, '>');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "quot")) {
                    try out.append(alloc, '"');
                    i = semi + 1;
                    continue;
                } else if (std.mem.eql(u8, ent, "apos")) {
                    try out.append(alloc, '\'');
                    i = semi + 1;
                    continue;
                } else if (ent.len >= 2 and ent[0] == '#') {
                    const cp_opt: ?u21 = if (ent[1] == 'x' or ent[1] == 'X')
                        std.fmt.parseInt(u21, ent[2..], 16) catch null
                    else
                        std.fmt.parseInt(u21, ent[1..], 10) catch null;
                    if (cp_opt) |cp| {
                        var utf8_buf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(cp, &utf8_buf)) |ulen| {
                            try out.appendSlice(alloc, utf8_buf[0..ulen]);
                            i = semi + 1;
                            continue;
                        } else |_| {}
                    }
                }
            }
        }
        try out.append(alloc, raw[i]);
        i += 1;
    }
    return out.toOwnedSlice(alloc);
}

fn parseF64(s: []const u8, fallback: f64) f64 {
    const v = std.fmt.parseFloat(f64, std.mem.trim(u8, s, " \t\r\n")) catch return fallback;
    return if (std.math.isFinite(v)) v else fallback;
}

fn parseF32(s: []const u8, fallback: f32) f32 {
    const v = std.fmt.parseFloat(f32, std.mem.trim(u8, s, " \t\r\n")) catch return fallback;
    return if (std.math.isFinite(v)) v else fallback;
}

fn parseBool(s: []const u8, fallback: bool) bool {
    const t = std.mem.trim(u8, s, " \t\r\n");
    if (std.mem.eql(u8, t, "true") or std.mem.eql(u8, t, "1")) return true;
    if (std.mem.eql(u8, t, "false") or std.mem.eql(u8, t, "0")) return false;
    return fallback;
}

const TrackBuilder = struct {
    id: []const u8 = "",
    name: []const u8 = "Track",
    color: []const u8 = "#4c9bff",
    kind: TrackKind = .audio,
    gain: f32 = 1.0,
    pan: f32 = 0.0,
    mute: bool = false,
    solo: bool = false,
    audio_clips: std.ArrayList(AudioClip) = .empty,
    midi_clips: std.ArrayList(MidiClip) = .empty,
    eq_bands: std.ArrayList(EqBand) = .empty,
};

const PendingClip = struct {
    name: []const u8 = "",
    time: f64 = 0.0,
    duration: f64 = 4.0,
    play_start: f64 = 0.0,
    fade_in: f64 = 0.0,
    fade_out: f64 = 0.0,
    is_audio: bool = false,
    is_midi: bool = false,
    file_ref: []const u8 = "",
    sample_rate: u32 = 48000,
    channels: u8 = 2,
    notes: std.ArrayList(MidiNote) = .empty,
};

/// Parse DAWproject 1.0 `project.xml` into a `DawProject`.
/// Caller owns the returned project and must call `proj.deinit()`.
pub fn parseProjectXml(gpa: std.mem.Allocator, xml: []const u8) Error!DawProject {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    var proj: DawProject = .{};
    var tracks: std.ArrayList(TrackBuilder) = .empty;
    var tag_stack: std.ArrayList([]const u8) = .empty;

    var saw_project_root = false;
    var closed_project_root = false;
    var in_transport = false;
    var in_structure = false;
    var in_arrangement = false;
    var cur_track_idx: ?usize = null;
    var cur_eq_active = false;
    var cur_lane_track_idx: ?usize = null;
    var cur_clip: ?PendingClip = null;
    var in_notes = false;

    var sc = XmlScanner{ .src = xml };
    while (true) {
        const tok = try sc.next();
        switch (tok) {
            .eof => break,
            .text => {},
            .open => |tag| {
                try validateAttrs(tag.attrs_slice);

                if (!saw_project_root) {
                    if (!std.mem.eql(u8, tag.name, "Project")) return Error.InvalidXml;
                    saw_project_root = true;
                } else if (closed_project_root) {
                    return Error.InvalidXml;
                }

                if (!tag.self_closing) {
                    if (tag_stack.items.len >= 128) return Error.InvalidXml; // fuzz depth guard
                    try tag_stack.append(alloc, tag.name);
                }

                if (std.mem.eql(u8, tag.name, "Transport")) {
                    if (!tag.self_closing) in_transport = true;
                } else if (std.mem.eql(u8, tag.name, "Tempo") and in_transport) {
                    if (try getAttrRaw(tag.attrs_slice, "value")) |v| {
                        const bpm = parseF64(v, 120.0);
                        if (bpm > 0.0 and bpm <= 2000.0) proj.tempo_bpm = bpm;
                    }
                } else if (std.mem.eql(u8, tag.name, "TimeSignature") and in_transport) {
                    if (try getAttrRaw(tag.attrs_slice, "numerator")) |v| {
                        const n = std.fmt.parseInt(u16, std.mem.trim(u8, v, " \t\r\n"), 10) catch 4;
                        if (n >= 1 and n <= 64) proj.time_sig_num = n;
                    }
                    if (try getAttrRaw(tag.attrs_slice, "denominator")) |v| {
                        const d = std.fmt.parseInt(u16, std.mem.trim(u8, v, " \t\r\n"), 10) catch 4;
                        if (d >= 1 and d <= 64) proj.time_sig_den = d;
                    }
                } else if (std.mem.eql(u8, tag.name, "Structure")) {
                    if (!tag.self_closing) in_structure = true;
                } else if (std.mem.eql(u8, tag.name, "Track") and in_structure) {
                    var tb: TrackBuilder = .{};
                    if (try getAttrRaw(tag.attrs_slice, "id")) |v| tb.id = try unescapeXml(alloc, v);
                    if (try getAttrRaw(tag.attrs_slice, "name")) |v| tb.name = try unescapeXml(alloc, v);
                    if (try getAttrRaw(tag.attrs_slice, "color")) |v| tb.color = try unescapeXml(alloc, v);
                    const ct = (try getAttrRaw(tag.attrs_slice, "contentType")) orelse "audio";
                    tb.kind = TrackKind.fromXml(ct, "");
                    try tracks.append(alloc, tb);
                    if (!tag.self_closing) cur_track_idx = tracks.items.len - 1;
                } else if (std.mem.eql(u8, tag.name, "Channel") and cur_track_idx != null) {
                    if (try getAttrRaw(tag.attrs_slice, "role")) |role| {
                        if (std.mem.eql(u8, role, "master")) {
                            tracks.items[cur_track_idx.?].kind = .master;
                        }
                    }
                } else if (std.mem.eql(u8, tag.name, "Volume") and cur_track_idx != null) {
                    if (try getAttrRaw(tag.attrs_slice, "value")) |v| {
                        const raw = parseF32(v, 1.0);
                        const unit = (try getAttrRaw(tag.attrs_slice, "unit")) orelse "linear";
                        if (std.mem.eql(u8, unit, "decibel")) {
                            tracks.items[cur_track_idx.?].gain = std.math.pow(f32, 10.0, raw / 20.0);
                        } else {
                            tracks.items[cur_track_idx.?].gain = raw;
                        }
                    }
                } else if (std.mem.eql(u8, tag.name, "Pan") and cur_track_idx != null) {
                    if (try getAttrRaw(tag.attrs_slice, "value")) |v| {
                        const raw = parseF32(v, 0.5);
                        const unit = (try getAttrRaw(tag.attrs_slice, "unit")) orelse "normalized";
                        if (std.mem.eql(u8, unit, "normalized")) {
                            tracks.items[cur_track_idx.?].pan = std.math.clamp(2.0 * raw - 1.0, -1.0, 1.0);
                        } else {
                            tracks.items[cur_track_idx.?].pan = std.math.clamp(raw, -1.0, 1.0);
                        }
                    }
                } else if (std.mem.eql(u8, tag.name, "Mute") and cur_track_idx != null) {
                    if (try getAttrRaw(tag.attrs_slice, "value")) |v| {
                        tracks.items[cur_track_idx.?].mute = parseBool(v, false);
                    }
                } else if (std.mem.eql(u8, tag.name, "Solo") and cur_track_idx != null) {
                    if (try getAttrRaw(tag.attrs_slice, "value")) |v| {
                        tracks.items[cur_track_idx.?].solo = parseBool(v, false);
                    }
                } else if (std.mem.eql(u8, tag.name, "Equalizer") and cur_track_idx != null) {
                    if (!tag.self_closing) cur_eq_active = true;
                } else if (std.mem.eql(u8, tag.name, "Band") and cur_eq_active and cur_track_idx != null) {
                    var band: EqBand = .{};
                    if (try getAttrRaw(tag.attrs_slice, "enabled")) |v| band.enabled = parseBool(v, true);
                    if (try getAttrRaw(tag.attrs_slice, "freq")) |v| band.freq = parseF64(v, 1000.0);
                    if (try getAttrRaw(tag.attrs_slice, "gain")) |v| band.gain = parseF64(v, 0.0);
                    if (try getAttrRaw(tag.attrs_slice, "q")) |v| band.q = parseF64(v, 0.707);
                    if (try getAttrRaw(tag.attrs_slice, "type")) |v| band.band_type = EqBandType.fromXml(v);
                    try tracks.items[cur_track_idx.?].eq_bands.append(alloc, band);
                } else if (std.mem.eql(u8, tag.name, "Arrangement")) {
                    if (!tag.self_closing) in_arrangement = true;
                } else if (std.mem.eql(u8, tag.name, "Lanes") and in_arrangement) {
                    if (try getAttrRaw(tag.attrs_slice, "track")) |raw_tid| {
                        const tid = try unescapeXml(alloc, raw_tid);
                        cur_lane_track_idx = findTrackById(tracks.items, tid);
                    }
                } else if (std.mem.eql(u8, tag.name, "Clip") and in_arrangement and cur_lane_track_idx != null) {
                    var pc: PendingClip = .{};
                    if (try getAttrRaw(tag.attrs_slice, "name")) |v| pc.name = try unescapeXml(alloc, v);
                    if (try getAttrRaw(tag.attrs_slice, "time")) |v| pc.time = parseF64(v, 0.0);
                    if (try getAttrRaw(tag.attrs_slice, "duration")) |v| pc.duration = parseF64(v, 4.0);
                    if (try getAttrRaw(tag.attrs_slice, "playStart")) |v| pc.play_start = parseF64(v, 0.0);
                    if (try getAttrRaw(tag.attrs_slice, "fadeInTime")) |v| pc.fade_in = parseF64(v, 0.0);
                    if (try getAttrRaw(tag.attrs_slice, "fadeOutTime")) |v| pc.fade_out = parseF64(v, 0.0);
                    if (!tag.self_closing) {
                        cur_clip = pc;
                    }
                } else if (std.mem.eql(u8, tag.name, "Audio") and cur_clip != null) {
                    var pc = &cur_clip.?;
                    pc.is_audio = true;
                    if (try getAttrRaw(tag.attrs_slice, "sampleRate")) |v| {
                        pc.sample_rate = std.fmt.parseInt(u32, std.mem.trim(u8, v, " \t\r\n"), 10) catch 48000;
                    }
                    if (try getAttrRaw(tag.attrs_slice, "channels")) |v| {
                        pc.channels = std.fmt.parseInt(u8, std.mem.trim(u8, v, " \t\r\n"), 10) catch 2;
                    }
                } else if (std.mem.eql(u8, tag.name, "File") and cur_clip != null) {
                    if (try getAttrRaw(tag.attrs_slice, "path")) |v| {
                        cur_clip.?.file_ref = try unescapeXml(alloc, v);
                        cur_clip.?.is_audio = true;
                    }
                } else if (std.mem.eql(u8, tag.name, "Notes") and cur_clip != null) {
                    cur_clip.?.is_midi = true;
                    if (!tag.self_closing) in_notes = true;
                } else if (std.mem.eql(u8, tag.name, "Note") and in_notes and cur_clip != null) {
                    var note: MidiNote = .{};
                    if (try getAttrRaw(tag.attrs_slice, "time")) |v| note.time = parseF64(v, 0.0);
                    if (try getAttrRaw(tag.attrs_slice, "duration")) |v| note.duration = parseF64(v, 0.5);
                    if (try getAttrRaw(tag.attrs_slice, "key")) |v| {
                        const k = std.fmt.parseInt(u8, std.mem.trim(u8, v, " \t\r\n"), 10) catch 60;
                        note.key = @min(k, 127);
                    }
                    if (try getAttrRaw(tag.attrs_slice, "vel")) |v| {
                        note.vel = std.math.clamp(parseF32(v, 0.8), 0.0, 1.0);
                    }
                    if (try getAttrRaw(tag.attrs_slice, "channel")) |v| {
                        const ch = std.fmt.parseInt(u8, std.mem.trim(u8, v, " \t\r\n"), 10) catch 0;
                        note.channel = @min(ch, 15);
                    }
                    try cur_clip.?.notes.append(alloc, note);
                }
            },
            .close => |name| {
                if (tag_stack.items.len == 0) return Error.InvalidXml;
                const expected = tag_stack.pop().?;
                if (!std.mem.eql(u8, expected, name)) return Error.InvalidXml;

                if (std.mem.eql(u8, name, "Project")) {
                    closed_project_root = true;
                } else if (std.mem.eql(u8, name, "Transport")) {
                    in_transport = false;
                } else if (std.mem.eql(u8, name, "Structure")) {
                    in_structure = false;
                } else if (std.mem.eql(u8, name, "Track")) {
                    cur_track_idx = null;
                    cur_eq_active = false;
                } else if (std.mem.eql(u8, name, "Equalizer")) {
                    cur_eq_active = false;
                } else if (std.mem.eql(u8, name, "Arrangement")) {
                    in_arrangement = false;
                    cur_lane_track_idx = null;
                } else if (std.mem.eql(u8, name, "Notes")) {
                    in_notes = false;
                } else if (std.mem.eql(u8, name, "Clip")) {
                    if (cur_clip) |*pc| {
                        if (cur_lane_track_idx) |ti| {
                            if (pc.is_audio) {
                                try tracks.items[ti].audio_clips.append(alloc, .{
                                    .name = pc.name,
                                    .time = pc.time,
                                    .duration = pc.duration,
                                    .play_start = pc.play_start,
                                    .fade_in = pc.fade_in,
                                    .fade_out = pc.fade_out,
                                    .file_ref = pc.file_ref,
                                    .sample_rate = pc.sample_rate,
                                    .channels = pc.channels,
                                });
                            } else if (pc.is_midi or pc.notes.items.len > 0) {
                                try tracks.items[ti].midi_clips.append(alloc, .{
                                    .name = pc.name,
                                    .time = pc.time,
                                    .duration = pc.duration,
                                    .play_start = pc.play_start,
                                    .notes = pc.notes.items,
                                });
                            }
                        }
                    }
                    cur_clip = null;
                    in_notes = false;
                } else if (std.mem.eql(u8, name, "Lanes")) {
                    cur_lane_track_idx = null;
                }
            },
        }
    }

    if (!saw_project_root or tag_stack.items.len != 0) return Error.InvalidXml;

    // Finalize immutable Track slice inside the project's arena.
    const out_tracks = try alloc.alloc(Track, tracks.items.len);
    for (tracks.items, 0..) |tb, i| {
        out_tracks[i] = .{
            .id = tb.id,
            .name = tb.name,
            .color = tb.color,
            .kind = tb.kind,
            .gain = tb.gain,
            .pan = tb.pan,
            .mute = tb.mute,
            .solo = tb.solo,
            .audio_clips = tb.audio_clips.items,
            .midi_clips = tb.midi_clips.items,
            .eq_bands = tb.eq_bands.items,
        };
    }

    proj.tracks = out_tracks;
    proj.arena = arena;
    return proj;
}

fn findTrackById(tracks: []const TrackBuilder, tid: []const u8) ?usize {
    for (tracks, 0..) |tr, i| {
        if (std.mem.eql(u8, tr.id, tid)) return i;
    }
    return null;
}

fn parseMetadataTitle(alloc: std.mem.Allocator, xml: []const u8) ?[]const u8 {
    var sc = XmlScanner{ .src = xml };
    var in_title = false;
    while (true) {
        const tok = sc.next() catch return null;
        switch (tok) {
            .eof => break,
            .open => |tag| {
                if (std.mem.eql(u8, tag.name, "Title") and !tag.self_closing) in_title = true;
            },
            .text => |txt| {
                if (in_title) return unescapeXml(alloc, txt) catch null;
            },
            .close => |name| {
                if (std.mem.eql(u8, name, "Title")) return null;
            },
        }
    }
    return null;
}

// ============================================================================
// Uncompressed PKZIP (STORE, Method 0) Container with IEEE CRC-32
// ============================================================================

const ZipEntry = struct {
    name: []const u8,
    data: []const u8,
    crc32: u32,
    local_offset: u32,
};

/// Package `metadata.xml` and `project.xml` into a standard uncompressed `.dawproject` ZIP archive.
pub fn writeZip(gpa: std.mem.Allocator, proj: *const DawProject, meta_title: []const u8) ![]u8 {
    const title = if (meta_title.len > 0) meta_title else proj.title;
    const meta_xml = try writeMetadataXml(gpa, title);
    defer gpa.free(meta_xml);
    const proj_xml = try writeProjectXml(gpa, proj);
    defer gpa.free(proj_xml);

    var entries = [_]ZipEntry{
        .{ .name = "metadata.xml", .data = meta_xml, .crc32 = crc32(meta_xml), .local_offset = 0 },
        .{ .name = "project.xml", .data = proj_xml, .crc32 = crc32(proj_xml), .local_offset = 0 },
    };

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);

    // 1. Local File Headers + Uncompressed Data (STORE, method 0)
    for (&entries) |*e| {
        e.local_offset = @intCast(buf.items.len);
        const name_len: u16 = @intCast(e.name.len);
        const data_len: u32 = @intCast(e.data.len);

        try buf.appendSlice(gpa, "PK\x03\x04");
        try appendU16(&buf, gpa, 20); // version needed to extract (2.0)
        try appendU16(&buf, gpa, 0x0800); // UTF-8 filename flag
        try appendU16(&buf, gpa, 0); // compression method: 0 = STORE
        try appendU16(&buf, gpa, 0); // mod time
        try appendU16(&buf, gpa, 0); // mod date
        try appendU32(&buf, gpa, e.crc32);
        try appendU32(&buf, gpa, data_len); // compressed size
        try appendU32(&buf, gpa, data_len); // uncompressed size
        try appendU16(&buf, gpa, name_len);
        try appendU16(&buf, gpa, 0); // extra field length
        try buf.appendSlice(gpa, e.name);
        try buf.appendSlice(gpa, e.data);
    }

    // 2. Central Directory Headers
    const cd_offset: u32 = @intCast(buf.items.len);
    for (entries) |e| {
        const name_len: u16 = @intCast(e.name.len);
        const data_len: u32 = @intCast(e.data.len);

        try buf.appendSlice(gpa, "PK\x01\x02");
        try appendU16(&buf, gpa, 20); // version made by
        try appendU16(&buf, gpa, 20); // version needed
        try appendU16(&buf, gpa, 0x0800); // UTF-8 filename flag
        try appendU16(&buf, gpa, 0); // compression method: STORE
        try appendU16(&buf, gpa, 0); // mod time
        try appendU16(&buf, gpa, 0); // mod date
        try appendU32(&buf, gpa, e.crc32);
        try appendU32(&buf, gpa, data_len);
        try appendU32(&buf, gpa, data_len);
        try appendU16(&buf, gpa, name_len);
        try appendU16(&buf, gpa, 0); // extra len
        try appendU16(&buf, gpa, 0); // comment len
        try appendU16(&buf, gpa, 0); // disk number start
        try appendU16(&buf, gpa, 0); // internal file attrs
        try appendU32(&buf, gpa, 0); // external file attrs
        try appendU32(&buf, gpa, e.local_offset);
        try buf.appendSlice(gpa, e.name);
    }
    const cd_size: u32 = @intCast(buf.items.len - cd_offset);

    // 3. End of Central Directory Record (EOCD)
    const n_entries: u16 = @intCast(entries.len);
    try buf.appendSlice(gpa, "PK\x05\x06");
    try appendU16(&buf, gpa, 0); // disk number
    try appendU16(&buf, gpa, 0); // disk with central dir
    try appendU16(&buf, gpa, n_entries);
    try appendU16(&buf, gpa, n_entries);
    try appendU32(&buf, gpa, cd_size);
    try appendU32(&buf, gpa, cd_offset);
    try appendU16(&buf, gpa, 0); // comment length

    return buf.toOwnedSlice(gpa);
}

/// Read and verify a `.dawproject` ZIP archive (STORE entries with CRC-32 verification),
/// extracting `project.xml` (and `metadata.xml` title if present).
pub fn readZip(gpa: std.mem.Allocator, bytes: []const u8) Error!DawProject {
    if (bytes.len < 22) return Error.InvalidZip;

    // Locate EOCD record (PK\x05\x06) scanning backward within max 65535-byte comment window.
    const max_back = @min(bytes.len - 22, 65535);
    const min_eocd = bytes.len - 22 - max_back;
    var eocd_pos: ?usize = null;
    var p: usize = bytes.len - 22;
    while (true) {
        if (std.mem.eql(u8, bytes[p .. p + 4], "PK\x05\x06")) {
            const comment_len = readU16(bytes, p + 20);
            if (p + 22 + comment_len == bytes.len) {
                eocd_pos = p;
                break;
            }
        }
        if (p == min_eocd) break;
        p -= 1;
    }

    const eocd = eocd_pos orelse return Error.InvalidZip;
    const total_entries = readU16(bytes, eocd + 10);
    const cd_size: usize = readU32(bytes, eocd + 12);
    const cd_offset: usize = readU32(bytes, eocd + 16);

    if (cd_offset > eocd or cd_size > eocd - cd_offset) return Error.InvalidZip;

    var project_xml: ?[]const u8 = null;
    var metadata_xml: ?[]const u8 = null;

    var cd_pos = cd_offset;
    const cd_end = cd_offset + cd_size;
    var idx: usize = 0;
    while (idx < total_entries) : (idx += 1) {
        if (cd_pos + 46 > cd_end) return Error.InvalidZip;
        if (!std.mem.eql(u8, bytes[cd_pos .. cd_pos + 4], "PK\x01\x02")) return Error.InvalidZip;

        const method = readU16(bytes, cd_pos + 10);
        const expected_crc = readU32(bytes, cd_pos + 16);
        const comp_size: usize = readU32(bytes, cd_pos + 20);
        const uncomp_size: usize = readU32(bytes, cd_pos + 24);
        const name_len: usize = readU16(bytes, cd_pos + 28);
        const extra_len: usize = readU16(bytes, cd_pos + 30);
        const comment_len: usize = readU16(bytes, cd_pos + 32);
        const local_off: usize = readU32(bytes, cd_pos + 42);

        const entry_hdr_end = cd_pos + 46 + name_len + extra_len + comment_len;
        if (entry_hdr_end > cd_end) return Error.InvalidZip;
        const name = bytes[cd_pos + 46 .. cd_pos + 46 + name_len];
        cd_pos = entry_hdr_end;

        // Validate Local File Header (PK\x03\x04)
        if (local_off + 30 > cd_offset) return Error.InvalidZip;
        if (!std.mem.eql(u8, bytes[local_off .. local_off + 4], "PK\x03\x04")) return Error.InvalidZip;
        const l_name_len: usize = readU16(bytes, local_off + 26);
        const l_extra_len: usize = readU16(bytes, local_off + 28);
        const data_start = local_off + 30 + l_name_len + l_extra_len;
        if (data_start > cd_offset or comp_size > cd_offset - data_start) return Error.InvalidZip;

        if (method != 0) return Error.UnsupportedCompression;
        if (comp_size != uncomp_size) return Error.InvalidZip;

        const payload = bytes[data_start .. data_start + comp_size];
        if (crc32(payload) != expected_crc) return Error.CrcMismatch;

        if (std.mem.eql(u8, name, "project.xml")) {
            project_xml = payload;
        } else if (std.mem.eql(u8, name, "metadata.xml")) {
            metadata_xml = payload;
        }
    }

    const pxml = project_xml orelse return Error.MissingProjectXml;
    var proj = try parseProjectXml(gpa, pxml);
    errdefer proj.deinit();

    if (metadata_xml) |mxml| {
        if (proj.arena) |*a| {
            if (parseMetadataTitle(a.allocator(), mxml)) |t| {
                proj.title = t;
            }
        }
    }

    return proj;
}

fn crc32(data: []const u8) u32 {
    return std.hash.Crc32.hash(data);
}

fn appendU16(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, v, .little);
    try buf.appendSlice(gpa, &b);
}

fn appendU32(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .little);
    try buf.appendSlice(gpa, &b);
}

fn readU16(bytes: []const u8, off: usize) u16 {
    return std.mem.readInt(u16, bytes[off..][0..2], .little);
}

fn readU32(bytes: []const u8, off: usize) u32 {
    return std.mem.readInt(u32, bytes[off..][0..4], .little);
}

// ============================================================================
// Unit Tests
// ============================================================================

const testing = std.testing;

fn sampleProject() DawProject {
    const eq_bands = &[_]EqBand{
        .{ .enabled = true, .band_type = .low_cut, .freq = 45.0, .gain = 0.0, .q = 0.707 },
        .{ .enabled = true, .band_type = .bell, .freq = 1250.0, .gain = -3.25, .q = 2.1 },
        .{ .enabled = false, .band_type = .high_shelf, .freq = 9500.0, .gain = 2.5, .q = 0.707 },
    };
    const audio_clips = &[_]AudioClip{
        .{
            .name = "Kick & Hat <Main> \"A\"",
            .time = 0.0,
            .duration = 8.0,
            .play_start = 0.25,
            .fade_in = 0.015,
            .fade_out = 0.025,
            .file_ref = "audio/drums & perc.wav",
            .sample_rate = 48000,
            .channels = 2,
        },
    };
    const notes = &[_]MidiNote{
        .{ .time = 0.0, .duration = 1.0, .key = 60, .vel = 0.85, .channel = 0 },
        .{ .time = 1.0, .duration = 0.5, .key = 64, .vel = 0.72, .channel = 0 },
        .{ .time = 2.0, .duration = 1.5, .key = 67, .vel = 0.90, .channel = 1 },
    };
    const midi_clips = &[_]MidiClip{
        .{
            .name = "Chord <Intro>",
            .time = 4.0,
            .duration = 4.0,
            .play_start = 0.0,
            .notes = notes,
        },
    };
    const tracks = &[_]Track{
        .{
            .id = "trk-drums",
            .name = "Drums & Percussion",
            .color = "#ff6b6b",
            .kind = .audio,
            .gain = 0.85,
            .pan = -0.25,
            .mute = false,
            .solo = true,
            .audio_clips = audio_clips,
            .eq_bands = eq_bands,
        },
        .{
            .id = "trk-synth",
            .name = "Lead <Synth> \"1\"",
            .color = "#4c9bff",
            .kind = .notes,
            .gain = 1.0,
            .pan = 0.4,
            .mute = true,
            .solo = false,
            .midi_clips = midi_clips,
        },
    };

    return .{
        .title = "Session <1> & Mix \"Final\"",
        .tempo_bpm = 128.5,
        .time_sig_num = 7,
        .time_sig_den = 8,
        .tracks = tracks,
    };
}

test "dawproject: full XML round-trip with tracks, clips, MIDI notes, EQ bands, and escaping" {
    const gpa = testing.allocator;
    const src = sampleProject();

    const xml = try writeProjectXml(gpa, &src);
    defer gpa.free(xml);

    // Verify escaping appeared in raw XML
    try testing.expect(std.mem.indexOf(u8, xml, "&amp;") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "&lt;") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "&gt;") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "&quot;") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "<Project version=\"1.0\">") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "<Equalizer ") != null);
    try testing.expect(std.mem.indexOf(u8, xml, "<Notes>") != null);

    var parsed = try parseProjectXml(gpa, xml);
    defer parsed.deinit();

    try testing.expectApproxEqAbs(@as(f64, 128.5), parsed.tempo_bpm, 1e-3);
    try testing.expectEqual(@as(u16, 7), parsed.time_sig_num);
    try testing.expectEqual(@as(u16, 8), parsed.time_sig_den);
    try testing.expectEqual(@as(usize, 2), parsed.tracks.len);

    // Track 0: audio + EQ
    const t0 = parsed.tracks[0];
    try testing.expectEqualStrings("Drums & Percussion", t0.name);
    try testing.expectEqualStrings("#ff6b6b", t0.color);
    try testing.expectEqual(TrackKind.audio, t0.kind);
    try testing.expectApproxEqAbs(@as(f32, 0.85), t0.gain, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -0.25), t0.pan, 1e-4);
    try testing.expectEqual(false, t0.mute);
    try testing.expectEqual(true, t0.solo);

    try testing.expectEqual(@as(usize, 3), t0.eq_bands.len);
    try testing.expectEqual(EqBandType.low_cut, t0.eq_bands[0].band_type);
    try testing.expectApproxEqAbs(@as(f64, 45.0), t0.eq_bands[0].freq, 1e-2);
    try testing.expectEqual(EqBandType.bell, t0.eq_bands[1].band_type);
    try testing.expectApproxEqAbs(@as(f64, -3.25), t0.eq_bands[1].gain, 1e-2);
    try testing.expectApproxEqAbs(@as(f64, 2.1), t0.eq_bands[1].q, 1e-3);
    try testing.expectEqual(false, t0.eq_bands[2].enabled);
    try testing.expectEqual(EqBandType.high_shelf, t0.eq_bands[2].band_type);

    try testing.expectEqual(@as(usize, 1), t0.audio_clips.len);
    const ac = t0.audio_clips[0];
    try testing.expectEqualStrings("Kick & Hat <Main> \"A\"", ac.name);
    try testing.expectEqualStrings("audio/drums & perc.wav", ac.file_ref);
    try testing.expectApproxEqAbs(@as(f64, 8.0), ac.duration, 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 0.25), ac.play_start, 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 0.015), ac.fade_in, 1e-4);
    try testing.expectApproxEqAbs(@as(f64, 0.025), ac.fade_out, 1e-4);

    // Track 1: MIDI + notes
    const t1 = parsed.tracks[1];
    try testing.expectEqualStrings("Lead <Synth> \"1\"", t1.name);
    try testing.expectEqual(TrackKind.notes, t1.kind);
    try testing.expectApproxEqAbs(@as(f32, 0.4), t1.pan, 1e-4);
    try testing.expectEqual(true, t1.mute);
    try testing.expectEqual(false, t1.solo);
    try testing.expectEqual(@as(usize, 1), t1.midi_clips.len);
    const mc = t1.midi_clips[0];
    try testing.expectEqualStrings("Chord <Intro>", mc.name);
    try testing.expectApproxEqAbs(@as(f64, 4.0), mc.time, 1e-4);
    try testing.expectEqual(@as(usize, 3), mc.notes.len);
    try testing.expectEqual(@as(u8, 60), mc.notes[0].key);
    try testing.expectApproxEqAbs(@as(f32, 0.85), mc.notes[0].vel, 1e-3);
    try testing.expectEqual(@as(u8, 64), mc.notes[1].key);
    try testing.expectEqual(@as(u8, 67), mc.notes[2].key);
    try testing.expectEqual(@as(u8, 1), mc.notes[2].channel);
}

test "dawproject: full .dawproject ZIP round-trip with PK header and CRC-32" {
    const gpa = testing.allocator;
    const src = sampleProject();

    const zip_bytes = try writeZip(gpa, &src, src.title);
    defer gpa.free(zip_bytes);

    // Verify PK\x03\x04 local file header magic
    try testing.expect(zip_bytes.len > 64);
    try testing.expectEqualStrings("PK\x03\x04", zip_bytes[0..4]);
    try testing.expect(std.mem.indexOf(u8, zip_bytes, "metadata.xml") != null);
    try testing.expect(std.mem.indexOf(u8, zip_bytes, "project.xml") != null);

    var parsed = try readZip(gpa, zip_bytes);
    defer parsed.deinit();

    try testing.expectEqualStrings("Session <1> & Mix \"Final\"", parsed.title);
    try testing.expectApproxEqAbs(@as(f64, 128.5), parsed.tempo_bpm, 1e-3);
    try testing.expectEqual(@as(usize, 2), parsed.tracks.len);
    try testing.expectEqualStrings("Drums & Percussion", parsed.tracks[0].name);
    try testing.expectEqual(@as(usize, 3), parsed.tracks[1].midi_clips[0].notes.len);

    // Flip one byte inside project.xml payload and confirm CRC-32 rejection
    const corrupted = try gpa.dupe(u8, zip_bytes);
    defer gpa.free(corrupted);
    const pxml_pos = std.mem.indexOf(u8, corrupted, "<Project version=\"1.0\">").?;
    corrupted[pxml_pos + 1] ^= 0x01;
    try testing.expectError(Error.CrcMismatch, readZip(gpa, corrupted));
}

test "dawproject: malformed XML and ZIP inputs are rejected safely without panicking" {
    const gpa = testing.allocator;

    const bad_xmls = [_][]const u8{
        "",
        "not xml at all",
        "<NotProject></NotProject>",
        "<Project version=\"1.0\"><Transport>",
        "<Project version=\"1.0\"><Track name=\"unclosed></Project>",
        "<Project version=\"1.0\"><Transport></Structure></Project>",
        "<Project version=\"1.0\"><!-- unclosed comment",
        "<Project version=\"1.0\"><Track badattr/></Project>",
    };
    for (bad_xmls) |bad| {
        try testing.expectError(Error.InvalidXml, parseProjectXml(gpa, bad));
    }

    const bad_zips = [_][]const u8{
        "",
        "PK\x03\x04truncated",
        "012345678901234567890123456789",
        "PK\x05\x06\x00\x00\x00\x00\x01\x00\x01\x00\xff\xff\xff\xff\x00\x00\x00\x00\x00\x00",
    };
    for (bad_zips) |bad| {
        try testing.expectError(Error.InvalidZip, readZip(gpa, bad));
    }
}
