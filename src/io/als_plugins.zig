//! Plug-in devices in an Ableton `.als` → `core.PluginRef` + a state blob our host can restore.
//!
//! Clean-room (D2, D25): only the XML Live writes is read. What the set stores per plug-in:
//! - VST3 (`PluginDevice/PluginDesc/Vst3PluginInfo`): the class id as four signed 32-bit
//!   `Uid/Fields.N` (big-endian order = the TUID bytes) and the plug-in's own `IComponent` /
//!   `IEditController` state as hex in `ProcessorState` / `ControllerState`, optionally
//!   compressed (`"#zip#" 0x00` + a zlib stream).
//! - AU (`AuPluginDevice/PluginDesc/AuPluginInfo`): component type/subtype/manufacturer as
//!   integers and the `ClassInfo` property list as hex in `Buffer`.
//! - VST2 (`VstPluginInfo`): not hosted by 3DAW; reported.
//!
//! The JUCE shim restores state through `setStateInformation`, so the blob is written the way
//! JUCE reads it: AU = the property list as-is (CoreFoundation reads XML and binary plists);
//! VST3 = JUCE's "VST3PluginState" XML (IComponent / IEditController, JUCE base64) behind the
//! 8-byte binary header of `AudioProcessor::copyXmlToBinary`.
const std = @import("std");
const Io = std.Io;
pub const builtin = @import("als_devices.zig");

pub const Format = enum { none, vst3, au, vst2 };

/// One device element in a track's top-level chain, as parsed (slices point into the XML).
pub const DevX = struct {
    /// The device element's tag (`PluginDevice`, `AuPluginDevice`, `Eq8`, ...).
    tag: []const u8,
    /// D100: the device element's own XML (from its opening `<` to its end), for keeping a Live
    /// device 3DAW has no counterpart for as a placeholder that export can write back; D130: kept
    /// with an imported plug-in too (`keptDevice`).
    raw: []const u8 = "",
    format: Format = .none,
    on: bool = true,
    name: []const u8 = "",
    user_name: []const u8 = "",
    au: [3]u32 = .{ 0, 0, 0 }, // type, subtype, manufacturer
    vst3: [4]u32 = .{ 0, 0, 0, 0 },
    vst3_fields: u4 = 0, // bit per Fields.N seen
    /// M5 MIDI: `Vst3PluginInfo/DeviceType` (1 = instrument, 2 = audio effect).
    vst3_type: i64 = 0,
    proc_hex: []const u8 = "",
    ctrl_hex: []const u8 = "",
    buffer_hex: []const u8 = "",
    /// VST2: the plug-in's parameter count (a buffer of exactly that many f32 is a parameter
    /// list, anything else an opaque chunk).
    param_count: u32 = 0,
    /// M4: Live built-ins we map (EQ Eight, Utility); `bi.kind` is set from the tag.
    bi: builtin.Builtin = .{},
    /// D130: the device's on/off switch automation target (`On/AutomationTarget Id`).
    on_target: []const u8 = "",
    /// D130: the plug-in's parameters as Live lists them (`ParameterList`), for mapping
    /// automation envelopes to the plug-in's own parameter ids.
    params: std.ArrayList(Param) = .empty,

    /// One `ParameterList` entry: Live's `ParameterId` is the plug-in's own id (VST3 ParamID, AU
    /// parameter id; VST2: the parameter index), automated through `target`. Values (Manual,
    /// envelopes) are normalised 0..1, like 3DAW's.
    pub const Param = struct { id: u32 = 0, name: []const u8 = "", target: []const u8 = "" };

    pub fn hasId(d: *const DevX) bool {
        return switch (d.format) {
            .vst3 => d.vst3_fields == 0xf,
            .au => d.au[0] != 0 and d.au[1] != 0,
            else => false,
        };
    }

    /// M5 MIDI: an instrument plug-in (VST3 DeviceType 1, AU type `aumu` / `aumf`).
    pub fn isInstrument(d: *const DevX) bool {
        return switch (d.format) {
            .vst3 => d.vst3_type == 1,
            .au => d.au[0] == 0x61756d75 or d.au[0] == 0x61756d66,
            else => false,
        };
    }

    pub fn displayName(d: *const DevX) []const u8 {
        return if (d.user_name.len > 0) d.user_name else if (d.name.len > 0) d.name else d.tag;
    }
};

/// Field inside a device element; `rel` is the element path below the device tag.
pub fn field(d: *DevX, rel: []const []const u8, value: ?[]const u8, text: []const u8) void {
    const R = rel.len;
    if (d.bi.kind == .none) d.bi.kind = builtin.kindOf(d.tag);
    builtin.field(&d.bi, rel, value);
    if (R == 2 and eq(rel[0], "On") and eq(rel[1], "Manual")) {
        d.on = !eq(value orelse "true", "false");
    } else if (R == 1 and eq(rel[0], "UserName")) {
        d.user_name = value orelse "";
    } else if (R == 2 and eq(rel[0], "PluginDesc")) {
        d.format = if (eq(rel[1], "Vst3PluginInfo")) .vst3 else if (eq(rel[1], "AuPluginInfo")) .au else if (eq(rel[1], "VstPluginInfo")) .vst2 else .none;
    } else if (R == 3 and eq(rel[0], "PluginDesc")) {
        const f = rel[2];
        if (eq(f, "Name") or eq(f, "PlugName")) {
            if (d.name.len == 0) d.name = value orelse "";
        } else if (eq(f, "DeviceType") and eq(rel[1], "Vst3PluginInfo")) {
            d.vst3_type = std.fmt.parseInt(i64, value orelse "0", 10) catch 0;
        } else if (eq(f, "ComponentType")) {
            d.au[0] = int32(value);
        } else if (eq(f, "ComponentSubType")) {
            d.au[1] = int32(value);
        } else if (eq(f, "ComponentManufacturer")) {
            d.au[2] = int32(value);
        }
    } else if (R == 5 and eq(rel[0], "PluginDesc") and eq(rel[2], "Preset")) {
        const f = rel[4];
        if (eq(f, "ProcessorState")) {
            d.proc_hex = text;
        } else if (eq(f, "ControllerState")) {
            d.ctrl_hex = text;
        } else if (eq(f, "Buffer")) {
            d.buffer_hex = text;
        } else if (eq(f, "ParameterCount")) {
            d.param_count = int32(value);
        } else if (eq(f, "Name") and d.name.len == 0) {
            d.name = value orelse "";
        }
    } else if (R == 6 and eq(rel[0], "PluginDesc") and eq(rel[4], "Uid") and std.mem.startsWith(u8, rel[5], "Fields.")) {
        const i = std.fmt.parseInt(u2, rel[5]["Fields.".len..], 10) catch return;
        d.vst3[i] = int32(value);
        d.vst3_fields |= @as(u4, 1) << i;
    }
}

/// D130: what `field` cannot see (it gets only `Value`): the `Id` of automation targets and the
/// parameter list. `id_attr` = the element's `Id` attribute. Strings point into the XML.
pub fn paramField(ar: std.mem.Allocator, d: *DevX, rel: []const []const u8, value: ?[]const u8, id_attr: ?[]const u8) std.mem.Allocator.Error!void {
    const R = rel.len;
    if (R == 2 and eq(rel[0], "On") and eq(rel[1], "AutomationTarget")) {
        d.on_target = id_attr orelse "";
        return;
    }
    if (R < 2 or !eq(rel[0], "ParameterList")) return;
    if (d.format == .none) return; // a Live built-in's list is not a plug-in's
    if (R == 2) {
        if (std.mem.startsWith(u8, rel[1], "Plugin") and std.mem.endsWith(u8, rel[1], "Parameter")) try d.params.append(ar, .{});
        return;
    }
    if (d.params.items.len == 0) return;
    const p = &d.params.items[d.params.items.len - 1];
    if (R == 3 and eq(rel[2], "ParameterId")) {
        p.id = int32(value);
    } else if (R == 3 and eq(rel[2], "ParameterName")) {
        p.name = value orelse "";
    } else if (R == 4 and eq(rel[2], "ParameterValue") and eq(rel[3], "AutomationTarget")) {
        p.target = id_attr orelse "";
    }
}

/// D130: the plug-in parameter id automated by `target`, or null.
pub fn paramOf(d: *const DevX, target: []const u8) ?*const DevX.Param {
    if (target.len == 0) return null;
    for (d.params.items) |*p| if (p.target.len > 0 and eq(p.target, target)) return p;
    return null;
}

/// D130: whether `target` is one of the device's own automation / modulation targets.
pub fn ownsTarget(d: *const DevX, target: []const u8) bool {
    if (target.len == 0) return false;
    const key = "Target Id=\"";
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, d.raw, i, key)) |a| {
        const v = a + key.len;
        const e = std.mem.indexOfScalarPos(u8, d.raw, v, '"') orelse return false;
        if (eq(d.raw[v..e], target)) return true;
        i = e;
    }
    return false;
}

// ---------------------------------------------------------------- kept device (D130)
//
// A plug-in imported from a set keeps its device element as Live wrote it, in the project folder
// (`PluginRef.origin`, "plugins/<hash>.als.xml"):
//
//   <KeptLiveDevice State="plugins/<hash>.bin">      the state file made from it at import
//   <PluginDevice Id="0"> … </PluginDevice>           the element, as in the set
//   <KeptEnvelopes>                                   envelopes aimed at it that are not lanes
//   <AutomationEnvelope Id="0"> … </AutomationEnvelope>
//   </KeptEnvelopes>
//   </KeptLiveDevice>
//
// `.als` export (als_write) writes the element back with fresh pointee ids, the current on/off,
// the current state when it changed, and the plug-in's lanes as envelopes.

/// The kept-device file for `d` (`state` = the state file made from it, `envs` = raw envelopes).
pub fn keptDevice(ar: std.mem.Allocator, d: *const DevX, state: []const u8, envs: []const []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(ar, "<KeptLiveDevice State=\"{s}\">\n", .{state});
    try dedent(&out, ar, d.raw);
    try out.append(ar, '\n');
    if (envs.len > 0) {
        try out.appendSlice(ar, "<KeptEnvelopes>\n");
        for (envs) |e| {
            try dedent(&out, ar, e);
            try out.append(ar, '\n');
        }
        try out.appendSlice(ar, "</KeptEnvelopes>\n");
    }
    try out.appendSlice(ar, "</KeptLiveDevice>\n");
    return out.items;
}

/// An element cut from an indented document: every line after the first loses the indentation
/// of the last (closing) line, so the element starts at column 0.
fn dedent(out: *std.ArrayList(u8), ar: std.mem.Allocator, raw: []const u8) !void {
    const nl = std.mem.lastIndexOfScalar(u8, raw, '\n') orelse return out.appendSlice(ar, raw);
    var n: usize = nl + 1;
    while (n < raw.len and (raw[n] == '\t' or raw[n] == ' ')) n += 1;
    const base = raw[nl + 1 .. n];
    var it = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    while (it.next()) |l| {
        if (!first) try out.append(ar, '\n');
        try out.appendSlice(ar, if (!first and std.mem.startsWith(u8, l, base)) l[base.len..] else l);
        first = false;
    }
}

pub const Kept = struct {
    /// The state file made from the element at import ("" = it held none).
    state: []const u8,
    /// The device element.
    device: []const u8,
    /// Raw `AutomationEnvelope` elements.
    envs: []const []const u8,
};

/// A kept-device file, or null when it is not one. Slices point into `bytes`.
pub fn parseKept(ar: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!?Kept {
    const head = "<KeptLiveDevice State=\"";
    if (!std.mem.startsWith(u8, bytes, head)) return null;
    const q = std.mem.indexOfScalarPos(u8, bytes, head.len, '"') orelse return null;
    const body0 = (std.mem.indexOfScalarPos(u8, bytes, q, '\n') orelse return null) + 1;
    const end = std.mem.lastIndexOf(u8, bytes, "</KeptLiveDevice>") orelse return null;
    var dev_end = end;
    var envs: std.ArrayList([]const u8) = .empty;
    if (std.mem.indexOfPos(u8, bytes, body0, "\n<KeptEnvelopes>\n")) |k| {
        dev_end = k;
        var i = k;
        while (std.mem.indexOfPos(u8, bytes, i, "<AutomationEnvelope ")) |a| {
            if (a >= end) break;
            const close = "</AutomationEnvelope>";
            const b = std.mem.indexOfPos(u8, bytes, a, close) orelse return null;
            try envs.append(ar, bytes[a .. b + close.len]);
            i = b + close.len;
        }
    }
    const dev = std.mem.trim(u8, bytes[body0..dev_end], " \t\r\n");
    if (dev.len < 3 or dev[0] != '<') return null;
    return .{ .state = bytes[head.len..q], .device = dev, .envs = envs.items };
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Live writes these as signed decimal; keep the bits.
fn int32(v: ?[]const u8) u32 {
    const s = v orelse return 0;
    if (std.fmt.parseInt(i64, s, 10)) |n| return @truncate(@as(u64, @bitCast(n))) else |_| return 0;
}

/// `core.PluginRef.uid` for the device: 32 upper-case hex chars (VST3, same as the scanner),
/// or "type:subtype:manufacturer" four-char codes (AU).
pub fn uid(d: *const DevX, buf: *[64]u8) []const u8 {
    return switch (d.format) {
        .vst3 => std.fmt.bufPrint(buf, "{X:0>8}{X:0>8}{X:0>8}{X:0>8}", .{ d.vst3[0], d.vst3[1], d.vst3[2], d.vst3[3] }) catch "",
        .au => blk: {
            var n: usize = 0;
            for (d.au, 0..) |code, i| {
                if (i > 0) {
                    buf[n] = ':';
                    n += 1;
                }
                for (0..4) |j| {
                    const c: u8 = @truncate(code >> @intCast(24 - 8 * j));
                    buf[n] = if (c >= 0x20 and c < 0x7f) c else '?';
                    n += 1;
                }
            }
            break :blk buf[0..n];
        },
        else => "",
    };
}

pub const StateError = error{ BadHex, BadZip } || std.mem.Allocator.Error;

/// Hex text (whitespace allowed) → bytes, inflating Live's `#zip#` wrapper. Empty → empty.
pub fn liveBlob(gpa: std.mem.Allocator, hex: []const u8) StateError![]u8 {
    var raw: std.ArrayList(u8) = .empty;
    errdefer raw.deinit(gpa);
    try raw.ensureTotalCapacity(gpa, hex.len / 2);
    var hi: ?u8 = null;
    for (hex) |c| {
        const v: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            ' ', '\t', '\r', '\n' => continue,
            else => return error.BadHex,
        };
        if (hi) |h| {
            raw.appendAssumeCapacity(h << 4 | v);
            hi = null;
        } else hi = v;
    }
    if (hi != null) return error.BadHex;
    const zip = "#zip#";
    if (!std.mem.startsWith(u8, raw.items, zip)) return raw.toOwnedSlice(gpa);
    defer raw.deinit(gpa);
    var start: usize = zip.len;
    while (start < raw.items.len and raw.items[start] == 0) start += 1;
    var in: Io.Reader = .fixed(raw.items[start..]);
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    var z: std.compress.flate.Decompress = .init(&in, .zlib, &.{});
    _ = z.reader.streamRemaining(&aw.writer) catch return error.BadZip;
    return aw.toOwnedSlice();
}

/// A VST2 device's saved chunk (Live's `VstPreset/Buffer`, inflated), or null when there is none
/// or the buffer is only the parameter values (`param_count` floats).
pub fn vst2Chunk(gpa: std.mem.Allocator, d: *const DevX) StateError!?[]u8 {
    if (d.format != .vst2 or d.buffer_hex.len == 0) return null;
    const b = try liveBlob(gpa, d.buffer_hex);
    if (b.len == 0 or (d.param_count > 0 and b.len == 4 * @as(usize, d.param_count))) {
        gpa.free(b);
        return null;
    }
    return b;
}

/// The blob our shim hands to JUCE's `setStateInformation`, or null when the set stores none.
pub fn stateBlob(gpa: std.mem.Allocator, d: *const DevX) StateError!?[]u8 {
    switch (d.format) {
        .au => {
            if (d.buffer_hex.len == 0) return null;
            const b = try liveBlob(gpa, d.buffer_hex);
            if (b.len == 0) {
                gpa.free(b);
                return null;
            }
            return b;
        },
        .vst3 => {
            const comp = try liveBlob(gpa, d.proc_hex);
            defer gpa.free(comp);
            const ctrl = try liveBlob(gpa, d.ctrl_hex);
            defer gpa.free(ctrl);
            if (comp.len == 0 and ctrl.len == 0) return null;
            return try juceVst3State(gpa, comp, ctrl);
        },
        else => return null,
    }
}

/// JUCE `MemoryBlock::toBase64Encoding`: "<size>." + 6-bit groups, least significant bits
/// first, from JUCE's own alphabet (not RFC 4648).
pub fn juceBase64(w: *Io.Writer, data: []const u8) Io.Writer.Error!void {
    const table = ".ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+";
    try w.print("{d}.", .{data.len});
    const chars = (data.len * 8 + 5) / 6;
    for (0..chars) |i| {
        const bit = i * 6;
        const byte = bit >> 3;
        const off: u4 = @intCast(bit & 7);
        var v: u16 = data[byte];
        if (byte + 1 < data.len) v |= @as(u16, data[byte + 1]) << 8;
        try w.writeByte(table[(v >> off) & 0x3f]);
    }
}

/// JUCE's VST3 state: `copyXmlToBinary(<VST3PluginState><IComponent>..</IComponent>
/// <IEditController>..</IEditController></VST3PluginState>)`.
pub fn juceVst3State(gpa: std.mem.Allocator, comp: []const u8, ctrl: []const u8) std.mem.Allocator.Error![]u8 {
    return writeVst3State(gpa, comp, ctrl) catch |e| switch (e) {
        error.WriteFailed => error.OutOfMemory, // the allocating writer fails only on allocation
        else => |x| x,
    };
}

fn writeVst3State(gpa: std.mem.Allocator, comp: []const u8, ctrl: []const u8) ![]u8 {
    var aw: Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    const w = &aw.writer;
    try w.writeAll(&.{ 0x56, 0x43, 0x32, 0x21, 0, 0, 0, 0 }); // magic 0x21324356 LE, length below
    try w.writeAll("<?xml version=\"1.0\" encoding=\"UTF-8\"?> <VST3PluginState>");
    if (comp.len > 0) {
        try w.writeAll("<IComponent>");
        try juceBase64(w, comp);
        try w.writeAll("</IComponent>");
    }
    if (ctrl.len > 0) {
        try w.writeAll("<IEditController>");
        try juceBase64(w, ctrl);
        try w.writeAll("</IEditController>");
    }
    try w.writeAll("</VST3PluginState>");
    try w.writeByte(0);
    const out = try aw.toOwnedSlice();
    std.mem.writeInt(u32, out[4..8], @intCast(out.len - 9), .little);
    return out;
}

// ---------------------------------------------------------------- write-back (.als export)

pub const DecodeError = error{BadState} || std.mem.Allocator.Error;

/// JUCE `MemoryBlock::fromBase64Encoding`: "<size>." + 6-bit groups, least significant bits
/// first (the inverse of `juceBase64`).
pub fn juceUnbase64(gpa: std.mem.Allocator, s: []const u8) DecodeError![]u8 {
    const table = ".ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+";
    const dot = std.mem.indexOfScalar(u8, s, '.') orelse return error.BadState;
    const n = std.fmt.parseInt(usize, s[0..dot], 10) catch return error.BadState;
    if (n > (s.len - dot) * 6 / 8 + 8) return error.BadState;
    const out = try gpa.alloc(u8, n);
    errdefer gpa.free(out);
    @memset(out, 0);
    for (s[dot + 1 ..], 0..) |c, i| {
        const v: u16 = @intCast(std.mem.indexOfScalar(u8, table, c) orelse return error.BadState);
        const bit = i * 6;
        const byte = bit >> 3;
        const off: u4 = @intCast(bit & 7);
        const sh = v << off;
        if (byte < n) out[byte] |= @truncate(sh);
        if (byte + 1 < n) out[byte + 1] |= @truncate(sh >> 8);
    }
    return out;
}

/// The IComponent and IEditController states inside a JUCE "VST3PluginState" blob (what our
/// host saves for a VST3, and what `juceVst3State` builds on import). Caller frees both.
pub const Vst3State = struct { comp: []u8, ctrl: []u8 };

pub fn splitVst3State(gpa: std.mem.Allocator, blob: []const u8) DecodeError!Vst3State {
    if (blob.len < 9 or std.mem.readInt(u32, blob[0..4], .little) != 0x21324356) return error.BadState;
    const len = std.mem.readInt(u32, blob[4..8], .little);
    if (8 + @as(usize, len) > blob.len) return error.BadState;
    const xml = blob[8 .. 8 + len];
    if (std.mem.indexOf(u8, xml, "<VST3PluginState") == null) return error.BadState;
    const comp = try section(gpa, xml, "IComponent");
    errdefer gpa.free(comp);
    const ctrl = try section(gpa, xml, "IEditController");
    return .{ .comp = comp, .ctrl = ctrl };
}

fn section(gpa: std.mem.Allocator, xml: []const u8, comptime tag: []const u8) DecodeError![]u8 {
    const open = "<" ++ tag ++ ">";
    const a = std.mem.indexOf(u8, xml, open) orelse return gpa.alloc(u8, 0);
    const b = std.mem.indexOfPos(u8, xml, a, "</" ++ tag ++ ">") orelse return error.BadState;
    return juceUnbase64(gpa, std.mem.trim(u8, xml[a + open.len .. b], " \t\r\n"));
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "JUCE base64 round trip" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(7);
    for (0..40) |len| {
        const data = try gpa.alloc(u8, len);
        defer gpa.free(data);
        prng.random().bytes(data);
        var aw: Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try juceBase64(&aw.writer, data);
        const back = try juceUnbase64(gpa, aw.written());
        defer gpa.free(back);
        try testing.expectEqualSlices(u8, data, back);
    }
    // a known value: JUCE encodes "abc" as "3.gI1X" (bytes 61 62 63, LSB-first 6-bit groups)
    var aw: Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try juceBase64(&aw.writer, "abc");
    try testing.expectEqualStrings("3.gI1X", aw.written());
}

test "VST3 state blob splits back into its two states" {
    const gpa = testing.allocator;
    const b = try juceVst3State(gpa, "component bytes", "ctrl");
    defer gpa.free(b);
    const st = try splitVst3State(gpa, b);
    defer gpa.free(st.comp);
    defer gpa.free(st.ctrl);
    try testing.expectEqualStrings("component bytes", st.comp);
    try testing.expectEqualStrings("ctrl", st.ctrl);
    const only = try juceVst3State(gpa, "x", "");
    defer gpa.free(only);
    const st2 = try splitVst3State(gpa, only);
    defer gpa.free(st2.comp);
    defer gpa.free(st2.ctrl);
    try testing.expectEqual(@as(usize, 0), st2.ctrl.len);
    try testing.expectError(error.BadState, splitVst3State(gpa, "not a juce blob"));
}

test "VST3 state blob header and uid" {
    const gpa = testing.allocator;
    const b = try juceVst3State(gpa, "hello", "");
    defer gpa.free(b);
    try testing.expectEqual(@as(u32, 0x21324356), std.mem.readInt(u32, b[0..4], .little));
    try testing.expectEqual(@as(usize, std.mem.readInt(u32, b[4..8], .little)), b.len - 9);
    try testing.expect(std.mem.indexOf(u8, b, "<IComponent>5.") != null);
    try testing.expect(std.mem.indexOf(u8, b, "IEditController") == null);

    var d: DevX = .{ .tag = "PluginDevice", .format = .vst3, .vst3 = .{ 0xABCDEF01, 0x9182FAEB, 0x4361626C, 0x43474C33 }, .vst3_fields = 0xf };
    var ub: [64]u8 = undefined;
    try testing.expectEqualStrings("ABCDEF019182FAEB4361626C43474C33", uid(&d, &ub));
    // Live writes the fields signed
    field(&d, &.{ "PluginDesc", "Vst3PluginInfo", "Preset", "Vst3Preset", "Uid", "Fields.0" }, "-1412567295", "");
    try testing.expectEqual(@as(u32, 0xABCDEF01), d.vst3[0]);

    var a: DevX = .{ .tag = "AuPluginDevice", .format = .au, .au = .{ 1635085670, 1179857505, 1180787270 } };
    try testing.expectEqualStrings("aumf:FS2a:FabF", uid(&a, &ub));
}

test "Live #zip# state" {
    const gpa = testing.allocator;
    // zlib stream of "hi" (stored block), wrapped as Live does
    const z = [_]u8{ 0x78, 0x01, 0x01, 0x02, 0x00, 0xfd, 0xff, 'h', 'i', 0x01, 0x3b, 0x00, 0xd2 };
    var hex: std.ArrayList(u8) = .empty;
    defer hex.deinit(gpa);
    for ("#zip#\x00" ++ z) |c| try hex.print(gpa, "{X:0>2}", .{c});
    const out = try liveBlob(gpa, hex.items);
    defer gpa.free(out);
    try testing.expectEqualStrings("hi", out);
    const plain = try liveBlob(gpa, "6869\n\t");
    defer gpa.free(plain);
    try testing.expectEqualStrings("hi", plain);
}
