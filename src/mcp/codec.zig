//! Reflection over `core.Command`: tool names, JSON input schemas, JSON -> Command decoding and
//! Command/Project -> JSON encoding. Everything is derived from the Zig types at comptime, so a new
//! `Command` variant (or a new field) becomes an MCP tool with a correct schema automatically.
//!
//! Naming rule: the variant tag is split on `_`; the first word that is a known noun
//! (`track`, `clip`, `device`, `eq`, `plugin`, `shape`, `lane`) becomes the namespace and the
//! remaining words the verb. Variants without a noun live in `project_`. A few names are fixed by
//! hand in `name_overrides`. Names match `^[a-zA-Z0-9_-]{1,128}$` (Claude API).
//!   add_track -> track_add, set_track_gain -> track_set_gain, move_clip -> clip_move,
//!   set_eq_band -> eq_set_band, set_tempo -> project_set_tempo, add_plugin -> plugin_add,
//!   set_shape -> shape_set, add_shaper_lane -> lane_add (override), set_clip_fades -> clip_set_fades.
//!
//! `core.project.Shape` is special-cased on the wire: `points` carries only the used points
//! (2..32) and `n` is implied by its length.
const std = @import("std");
const core = @import("core");

const Command = core.Command;
const Name = core.Name;
const Stringify = std.json.Stringify;

pub const nouns = [_][]const u8{ "track", "clip", "device", "eq", "plugin", "shape", "lane", "modulator", "route", "note", "instrument", "playlist", "scene", "locator" };

/// Variant tag -> tool name where the noun rule reads badly (every lane is a shaper lane).
const name_overrides = .{
    .{ "add_shaper_lane", "lane_add" },
    // docs/export.md: the low-level command (the media is rendered first); `bounce_in_place`
    // is the tool that renders and applies it
    .{ "apply_bounce", "bounce_apply" },
    // M4 mixer
    .{ "set_send", "send_set" },
    .{ "remove_send", "send_remove" },
    // M3: automation lanes/points are their own nouns (not shaper lanes)
    .{ "add_auto_lane", "auto_lane_add" },
    .{ "set_auto_lane_on", "auto_lane_set_on" },
    .{ "remove_auto_lane", "auto_lane_remove" },
    .{ "add_auto_point", "auto_point_add" },
    .{ "move_auto_point", "auto_point_move" },
    .{ "remove_auto_point", "auto_point_remove" },
    .{ "set_auto_bend", "auto_set_bend" },
    .{ "add_auto_points", "auto_points_add" },
    .{ "edit_auto_points", "auto_points_edit" },
    .{ "remove_auto_points", "auto_points_remove" },
    .{ "set_auto_shape", "auto_point_set_shape" },
    .{ "add_loop_takes", "takes_add_loop" },
    .{ "flatten_takes", "takes_flatten" },
    // D75 Session view
    .{ "add_session_clip", "session_clip_add" },
    .{ "set_launch_quant", "session_set_quant" },
    .{ "capture_session", "session_capture_spans" },
    .{ "set_macro_value", "macro_set" },
    // M4 MIDI: MIDI clips are their own noun (not audio clips)
    .{ "add_midi_clip", "midi_clip_add" },
    .{ "move_midi_clip", "midi_clip_move" },
    .{ "trim_midi_clip", "midi_clip_trim" },
    .{ "rename_midi_clip", "midi_clip_rename" },
    .{ "set_midi_clip_mute", "midi_clip_set_mute" },
    .{ "remove_midi_clip", "midi_clip_remove" },
    // M4 stretch
    .{ "add_warp_marker", "warp_marker_add" },
    .{ "move_warp_marker", "warp_marker_move" },
    .{ "remove_warp_marker", "warp_marker_remove" },
    // Live's crossfader on Main (docs/live-gaps.md)
    .{ "set_crossfader", "crossfader_set" },
    // M5 FX
    .{ "set_fx_param", "fx_set_param" },
    .{ "set_sidechain", "fx_set_sidechain" },
    .{ "add_goodizer", "goodizer_add" },
    // M5 MIDI: batch note commands
    .{ "add_notes", "notes_add" },
    .{ "edit_notes", "notes_edit" },
    .{ "remove_notes", "notes_remove" },
    .{ "quantize_notes", "notes_quantize" },
    .{ "legato_notes", "notes_legato" },
    // MIDI depth (docs/ux/midi-depth.md)
    .{ "humanize_notes", "notes_humanize" },
    .{ "glue_notes", "notes_glue" },
    .{ "split_notes", "notes_split" },
    .{ "strum_notes", "notes_strum" },
    .{ "arpeggiate_notes", "notes_arpeggiate" },
    .{ "set_note_curve", "note_set_curve" },
    .{ "set_notes_mute", "notes_set_mute" },
    // ---- D93 playful notes
    .{ "transform_notes", "notes_transform" },
    .{ "pattern_edit", "pattern_edit" },
    // ---- Shaper modules (D62)
    .{ "add_shaper_module", "shaper_module_add" },
    .{ "move_shaper_module", "shaper_module_move" },
    .{ "set_shaper_param", "shaper_param_set" },
    .{ "set_shape_preset", "shape_preset_set" },
    .{ "set_shape_input", "shape_input_set" },
    // ---- Linked clips + playlists (D69, A54): playlist_* come from the noun rule
    .{ "add_gain_point", "gain_point_add" },
    .{ "move_gain_point", "gain_point_move" },
    .{ "remove_gain_point", "gain_point_remove" },
    .{ "clear_gain_points", "gain_points_clear" },
    .{ "add_transient", "transient_add" },
    .{ "move_transient", "transient_move" },
    .{ "remove_transient", "transient_remove" },
    // ---- D192 tool blocks (docs/timeline-tools.md)
    .{ "add_block", "block_add" },
    .{ "set_block", "block_set" },
    .{ "set_block_shape", "block_set_shape" },
    .{ "set_block_on", "block_set_on" },
    .{ "split_block", "block_split" },
    .{ "duplicate_block", "block_duplicate" },
    .{ "remove_block", "block_remove" },
    .{ "loop_blocks", "blocks_loop" },
    .{ "blocks_range", "blocks_range" },
    .{ "edit_curve", "curve_edit" }, // D198
    .{ "set_station_curve", "station_set_curve" }, // D194
    // ---- Native instruments (docs/instruments.md)
    .{ "add_zone", "zone_add" },
    .{ "edit_zone", "zone_edit" },
    .{ "remove_zone", "zone_remove" },
    .{ "add_pad", "pad_add" },
    .{ "set_pad", "pad_set" },
    .{ "set_pad_param", "pad_param_set" },
    .{ "remove_pad", "pad_remove" },
    .{ "swap_pads", "pads_swap" },
    .{ "clear_pad", "pad_clear" },
    .{ "specimen_slot", "specimen_slot" }, // D142 Specimen Lab snapshot slots
    // ---- Tune graph notes (D82)
    .{ "add_tune_note", "tune_note_add" },
    .{ "set_tune_note", "tune_note_set" },
    .{ "remove_tune_note", "tune_note_remove" },
    .{ "split_tune_note", "tune_note_split" },
    .{ "clear_tune_notes", "tune_notes_clear" },
};

/// M5 MIDI: a slice payload other than a string (batch note commands).
fn isListSlice(comptime T: type) bool {
    return T != []const u8 and @typeInfo(T) == .pointer and @typeInfo(T).pointer.size == .slice;
}

pub fn commandToolName(comptime field: []const u8) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        for (name_overrides) |o| if (std.mem.eql(u8, o[0], field)) break :blk o[1];
        var words: [16][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, field, '_');
        while (it.next()) |w| {
            words[n] = w;
            n += 1;
        }
        var noun_i: ?usize = null;
        outer: for (words[0..n], 0..) |w, i| {
            for (nouns) |nn| if (std.mem.eql(u8, w, nn)) {
                noun_i = i;
                break :outer;
            };
        }
        var out: []const u8 = "project_" ++ field;
        if (noun_i) |k| {
            var verb: []const u8 = "";
            for (words[0..n], 0..) |w, i| {
                if (i == k) continue;
                verb = if (verb.len == 0) w else verb ++ "_" ++ w;
            }
            if (verb.len == 0) verb = "set";
            out = words[k] ++ "_" ++ verb;
        }
        const final: [out.len]u8 = out[0..out.len].*;
        break :blk &final;
    };
}

pub const CommandTool = struct { tool: []const u8, field: []const u8 };

pub const command_tools: [@typeInfo(Command).@"union".fields.len]CommandTool = blk: {
    const fields = @typeInfo(Command).@"union".fields;
    var arr: [fields.len]CommandTool = undefined;
    for (fields, 0..) |f, i| arr[i] = .{ .tool = commandToolName(f.name), .field = f.name };
    break :blk arr;
};

pub fn isCommandTool(name: []const u8) bool {
    for (command_tools) |t| if (std.mem.eql(u8, t.tool, name)) return true;
    return false;
}

// ------------------------------------------------------------------ decoding

pub const DecodeError = error{ MissingField, UnknownField, WrongType, OutOfRange, BadEnum, NameTooLong, OutOfMemory };

/// Where a decode error happened (last field name visited), for the tool error message.
/// `arena` (M5 MIDI): where list payloads are decoded; they live as long as the request JSON.
pub const Diag = struct { field: []const u8 = "", arena: ?std.mem.Allocator = null };

/// Decodes `args` for command tool `name`. Returns null if `name` is not a command tool.
pub fn decodeCommand(name: []const u8, args: std.json.Value, diag: *Diag) DecodeError!?Command {
    inline for (@typeInfo(Command).@"union".fields) |f| {
        if (std.mem.eql(u8, name, comptime commandToolName(f.name))) {
            return @unionInit(Command, f.name, try decodeValue(f.type, args, diag));
        }
    }
    return null;
}

const Shape = core.project.Shape;
const ShapePoint = core.project.ShapePoint;

fn decodeShape(v: std.json.Value, diag: *Diag) DecodeError!Shape {
    if (v != .object) return error.WrongType;
    var out: Shape = .{};
    var it = v.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        diag.field = k;
        const x = e.value_ptr.*;
        if (std.mem.eql(u8, k, "target")) {
            out.target = try decodeValue(core.project.ShapeTarget, x, diag);
        } else if (std.mem.eql(u8, k, "rate")) {
            out.rate = try decodeValue(core.project.ShapeRate, x, diag);
        } else if (std.mem.eql(u8, k, "free_hz")) {
            out.free_hz = try decodeValue(f32, x, diag);
        } else if (std.mem.eql(u8, k, "depth")) {
            out.depth = try decodeValue(f32, x, diag);
        } else if (std.mem.eql(u8, k, "phase")) {
            out.phase = try decodeValue(f32, x, diag);
        } else if (std.mem.eql(u8, k, "points")) {
            if (x != .array) return error.WrongType;
            const items = x.array.items;
            if (items.len < 2 or items.len > core.project.max_shape_points) return error.OutOfRange;
            for (items, 0..) |item, i| out.points[i] = try decodeValue(ShapePoint, item, diag);
            out.n = @intCast(items.len);
        } else if (std.mem.eql(u8, k, "src")) {
            out.src = try decodeValue(core.curves.Source, x, diag);
        } else if (std.mem.eql(u8, k, "wave")) {
            out.wave = try decodeValue(core.curves.Wave, x, diag);
        } else if (std.mem.eql(u8, k, "sp")) {
            if (x != .array) return error.WrongType;
            if (x.array.items.len > out.sp.len) return error.OutOfRange;
            for (x.array.items, 0..) |item, i| out.sp[i] = try decodeValue(f32, item, diag);
        } else if (std.mem.eql(u8, k, "input")) {
            out.input = try decodeValue(core.Id, x, diag);
        } else if (std.mem.eql(u8, k, "p")) {
            // D62 module params (real values); omitted or all 0 = the target's defaults
            if (x != .array) return error.WrongType;
            if (x.array.items.len > core.project.module_params) return error.OutOfRange;
            for (x.array.items, 0..) |item, i| out.p[i] = try decodeValue(f32, item, diag);
        } else if (std.mem.eql(u8, k, "n")) {
            // accepted for symmetry with project_get; must match the points sent
            _ = try decodeValue(u8, x, diag);
        } else return error.UnknownField;
    }
    if (v.object.get("points") == null) { // D198: a source writes its own points
        if (v.object.get("sp") == null) for (core.curves.params(out.src), 0..) |q, i| {
            out.sp[i] = q.def;
        };
        core.curves.bake(&out);
    }
    if (v.object.get("n")) |nv| {
        diag.field = "n";
        if ((try decodeValue(u8, nv, diag)) != out.n) return error.OutOfRange;
    }
    return out;
}

fn writeShape(s: *Stringify, sh: Shape) Stringify.Error!void {
    try s.beginObject();
    inline for (.{ "target", "rate", "free_hz", "depth", "phase", "n" }) |f| {
        try s.objectField(f);
        try writeValue(s, @field(sh, f));
    }
    try s.objectField("points");
    try s.beginArray();
    for (sh.points[0..@min(sh.n, core.project.max_shape_points)]) |pt| try writeValue(s, pt);
    try s.endArray();
    try s.objectField("p");
    try s.beginArray();
    for (sh.p) |v| try writeValue(s, v);
    try s.endArray();
    try s.objectField("input");
    try writeValue(s, sh.input);
    if (sh.src != .drawn) {
        try s.objectField("src");
        try writeValue(s, sh.src);
        try s.objectField("wave");
        try writeValue(s, sh.wave);
        try s.objectField("sp");
        try s.beginArray();
        for (sh.sp) |v| try writeValue(s, v);
        try s.endArray();
    }
    try s.endObject();
}

pub fn decodeValue(comptime T: type, v: std.json.Value, diag: *Diag) DecodeError!T {
    if (T == Shape) return decodeShape(v, diag);
    if (T == []const u8) return if (v == .string) v.string else error.WrongType; // borrowed from the parsed JSON
    if (comptime isListSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        if (v != .array) return error.WrongType;
        if (v.array.items.len > core.project.max_batch_notes) return error.OutOfRange;
        const a = diag.arena orelse return error.OutOfMemory;
        const out = try a.alloc(E, v.array.items.len);
        const field = diag.field;
        for (out, v.array.items) |*o, item| o.* = try decodeValue(E, item, diag);
        diag.field = field;
        return out;
    }
    if (T == Name) {
        if (v != .string) return error.WrongType;
        if (v.string.len > @as(Name, .{}).buf.len) return error.NameTooLong;
        return Name.from(v.string);
    }
    switch (@typeInfo(T)) {
        .bool => return if (v == .bool) v.bool else error.WrongType,
        .int => return switch (v) {
            .integer => |i| std.math.cast(T, i) orelse error.OutOfRange,
            .float => |x| if (@floor(x) == x and x >= @as(f64, @floatFromInt(std.math.minInt(T))) and x <= @as(f64, @floatFromInt(std.math.maxInt(T))))
                @intFromFloat(x)
            else
                error.OutOfRange,
            .number_string => |s| std.fmt.parseInt(T, s, 10) catch error.OutOfRange,
            else => error.WrongType,
        },
        .float => return switch (v) {
            .integer => |i| @floatFromInt(i),
            .float => |x| @floatCast(x),
            .number_string => |s| std.fmt.parseFloat(T, s) catch error.WrongType,
            else => error.WrongType,
        },
        .@"enum" => {
            if (v != .string) return error.WrongType;
            return std.meta.stringToEnum(T, v.string) orelse error.BadEnum;
        },
        .optional => |o| return if (v == .null) null else try decodeValue(o.child, v, diag),
        .array => |a| {
            if (v != .array or v.array.items.len != a.len) return error.WrongType;
            var out: T = undefined;
            for (&out, v.array.items) |*o, item| o.* = try decodeValue(a.child, item, diag);
            return out;
        },
        .@"struct" => |s| {
            // `null` and `[]` (what some clients send for "no arguments") count as `{}`
            const empty: std.json.Value = .{ .object = .empty };
            const obj = (if (v == .null or (v == .array and v.array.items.len == 0)) empty else v);
            if (obj != .object) return error.WrongType;
            var it = obj.object.iterator();
            while (it.next()) |e| {
                const known = inline for (s.fields) |f| {
                    if (std.mem.eql(u8, f.name, e.key_ptr.*)) break true;
                } else false;
                if (!known) {
                    diag.field = e.key_ptr.*;
                    return error.UnknownField;
                }
            }
            var out: T = undefined;
            inline for (s.fields) |f| {
                diag.field = f.name;
                if (obj.object.get(f.name)) |fv| {
                    @field(out, f.name) = try decodeValue(f.type, fv, diag);
                } else if (comptime f.defaultValue()) |d| {
                    @field(out, f.name) = d;
                } else if (@typeInfo(f.type) == .optional) {
                    @field(out, f.name) = null;
                } else return error.MissingField;
            }
            return out;
        },
        else => @compileError("mcp codec: unsupported command field type " ++ @typeName(T)),
    }
}

/// Partial update: overwrite only the struct fields present in `v` (an object), keep the rest.
pub fn mergeValue(comptime T: type, dst: *T, v: std.json.Value, diag: *Diag) DecodeError!void {
    if (v == .null or (v == .array and v.array.items.len == 0)) return;
    if (v != .object) return error.WrongType;
    var it = v.object.iterator();
    while (it.next()) |e| {
        diag.field = e.key_ptr.*;
        inline for (@typeInfo(T).@"struct".fields) |f| {
            if (std.mem.eql(u8, f.name, e.key_ptr.*)) {
                @field(dst, f.name) = try decodeValue(f.type, e.value_ptr.*, diag);
                break;
            }
        } else return error.UnknownField;
    }
}

// Partial fields on the wire: only `set_eq_band.value` in M1 (merged over Host.eqBand on the UI
// thread). Every other defaulted field belongs to a create command (add_track, add_clip,
// add_device) or is ignored for its target (set_view_mode.id with target=global).

// ------------------------------------------------------------------ encoding

fn isArrayList(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasField(T, "items") and @hasField(T, "capacity");
}

/// Generic JSON writer for core types: Name -> string, enums -> tag name, optionals -> null,
/// ArrayLists -> arrays of their items, structs -> objects.
pub fn writeValue(s: *Stringify, value: anytype) Stringify.Error!void {
    const T = @TypeOf(value);
    if (T == Name) return s.write(value.slice());
    if (T == Shape) return writeShape(s, value);
    if (comptime isListSlice(T)) {
        try s.beginArray();
        for (value) |item| try writeValue(s, item);
        return s.endArray();
    }
    if (comptime isArrayList(T)) {
        try s.beginArray();
        for (value.items) |item| try writeValue(s, item);
        return s.endArray();
    }
    switch (@typeInfo(T)) {
        .optional => return if (value) |x| writeValue(s, x) else s.write(null),
        .@"enum" => return s.write(@tagName(value)),
        .array => {
            try s.beginArray();
            for (value) |item| try writeValue(s, item);
            return s.endArray();
        },
        .@"struct" => |st| {
            try s.beginObject();
            inline for (st.fields) |f| {
                try s.objectField(f.name);
                try writeValue(s, @field(value, f.name));
            }
            return s.endObject();
        },
        .@"union" => {
            try s.beginObject();
            switch (value) {
                inline else => |payload, tag| {
                    try s.objectField(@tagName(tag));
                    try writeValue(s, payload);
                },
            }
            return s.endObject();
        },
        else => return s.write(value),
    }
}

/// Writes a command's arguments as the JSON object its tool accepts.
pub fn writeCommandArgs(s: *Stringify, cmd: Command) Stringify.Error!void {
    switch (cmd) {
        inline else => |payload| try writeValue(s, payload),
    }
}

pub fn commandName(cmd: Command) []const u8 {
    return switch (cmd) {
        inline else => |_, tag| comptime commandToolName(@tagName(tag)),
    };
}

/// Read-only JSON snapshot of a project (schema `3daw.project/0`). Hosts can implement
/// `Host.projectJson` with this one call.
pub fn writeProjectJson(s: *Stringify, p: *const core.Project) Stringify.Error!void {
    try s.beginObject();
    try s.objectField("schema");
    try s.write("3daw.project/0");
    try s.objectField("ticks_per_quarter");
    try s.write(core.time.ticks_per_quarter);
    inline for (@typeInfo(core.Project).@"struct".fields) |f| {
        if (comptime std.mem.eql(u8, f.name, "next_id")) continue;
        try s.objectField(f.name);
        try writeValue(s, @field(p, f.name));
    }
    try s.endObject();
}

// ------------------------------------------------------------------ JSON schema

fn fieldDescription(comptime name: []const u8) ?[]const u8 {
    const table = .{
        .{ "start", "Timeline position in ticks (705600 per quarter note)." },
        .{ "length", "Length in ticks (705600 per quarter note), > 0." },
        .{ "offset", "Audio clips: offset into the media in sample frames. MIDI clips: ticks into the note content." },
        .{ "tick", "Position in ticks (705600 per quarter note), >= 0. Notes: relative to the MIDI clip's content origin." },
        .{ "key", "MIDI key 0..127 (60 = middle C)." },
        .{ "velocity", "Note velocity, 0 < v <= 1." },
        .{ "note", "Note id (from note_add's `created`)." },
        .{ "bend", "Per-note pitch offset in semitones, -48..48 (CLAP tuning / MPE pitch bend)." },
        .{ "pressure", "Per-note pressure 0..1." },
        .{ "timbre", "Per-note timbre 0..1, rest 0.5 (MPE CC74 / CLAP brightness)." },
        .{ "origin", "Leave empty (set by .als import: the Live device element kept in the project)." },
        .{ "uid", "Plugin id from plugin_list (VST3 class id, AU type:subtype:manufacturer, CLAP id). instrument_set: empty removes the instrument." },
        .{ "track", "Track id (from project_get or track.add's `created`)." },
        .{ "clip", "Clip id." },
        .{ "device", "Device id (from device.add's `created`)." },
        .{ "media", "Media id (from media_import)." },
        .{ "db", "Gain in dB, -150..24." },
        .{ "pan", "Pan, -1 (left) .. 1 (right)." },
        .{ "width", "Stereo width 0..2: 0 = mono, 1 = 100 % (unchanged), 2 = 200 %." },
        .{ "color", "0xRRGGBB as an integer." },
        .{ "index", "Position in the list; omitted = append." },
        .{ "band", "EQ band index, 0..23." },
        .{ "bpm", "Tempo, 20..999 BPM." },
        .{ "on", "true / false." },
        .{ "value", "Partial update (EQ band / EQ config): only the fields you send change; the others keep their current values." },
        .{ "freq_hz", "10..30000 Hz." },
        .{ "gain_db", "-30..30 dB." },
        .{ "q", "0.01..40." },
        .{ "slope_db", "Cut slope dB/oct, 6..96, multiple of 6." },
        .{ "mode", "View mode; null = inherit." },
        .{ "id", "Track or clip id for target track/clip; ignored for global." },
        .{ "notes", "notes_add: the new notes; other notes_* tools: note ids." },
        .{ "points", "Per-note curve points: t = fraction of the note 0..1 (ascending), v = semitones -48..48 (pitch) or 0..1 (pressure, slide); at most 8, none clears." },
        .{ "release", "Note-off velocity 0..1; null keeps it." },
        .{ "chance", "Live's per-note Chance: probability 0..1 that the note plays on a pass; null keeps it." },
        .{ "vel_range", "Live's per-note Velocity Range -1..1: each pass plays a velocity between velocity and velocity + vel_range; null keeps it." },
        .{ "swing", "0..1: every second grid step lands later by swing x half a step." },
        .{ "rate", "Arpeggio step in ticks (705600 per quarter)." },
        .{ "gate", "Arpeggio note length as a fraction of the rate, 0 < gate <= 1." },
        .{ "edits", "Absolute new tick/length/key/velocity per note id, applied together." },
        .{ "grid", "Grid in ticks (705600 = 1/4, 176400 = 1/16), song time." },
        .{ "strength", "0..1: how far notes move toward the grid. Optional (1)." },
        .{ "ends", "Also quantise note ends. Optional (false)." },
    };
    inline for (table) |e| if (comptime std.mem.eql(u8, e[0], name)) return e[1];
    return null;
}

fn writeType(s: *Stringify, comptime base: []const u8, nullable: bool) !void {
    try s.objectField("type");
    if (nullable) try s.write(.{ base, "null" }) else try s.write(base);
}

/// JSON Schema (draft 2020-12 subset) for a command field type.
pub fn writeSchema(s: *Stringify, comptime T: type, nullable: bool, desc: ?[]const u8) Stringify.Error!void {
    try s.beginObject();
    if (desc) |d| {
        try s.objectField("description");
        try s.write(d);
    }
    if (T == []const u8) {
        try writeType(s, "string", nullable);
        return s.endObject();
    }
    if (comptime isListSlice(T)) {
        try writeType(s, "array", nullable);
        try s.objectField("items");
        try writeSchema(s, @typeInfo(T).pointer.child, false, null);
        try s.objectField("minItems");
        try s.write(1);
        try s.objectField("maxItems");
        try s.write(core.project.max_batch_notes);
        return s.endObject();
    }
    if (T == Name) {
        try writeType(s, "string", nullable);
        try s.objectField("maxLength");
        try s.write(@as(Name, .{}).buf.len);
        return s.endObject();
    }
    if (T == Shape) {
        try writeType(s, "object", nullable);
        try s.objectField("properties");
        try s.beginObject();
        try s.objectField("target");
        try writeSchema(s, core.project.ShapeTarget, false, "What the shape moves. Optional (volume).");
        try s.objectField("rate");
        try writeSchema(s, core.project.ShapeRate, false, "Cycle length (tempo-synced), or `free` to use free_hz. Optional (quarter).");
        try s.objectField("free_hz");
        try writeSchema(s, f32, false, "Cycle rate in Hz when rate = free, 0..200. Optional (1).");
        try s.objectField("depth");
        try writeSchema(s, f32, false, "0..1 amount. Optional (1).");
        try s.objectField("phase");
        try writeSchema(s, f32, false, "Cycle offset 0..1 (exclusive). Optional (0).");
        try s.objectField("n");
        try writeSchema(s, u8, false, "Optional; must equal the number of points.");
        try s.objectField("input");
        try writeSchema(s, core.Id, false, "D63: id of a shaper lane / module, LFO modulator or automation lane that drives this curve instead of its points (0 = own curve). Optional (0).");
        try s.objectField("p");
        try s.beginObject();
        try writeType(s, "array", false);
        try s.objectField("description");
        try s.write("D62 module params, real values: time [Range 0..3 choice], width [Max width 1..4, Output dB], drive [Drive dB, Curve 0..3, Output dB, Mix 0..1], crush [Bits 1..16, Downsample 1..64, Anti-alias 0/1, Mix], liquid [Mode 0 chorus/1 flanger/2 phaser, Feedback -0.95..0.95, Mix, Spread], pitch [Range st 1..24, Snap 0/1, Grain ms 20..100, Mix], noise [Level dB -60..12, Colour 0..1, Stereo 0..1, Follow 0..1]. Optional (the target's defaults).");
        try s.objectField("items");
        try writeSchema(s, f32, false, null);
        try s.objectField("maxItems");
        try s.write(core.project.module_params);
        try s.endObject();
        try s.objectField("src");
        try writeSchema(s, core.curves.Source, false, "D198 where the points come from: drawn, or lfo | envelope | random, which write them from `wave` and `sp`. Optional (drawn).");
        try s.objectField("wave");
        try writeSchema(s, core.curves.Wave, false, "Wave of src = lfo. Optional (sine).");
        try s.objectField("sp");
        try s.beginObject();
        try writeType(s, "array", false);
        try s.objectField("description");
        try s.write("Settings of src: lfo [Shape 0.02..0.98], envelope [Attack, Decay, Sustain, Release 0..1], random [Steps 2..30, Seed 0..999, Glide 0/1]. Optional (defaults).");
        try s.objectField("items");
        try writeSchema(s, f32, false, null);
        try s.objectField("maxItems");
        try s.write(4);
        try s.endObject();
        try s.objectField("points");
        try s.beginObject();
        try writeType(s, "array", false);
        try s.objectField("description");
        try s.write("Breakpoints in cycle order: x 0..1 (non-decreasing), y 0..1, bend -1..1 (curve of the segment ending here), seg = type of that segment (curve | s_curve | step | hold | smooth), tan = slope of a smooth curve here (-1..1 = -90..90 degrees, 2 = automatic). Optional (flat at 1).");
        try s.objectField("items");
        try writeSchema(s, ShapePoint, false, null);
        try s.objectField("minItems");
        try s.write(2);
        try s.objectField("maxItems");
        try s.write(core.project.max_shape_points);
        try s.endObject();
        try s.endObject();
        try s.objectField("required");
        try s.beginArray();
        try s.endArray();
        try s.objectField("additionalProperties");
        try s.write(false);
        return s.endObject();
    }
    switch (@typeInfo(T)) {
        .bool => try writeType(s, "boolean", nullable),
        .int => |i| {
            try writeType(s, "integer", nullable);
            if (i.bits <= 32) {
                try s.objectField("minimum");
                try s.write(std.math.minInt(T));
                try s.objectField("maximum");
                try s.write(std.math.maxInt(T));
            } else if (i.signedness == .unsigned) {
                try s.objectField("minimum");
                try s.write(0);
            }
        },
        .float => try writeType(s, "number", nullable),
        .@"enum" => |e| {
            try writeType(s, "string", nullable);
            try s.objectField("enum");
            try s.beginArray();
            inline for (e.fields) |f| try s.write(f.name);
            if (nullable) try s.write(null);
            try s.endArray();
        },
        // struct fields unwrap optionals before recursing (see .@"struct" below)
        .optional => @compileError("mcp codec: nested optional " ++ @typeName(T)),
        .array => |a| {
            try writeType(s, "array", nullable);
            try s.objectField("items");
            try writeSchema(s, a.child, false, null);
            try s.objectField("minItems");
            try s.write(a.len);
            try s.objectField("maxItems");
            try s.write(a.len);
        },
        .@"struct" => |st| {
            try writeType(s, "object", nullable);
            try s.objectField("properties");
            try s.beginObject();
            inline for (st.fields) |f| {
                try s.objectField(f.name);
                const opt = @typeInfo(f.type) == .optional;
                const Inner = if (opt) @typeInfo(f.type).optional.child else f.type;
                // a struct may document its fields with `pub const docs = .{ .field = "..." }`
                var d: ?[]const u8 = comptime if (@hasDecl(T, "docs") and @hasField(@TypeOf(T.docs), f.name)) @field(T.docs, f.name) else fieldDescription(f.name);
                if (comptime f.defaultValue() != null and @typeInfo(f.type) != .optional) {
                    // keep schema compact: defaults are listed in the description instead of `default`
                    d = d orelse "Optional.";
                }
                try writeSchema(s, Inner, opt, d);
            }
            try s.endObject();
            try s.objectField("required");
            try s.beginArray();
            inline for (st.fields) |f| {
                if (comptime f.defaultValue() == null and @typeInfo(f.type) != .optional) try s.write(f.name);
            }
            try s.endArray();
            try s.objectField("additionalProperties");
            try s.write(false);
        },
        else => @compileError("mcp codec: unsupported schema type " ++ @typeName(T)),
    }
    return s.endObject();
}

// ------------------------------------------------------------------ tests

const testing = std.testing;

/// A non-default sample value for every type a Command can contain.
fn sample(comptime T: type, comptime salt: u32) T {
    if (T == Name) return Name.from("n" ++ std.fmt.comptimePrint("{d}", .{salt}));
    if (comptime isListSlice(T)) {
        const E = @typeInfo(T).pointer.child;
        const S = struct {
            const v = [_]E{ sample(E, salt), sample(E, salt + 7) };
        };
        return &S.v;
    }
    if (T == Shape) {
        var sh: Shape = .{ .target = .time, .rate = .free, .free_hz = 2.5, .depth = 0.5, .phase = 0.25, .n = 3 + salt % 5 };
        for (sh.points[0..sh.n], 0..) |*pt, i| pt.* = .{ .x = @as(f32, @floatFromInt(i)) / 8, .y = 0.5, .bend = -0.5 };
        return sh;
    }
    return switch (@typeInfo(T)) {
        .bool => true,
        .int => @intCast(@min(std.math.maxInt(T), 3 + salt)),
        .float => @as(T, 1.5) + @as(T, @floatFromInt(salt)),
        .@"enum" => |e| @enumFromInt(e.fields[e.fields.len - 1].value),
        .optional => |o| sample(o.child, salt),
        .array => |a| blk: {
            var out: T = undefined;
            inline for (0..a.len) |i| out[i] = sample(a.child, salt + @as(u32, @intCast(i)));
            break :blk out;
        },
        .@"struct" => |st| blk: {
            var out: T = undefined;
            inline for (st.fields, 0..) |f, i| @field(out, f.name) = sample(f.type, salt + i);
            break :blk out;
        },
        else => @compileError("no sample for " ++ @typeName(T)),
    };
}

fn deepEql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    if (T == Name) return std.mem.eql(u8, a.slice(), b.slice());
    if (T == Shape) return a.target == b.target and a.rate == b.rate and a.free_hz == b.free_hz and a.depth == b.depth and
        a.phase == b.phase and a.n == b.n and std.mem.eql(u8, std.mem.sliceAsBytes(a.points[0..a.n]), std.mem.sliceAsBytes(b.points[0..b.n]));
    if (comptime isListSlice(T)) {
        if (a.len != b.len) return false;
        for (a, b) |x, y| if (!deepEql(x, y)) return false;
        return true;
    }
    return switch (@typeInfo(T)) {
        .optional => if (a) |x| (if (b) |y| deepEql(x, y) else false) else b == null,
        .array => for (a, b) |x, y| {
            if (!deepEql(x, y)) break false;
        } else true,
        .@"struct" => |st| inline for (st.fields) |f| {
            if (!deepEql(@field(a, f.name), @field(b, f.name))) break false;
        } else true,
        .@"union" => switch (a) {
            inline else => |pa, tag| if (std.meta.activeTag(b) != tag) false else deepEql(pa, @field(b, @tagName(tag))),
        },
        else => std.meta.eql(a, b),
    };
}

fn roundTrip(cmd: Command) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer };
    try writeCommandArgs(&s, cmd);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, aw.written(), .{});
    var diag: Diag = .{ .arena = arena };
    const back = (try decodeCommand(commandName(cmd), v, &diag)) orelse return error.NotACommandTool;
    if (!deepEql(cmd, back)) {
        std.debug.print("round trip mismatch for {s}: {s}\n", .{ commandName(cmd), aw.written() });
        return error.RoundTripMismatch;
    }
}

test "every Command variant round-trips JSON <-> Command" {
    inline for (@typeInfo(Command).@"union".fields, 0..) |f, i| {
        // all fields set (optionals non-null)
        try roundTrip(@unionInit(Command, f.name, sample(f.type, i)));
        // optionals null
        var p = sample(f.type, i + 7);
        inline for (@typeInfo(f.type).@"struct".fields) |sf| {
            if (@typeInfo(sf.type) == .optional) @field(p, sf.name) = null;
        }
        try roundTrip(@unionInit(Command, f.name, p));
    }
}

test "omitted defaulted/optional fields decode to defaults" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"name\":\"Drums\"}", .{});
    var diag: Diag = .{};
    const c = (try decodeCommand("track_add", v, &diag)).?;
    try testing.expectEqualStrings("Drums", c.add_track.name.slice());
    try testing.expectEqual(@as(u32, 0x8f9aa3), c.add_track.color);
    try testing.expectEqual(@as(?u32, null), c.add_track.index);
}

test "decode errors: missing, unknown, wrong type, range, enum, long name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: Diag = .{};
    const P = struct {
        fn val(al: std.mem.Allocator, src: []const u8) std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, src, .{}) catch unreachable;
        }
    };
    try testing.expectError(error.MissingField, decodeCommand("track_set_gain", P.val(a, "{\"track\":1}"), &diag));
    try testing.expectEqualStrings("db", diag.field);
    try testing.expectError(error.UnknownField, decodeCommand("track_set_gain", P.val(a, "{\"track\":1,\"db\":0,\"dB\":3}"), &diag));
    try testing.expectEqualStrings("dB", diag.field);
    try testing.expectError(error.WrongType, decodeCommand("track_set_gain", P.val(a, "{\"track\":\"1\",\"db\":0}"), &diag));
    try testing.expectError(error.OutOfRange, decodeCommand("track_set_input", P.val(a, "{\"track\":1,\"input\":300}"), &diag));
    try testing.expectError(error.BadEnum, decodeCommand("device_add", P.val(a, "{\"track\":1,\"kind\":\"flanger\"}"), &diag));
    try testing.expectError(error.NameTooLong, decodeCommand("track_rename", P.val(a, "{\"track\":1,\"name\":\"" ++ "x" ** 49 ++ "\"}"), &diag));
    try testing.expectEqual(@as(?Command, null), try decodeCommand("track_nope", P.val(a, "{}"), &diag));
    // integral floats are accepted for integers, integers for floats
    const c = (try decodeCommand("track_set_gain", P.val(a, "{\"track\":2.0,\"db\":-6}"), &diag)).?;
    try testing.expectEqual(@as(u64, 2), c.set_track_gain.track);
    try testing.expectEqual(@as(f32, -6), c.set_track_gain.db);
}

test "tool names follow the noun_verb rule and are unique" {
    try testing.expectEqualStrings("track_add", commandToolName("add_track"));
    try testing.expectEqualStrings("track_set_gain", commandToolName("set_track_gain"));
    try testing.expectEqualStrings("clip_move", commandToolName("move_clip"));
    try testing.expectEqualStrings("eq_set_band", commandToolName("set_eq_band"));
    try testing.expectEqualStrings("device_set_bypass", commandToolName("set_device_bypass"));
    try testing.expectEqualStrings("project_set_tempo", commandToolName("set_tempo"));
    try testing.expectEqualStrings("project_set_view_mode", commandToolName("set_view_mode"));
    for (command_tools, 0..) |a, i| for (command_tools[i + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a.tool, b.tool));
}

test "M2 command tool names" {
    const want = .{
        .{ "set_clip_fades", "clip_set_fades" },
        .{ "add_plugin", "plugin_add" },
        .{ "set_plugin_state", "plugin_set_state" },
        .{ "set_plugin_sandbox", "plugin_set_sandbox" },
        .{ "set_shape", "shape_set" },
        .{ "add_shaper_lane", "lane_add" },
        .{ "add_shaper_module", "shaper_module_add" },
        .{ "move_shaper_module", "shaper_module_move" },
        .{ "set_shaper_param", "shaper_param_set" },
        .{ "set_lane_on", "lane_set_on" },
        .{ "remove_lane", "lane_remove" },
        .{ "add_block", "block_add" },
        .{ "loop_blocks", "blocks_loop" },
        .{ "add_device", "device_add" },
        // D117
        .{ "add_locator", "locator_add" },
        .{ "move_locator", "locator_move" },
        .{ "rename_locator", "locator_rename" },
        .{ "remove_locator", "locator_remove" },
        .{ "set_track_monitor", "track_set_monitor" },
        .{ "remove_device", "device_remove" },
        // M3
        .{ "add_auto_lane", "auto_lane_add" },
        .{ "set_auto_lane_on", "auto_lane_set_on" },
        .{ "remove_auto_lane", "auto_lane_remove" },
        .{ "add_auto_point", "auto_point_add" },
        .{ "move_auto_point", "auto_point_move" },
        .{ "remove_auto_point", "auto_point_remove" },
        .{ "set_auto_bend", "auto_set_bend" },
        .{ "add_modulator", "modulator_add" },
        .{ "remove_modulator", "modulator_remove" },
        .{ "set_modulator_shape", "modulator_set_shape" },
        .{ "set_modulator_on", "modulator_set_on" },
        .{ "set_modulator_source", "modulator_set_source" },
        .{ "set_macro_value", "macro_set" },
        .{ "add_route", "route_add" },
        .{ "set_route", "route_set" },
        .{ "remove_route", "route_remove" },
        // M4
        .{ "set_track_kind", "track_set_kind" },
        .{ "set_track_mpe", "track_set_mpe" },
        .{ "set_instrument", "instrument_set" },
        .{ "add_midi_clip", "midi_clip_add" },
        .{ "trim_midi_clip", "midi_clip_trim" },
        .{ "remove_midi_clip", "midi_clip_remove" },
        .{ "add_note", "note_add" },
        .{ "move_note", "note_move" },
        .{ "resize_note", "note_resize" },
        .{ "set_note_velocity", "note_set_velocity" },
        .{ "set_note_expression", "note_set_expression" },
        .{ "remove_note", "note_remove" },
        // M4 stretch
        .{ "set_clip_warp", "clip_set_warp" },
        .{ "set_clip_pitch", "clip_set_pitch" },
        .{ "set_clip_beats", "clip_set_beats" },
        .{ "add_warp_marker", "warp_marker_add" },
        .{ "move_warp_marker", "warp_marker_move" },
        .{ "remove_warp_marker", "warp_marker_remove" },
        // M4 mixer
        .{ "set_track_role", "track_set_role" },
        .{ "set_track_parent", "track_set_parent" },
        .{ "set_send", "send_set" },
        .{ "remove_send", "send_remove" },
        // M5 FX
        .{ "set_fx_param", "fx_set_param" },
        .{ "set_sidechain", "fx_set_sidechain" },
        .{ "add_goodizer", "goodizer_add" },
        // freeze / bounce (docs/export.md)
        .{ "set_track_freeze", "track_set_freeze" },
        .{ "unfreeze_track", "track_unfreeze" },
        .{ "flatten_track", "track_flatten" },
        .{ "apply_bounce", "bounce_apply" },
    };
    inline for (want) |w| try testing.expectEqualStrings(w[1], commandToolName(w[0]));
    // no M2 command falls back to the catch-all project_ namespace except project-wide ones
    for (command_tools) |t| if (std.mem.startsWith(u8, t.tool, "project_")) {
        try testing.expect(std.mem.eql(u8, t.field, "set_tempo") or std.mem.eql(u8, t.field, "set_view_mode") or std.mem.eql(u8, t.field, "set_signature") or std.mem.eql(u8, t.field, "set_loop")); // D117: the time signature is project-wide too; D162: so is the loop brace
    };
}

test "shape_set: short point lists, n implied, bad input rejected" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var diag: Diag = .{};
    const P = struct {
        fn val(al: std.mem.Allocator, src: []const u8) std.json.Value {
            return std.json.parseFromSliceLeaky(std.json.Value, al, src, .{}) catch unreachable;
        }
    };
    const c = (try decodeCommand("shape_set", P.val(a, "{\"target\":5,\"shape\":{\"target\":\"pan\",\"rate\":\"eighth\",\"points\":[{\"x\":0,\"y\":0},{\"x\":0.5,\"y\":1,\"bend\":0.3},{\"x\":1,\"y\":0}]}}"), &diag)).?;
    try testing.expectEqual(@as(u8, 3), c.set_shape.shape.n);
    try testing.expectEqual(core.project.ShapeTarget.pan, c.set_shape.shape.target);
    try testing.expectEqual(@as(f32, 0.3), c.set_shape.shape.points[1].bend);
    try testing.expect(c.set_shape.shape.valid());
    const d = (try decodeCommand("shape_set", P.val(a, "{\"target\":5,\"shape\":{\"depth\":0.5}}"), &diag)).?;
    try testing.expectEqual(@as(u8, 2), d.set_shape.shape.n); // default flat shape
    try testing.expectError(error.OutOfRange, decodeCommand("shape_set", P.val(a, "{\"target\":5,\"shape\":{\"points\":[{\"x\":0}]}}"), &diag));
    try testing.expectError(error.OutOfRange, decodeCommand("shape_set", P.val(a, "{\"target\":5,\"shape\":{\"n\":4,\"points\":[{\"x\":0},{\"x\":1}]}}"), &diag));
    try testing.expectError(error.UnknownField, decodeCommand("shape_set", P.val(a, "{\"target\":5,\"shape\":{\"speed\":1}}"), &diag));
    const f = (try decodeCommand("clip_set_fades", P.val(a, "{\"clip\":2,\"fade_in\":100,\"fade_out\":0,\"shape\":\"s_curve\"}"), &diag)).?;
    try testing.expectEqual(core.project.FadeShape.s_curve, f.set_clip_fades.shape);
}

test "schema for every command is valid JSON with matching required fields" {
    @setEvalBranchQuota(4000);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    inline for (@typeInfo(Command).@"union".fields) |f| {
        var aw: std.Io.Writer.Allocating = .init(arena);
        var s: Stringify = .{ .writer = &aw.writer };
        try writeSchema(&s, f.type, false, null);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, aw.written(), .{});
        try testing.expectEqualStrings("object", v.object.get("type").?.string);
        const props = v.object.get("properties").?.object;
        const st = @typeInfo(f.type).@"struct";
        try testing.expectEqual(st.fields.len, props.count());
        var n_required: usize = 0;
        inline for (st.fields) |sf| {
            if (sf.defaultValue() == null and @typeInfo(sf.type) != .optional) n_required += 1;
        }
        try testing.expectEqual(n_required, v.object.get("required").?.array.items.len);
    }
    // spot checks: enum, nested struct, Name, nullable
    var aw: std.Io.Writer.Allocating = .init(arena);
    var s: Stringify = .{ .writer = &aw.writer };
    try writeSchema(&s, @FieldType(Command, "set_eq_band"), false, null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, aw.written(), .{});
    const value = v.object.get("properties").?.object.get("value").?.object;
    const kind = value.get("properties").?.object.get("kind").?.object;
    try testing.expectEqual(@as(usize, 9), kind.get("enum").?.array.items.len);
    try testing.expectEqualStrings("number", value.get("properties").?.object.get("q").?.object.get("type").?.string);

    var aw2: std.Io.Writer.Allocating = .init(arena);
    var s2: Stringify = .{ .writer = &aw2.writer };
    try writeSchema(&s2, @FieldType(Command, "set_view_mode"), false, null);
    const v2 = try std.json.parseFromSliceLeaky(std.json.Value, arena, aw2.written(), .{});
    const mode = v2.object.get("properties").?.object.get("mode").?.object;
    try testing.expectEqual(std.json.Value.null, mode.get("enum").?.array.items[4]);
}

test "mergeValue keeps omitted fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"gain_db\":-3}", .{});
    var b: core.EqBand = .{ .on = true, .freq_hz = 3000, .q = 2 };
    var diag: Diag = .{};
    try mergeValue(core.EqBand, &b, v, &diag);
    try testing.expect(b.on);
    try testing.expectEqual(@as(f32, 3000), b.freq_hz);
    try testing.expectEqual(@as(f32, -3), b.gain_db);
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), "{\"gain\":1}", .{});
    try testing.expectError(error.UnknownField, mergeValue(core.EqBand, &b, bad, &diag));
}

test "project json snapshot" {
    const gpa = testing.allocator;
    var p: core.Project = .{};
    defer p.deinit(gpa);
    _ = try p.addMedia(gpa, "media/a.wav", 48_000, 2, 1000);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = Name.from("Vox") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = 1, .start = 5, .length = 10 } });
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var aw: std.Io.Writer.Allocating = .init(arena_state.allocator());
    var s: Stringify = .{ .writer = &aw.writer };
    try writeProjectJson(&s, &p);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena_state.allocator(), aw.written(), .{});
    const tr = v.object.get("tracks").?.array.items[0].object;
    try testing.expectEqualStrings("Vox", tr.get("name").?.string);
    try testing.expectEqual(@as(i64, 5), tr.get("clips").?.array.items[0].object.get("start").?.integer);
}

test "D69/A54 tool names: linked clips, playlists, gain envelope" {
    try std.testing.expectEqualStrings("clip_duplicate", commandToolName("duplicate_clip"));
    try std.testing.expectEqualStrings("clip_make_unique", commandToolName("make_clip_unique"));
    try std.testing.expectEqualStrings("playlist_add", commandToolName("add_playlist"));
    try std.testing.expectEqualStrings("playlist_comp", commandToolName("comp_playlist"));
    try std.testing.expectEqualStrings("playlist_swap", commandToolName("swap_playlist"));
    try std.testing.expectEqualStrings("playlist_rate", commandToolName("rate_playlist"));
    try std.testing.expectEqualStrings("clip_set_lane", commandToolName("set_clip_lane"));
    try std.testing.expectEqualStrings("track_set_lanes_shown", commandToolName("set_track_lanes_shown"));
    try std.testing.expectEqualStrings("gain_point_add", commandToolName("add_gain_point"));
    try std.testing.expectEqualStrings("gain_points_clear", commandToolName("clear_gain_points"));
}
