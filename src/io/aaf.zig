//! AAF exchange with Pro Tools and other editors (A54/A55, D71, R20 §4.2).
//!
//! Clean-room (D2/D25): written from the AMWA AAF Object Specification v1.1, the AAF Edit
//! Protocol and the stored-format spec; pyaaf2 (MIT) was read as a behavioural reference for
//! constants and conventions, nothing vendored. Container: `cfb.zig`; stored format:
//! `aaf_store.zig`.
//!
//! **Export** (`exportAaf` / `render`): one CompositionMob (the sequence) with a TimelineMobSlot
//! per audio track of the main playlist, clips as SourceClips → MasterMob → file SourceMob, media
//! embedded (PCMDescriptor + EssenceData, 24-bit PCM) or linked (WAVEDescriptor + NetworkLocator
//! `file://` URL). Edit rate = the project sample rate, so every position is sample-accurate.
//!   - fades: Transitions with a MonoAudioDissolve between a clip and Filler (fade in/out), the
//!     curve as a Level VaryingValue, our shape in a TaggedValue;
//!   - clip gain: a MonoAudioGain OperationGroup around the SourceClip, Amplitude as a
//!     ConstantValue (static gain) or a VaryingValue (static gain + the A54 envelope);
//!   - track volume / pan: MonoAudioGain / MonoAudioPan OperationGroups around the track's
//!     Sequence (constant values);
//!   - markers: DescriptiveMarkers on an EventMobSlot (`ExportOptions.markers`; the project
//!     model has no markers yet);
//!   - tempo and meter: TaggedValues on the CompositionMob (AAF has no tempo; Pro Tools ignores
//!     them, 3DAW reads them back so a round trip keeps musical positions).
//! **Import** (`importAaf` / `importAafBytes`): the top-level CompositionMob's sound slots
//! become audio tracks; SourceClip chains are followed through Master/Source mobs to the file
//! mob (offsets summed across edit rates), embedded PCM is written to WAV, linked WAV/AIFF is
//! copied (AIFF converted) into the project, the rest becomes placeholder media and is listed in
//! `Report.missing`. Fades, crossfades (approximated as a butt cut with fades, our model has no
//! overlaps), clip gain (constant / varying), track gain/pan, markers and our tags come back.
//! **Check** (`validate`) runs structural rules of the object spec over any graph, and `dump`
//! prints it (class names, pids, values) for debugging and for docs/aaf/README.md.
//!
//! Not for the audio thread.
const std = @import("std");
const core = @import("core");
const store = @import("aaf_store.zig");
const wav = @import("wav.zig");
const als = @import("als.zig");
const Io = std.Io;
const P = core.project;
const time = core.time;
const Name = core.Name;
const Auid = store.Auid;
const Obj = store.Obj;
const Graph = store.Graph;
const auid = store.auid;
const classId = store.classId;

// ===================================================================================== ids

const smpte_tail = [8]u8{ 0x06, 0x0E, 0x2B, 0x34, 0x04, 0x01, 0x01, 0x01 };

pub const ids = struct {
    // file kind / root
    pub const signature_4k = auid(0x0D010201, 0x0200, 0x0000, .{ 0x06, 0x0E, 0x2B, 0x34, 0x03, 0x02, 0x01, 0x01 });
    pub const signature_512 = auid(0x42464141, 0x000D, 0x4D4F, .{ 0x06, 0x0E, 0x2B, 0x34, 0x01, 0x01, 0x01, 0xFF });
    pub const root = auid(0xB3B398A5, 0x1C90, 0x11D4, .{ 0x80, 0x53, 0x08, 0x00, 0x36, 0x21, 0x08, 0x04 });
    pub const meta_dictionary = auid(0x0D010101, 0x0225, 0x0000, .{ 0x06, 0x0E, 0x2B, 0x34, 0x02, 0x06, 0x01, 0x01 });
    // classes (classId(n): 0D010101-0101-nn00-060E2B3402060101)
    pub const header = classId(0x2F);
    pub const identification = classId(0x30);
    pub const content_storage = classId(0x18);
    pub const dictionary = classId(0x22);
    pub const data_definition = classId(0x1B);
    pub const operation_definition = classId(0x1C);
    pub const parameter_definition = classId(0x1D);
    pub const container_definition = classId(0x20);
    pub const interpolation_definition = classId(0x21);
    pub const composition_mob = classId(0x35);
    pub const master_mob = classId(0x36);
    pub const source_mob = classId(0x37);
    pub const timeline_mob_slot = classId(0x3B);
    pub const event_mob_slot = classId(0x39);
    pub const sequence = classId(0x0F);
    pub const source_clip = classId(0x11);
    pub const filler = classId(0x09);
    pub const transition = classId(0x17);
    pub const operation_group = classId(0x0A);
    pub const constant_value = classId(0x3D);
    pub const varying_value = classId(0x3E);
    pub const control_point = classId(0x19);
    pub const comment_marker = classId(0x08);
    pub const descriptive_marker = classId(0x41);
    pub const pcm_descriptor = classId(0x48);
    pub const wave_descriptor = classId(0x2C);
    pub const aifc_descriptor = classId(0x26);
    pub const sound_descriptor = classId(0x42);
    pub const network_locator = classId(0x32);
    pub const essence_data = classId(0x23);
    pub const tagged_value = classId(0x3F);
    pub const tape_descriptor = classId(0x2E);
    pub const import_descriptor = classId(0x4A);
    // definitions
    pub const dd_sound = auid(0x01030202, 0x0200, 0x0000, smpte_tail);
    pub const dd_legacy_sound = auid(0x78E1EBE1, 0x6CEF, 0x11D2, .{ 0x80, 0x7D, 0x00, 0x60, 0x08, 0x14, 0x3E, 0x6F });
    pub const dd_descriptive = auid(0x01030201, 0x1000, 0x0000, smpte_tail);
    pub const cd_external = auid(0x4313B572, 0xD8BA, 0x11D2, .{ 0x80, 0x9B, 0x00, 0x60, 0x08, 0x14, 0x3E, 0x6F });
    pub const cd_aaf = auid(0x4313B571, 0xD8BA, 0x11D2, .{ 0x80, 0x9B, 0x00, 0x60, 0x08, 0x14, 0x3E, 0x6F });
    pub const op_mono_gain = auid(0x9D2EA894, 0x0968, 0x11D3, .{ 0x8A, 0x38, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const op_stereo_gain = auid(0x9D2EA895, 0x0968, 0x11D3, .{ 0x8A, 0x38, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const op_mono_pan = auid(0x9D2EA893, 0x0968, 0x11D3, .{ 0x8A, 0x38, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const op_mono_dissolve = auid(0x0C3BEA41, 0xFC05, 0x11D2, .{ 0x8A, 0x29, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const op_stereo_dissolve = auid(0x0C3BEA42, 0xFC05, 0x11D2, .{ 0x8A, 0x29, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const op_category_effect = auid(0x0D010102, 0x0101, 0x0100, smpte_tail);
    pub const par_amplitude = auid(0xE4962321, 0x2267, 0x11D3, .{ 0x8A, 0x4C, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const par_pan = auid(0xE4962322, 0x2267, 0x11D3, .{ 0x8A, 0x4C, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const par_level = auid(0xE4962320, 0x2267, 0x11D3, .{ 0x8A, 0x4C, 0x00, 0x50, 0x04, 0x0E, 0xF7, 0xD2 });
    pub const interp_linear = auid(0x5B6C85A4, 0x0EDE, 0x11D3, .{ 0x80, 0xA9, 0x00, 0x60, 0x08, 0x14, 0x3E, 0x6F });
    pub const interp_constant = auid(0x5B6C85A5, 0x0EDE, 0x11D3, .{ 0x80, 0xA9, 0x00, 0x60, 0x08, 0x14, 0x3E, 0x6F });
    pub const type_rational = auid(0x03010100, 0x0000, 0x0000, .{ 0x06, 0x0E, 0x2B, 0x34, 0x01, 0x04, 0x01, 0x01 });
    pub const type_string = auid(0x01100200, 0x0000, 0x0000, .{ 0x06, 0x0E, 0x2B, 0x34, 0x01, 0x04, 0x01, 0x01 });
    pub const type_int32 = auid(0x01010700, 0x0000, 0x0000, .{ 0x06, 0x0E, 0x2B, 0x34, 0x01, 0x04, 0x01, 0x01 });
    pub const op_edit_protocol = auid(0x0D011201, 0x0100, 0x0000, .{ 0x06, 0x0E, 0x2B, 0x34, 0x04, 0x01, 0x01, 0x05 });
    /// 3DAW's product id (a random v4 UUID chosen for this writer).
    pub const product_3daw = auid(0x3DA0AAF1, 0x5C2B, 0x4E6A, .{ 0x9B, 0x1F, 0x6C, 0x0D, 0x52, 0x7E, 0x31, 0xA4 });
};

/// Property local ids (AAF Object Specification; the same tags as SMPTE local sets).
pub const pid = struct {
    pub const meta_dictionary: u16 = 0x0001;
    pub const header: u16 = 0x0002;
    // Header
    pub const byte_order: u16 = 0x3B01;
    pub const last_modified: u16 = 0x3B02;
    pub const content: u16 = 0x3B03;
    pub const dictionary: u16 = 0x3B04;
    pub const version: u16 = 0x3B05;
    pub const identification_list: u16 = 0x3B06;
    pub const object_model_version: u16 = 0x3B07;
    pub const operational_pattern: u16 = 0x3B09;
    // Identification
    pub const company_name: u16 = 0x3C01;
    pub const product_name: u16 = 0x3C02;
    pub const product_version_string: u16 = 0x3C04;
    pub const product_id: u16 = 0x3C05;
    pub const date: u16 = 0x3C06;
    pub const platform: u16 = 0x3C08;
    pub const generation_auid: u16 = 0x3C09;
    // ContentStorage / Dictionary
    pub const mobs: u16 = 0x1901;
    pub const essence_data: u16 = 0x1902;
    pub const operation_definitions: u16 = 0x2603;
    pub const parameter_definitions: u16 = 0x2604;
    pub const data_definitions: u16 = 0x2605;
    pub const container_definitions: u16 = 0x2608;
    pub const interpolation_definitions: u16 = 0x2609;
    // DefinitionObject / OperationDefinition
    pub const def_id: u16 = 0x1B01;
    pub const def_name: u16 = 0x1B02;
    pub const def_description: u16 = 0x1B03;
    pub const opdef_data_definition: u16 = 0x1E01;
    pub const opdef_is_time_warp: u16 = 0x1E02;
    pub const opdef_category: u16 = 0x1E06;
    pub const opdef_number_inputs: u16 = 0x1E07;
    pub const opdef_bypass: u16 = 0x1E08;
    pub const container_essence_is_identified: u16 = 0x2401;
    // Mob
    pub const mob_id: u16 = 0x4401;
    pub const mob_name: u16 = 0x4402;
    pub const slots: u16 = 0x4403;
    pub const mob_last_modified: u16 = 0x4404;
    pub const creation_time: u16 = 0x4405;
    pub const user_comments: u16 = 0x4406;
    pub const essence_description: u16 = 0x4701;
    // MobSlot
    pub const slot_id: u16 = 0x4801;
    pub const slot_name: u16 = 0x4802;
    pub const segment: u16 = 0x4803;
    pub const physical_track_number: u16 = 0x4804;
    pub const edit_rate: u16 = 0x4B01;
    pub const origin: u16 = 0x4B02;
    pub const event_edit_rate: u16 = 0x4901;
    // Component
    pub const data_definition: u16 = 0x0201;
    pub const length: u16 = 0x0202;
    pub const component_user_comments: u16 = 0x0204;
    pub const components: u16 = 0x1001;
    pub const source_id: u16 = 0x1101;
    pub const source_mob_slot_id: u16 = 0x1102;
    pub const start_time: u16 = 0x1201;
    pub const fade_in_length: u16 = 0x1202;
    pub const fade_out_length: u16 = 0x1204;
    pub const position: u16 = 0x0601;
    pub const comment: u16 = 0x0602;
    pub const described_slots: u16 = 0x6102;
    pub const transition_operation_group: u16 = 0x1801;
    pub const cut_point: u16 = 0x1802;
    pub const operation: u16 = 0x0B01;
    pub const input_segments: u16 = 0x0B02;
    pub const parameters: u16 = 0x0B03;
    pub const parameter_definition: u16 = 0x4C01;
    pub const constant_value: u16 = 0x4D01;
    pub const interpolation: u16 = 0x4E01;
    pub const point_list: u16 = 0x4E02;
    pub const cp_value: u16 = 0x1A02;
    pub const cp_time: u16 = 0x1A03;
    // Descriptors / locators / essence
    pub const locator: u16 = 0x2F01;
    pub const sample_rate: u16 = 0x3001;
    pub const file_length: u16 = 0x3002;
    pub const container_format: u16 = 0x3004;
    pub const quantization_bits: u16 = 0x3D01;
    pub const audio_sampling_rate: u16 = 0x3D03;
    pub const channels: u16 = 0x3D07;
    pub const average_bps: u16 = 0x3D09;
    pub const block_align: u16 = 0x3D0A;
    pub const wave_summary: u16 = 0x3801;
    pub const url_string: u16 = 0x4001;
    pub const ed_mob_id: u16 = 0x2701;
    pub const ed_data: u16 = 0x2702;
    pub const tv_name: u16 = 0x5001;
    pub const tv_value: u16 = 0x5003;
};

/// Property names, used for storage names (pyaaf2-compatible mangling) and dumps.
pub fn pidName(p: u16) []const u8 {
    return switch (p) {
        0x0001 => "MetaDictionary",
        0x0002 => "Header",
        0x0003 => "ClassDefinitions",
        0x0004 => "TypeDefinitions",
        0x3B01 => "ByteOrder",
        0x3B02 => "LastModified",
        0x3B03 => "Content",
        0x3B04 => "Dictionary",
        0x3B05 => "Version",
        0x3B06 => "IdentificationList",
        0x3B07 => "ObjectModelVersion",
        0x3B09 => "OperationalPattern",
        0x3C01 => "CompanyName",
        0x3C02 => "ProductName",
        0x3C03 => "ProductVersion",
        0x3C04 => "ProductVersionString",
        0x3C05 => "ProductID",
        0x3C06 => "Date",
        0x3C08 => "Platform",
        0x3C09 => "GenerationAUID",
        0x1901 => "Mobs",
        0x1902 => "EssenceData",
        0x2603 => "OperationDefinitions",
        0x2604 => "ParameterDefinitions",
        0x2605 => "DataDefinitions",
        0x2606 => "PluginDefinitions",
        0x2607 => "CodecDefinitions",
        0x2608 => "ContainerDefinitions",
        0x2609 => "InterpolationDefinitions",
        0x1B01 => "Identification",
        0x1B02 => "Name",
        0x1B03 => "Description",
        0x1E01 => "DataDefinition",
        0x1E02 => "IsTimeWarp",
        0x1E06 => "OperationCategory",
        0x1E07 => "NumberInputs",
        0x1E08 => "Bypass",
        0x2401 => "EssenceIsIdentified",
        0x4401 => "MobID",
        0x4402 => "Name",
        0x4403 => "Slots",
        0x4404 => "LastModified",
        0x4405 => "CreationTime",
        0x4406 => "UserComments",
        0x4701 => "EssenceDescription",
        0x4801 => "SlotID",
        0x4802 => "SlotName",
        0x4803 => "Segment",
        0x4804 => "PhysicalTrackNumber",
        0x4B01 => "EditRate",
        0x4B02 => "Origin",
        0x4901 => "EditRate",
        0x0201 => "DataDefinition",
        0x0202 => "Length",
        0x0204 => "UserComments",
        0x1001 => "Components",
        0x1101 => "SourceID",
        0x1102 => "SourceMobSlotID",
        0x1201 => "StartTime",
        0x1202 => "FadeInLength",
        0x1203 => "FadeInType",
        0x1204 => "FadeOutLength",
        0x1205 => "FadeOutType",
        0x0601 => "Position",
        0x0602 => "Comment",
        0x6102 => "DescribedSlots",
        0x1801 => "OperationGroup",
        0x1802 => "CutPoint",
        0x0B01 => "Operation",
        0x0B02 => "InputSegments",
        0x0B03 => "Parameters",
        0x4C01 => "Definition",
        0x4D01 => "Value",
        0x4E01 => "Interpolation",
        0x4E02 => "PointList",
        0x1A02 => "Value",
        0x1A03 => "Time",
        0x2F01 => "Locator",
        0x3001 => "SampleRate",
        0x3002 => "Length",
        0x3004 => "ContainerFormat",
        0x3D01 => "QuantizationBits",
        0x3D03 => "AudioSamplingRate",
        0x3D07 => "Channels",
        0x3D09 => "AverageBPS",
        0x3D0A => "BlockAlign",
        0x3801 => "Summary",
        0x4001 => "URLString",
        0x2701 => "MobID",
        0x2702 => "Data",
        0x2B01 => "SampleIndex",
        0x5001 => "Name",
        0x5003 => "Value",
        else => "",
    };
}

pub fn className(c: Auid) []const u8 {
    if (std.mem.eql(u8, &c, &ids.root)) return "Root";
    if (std.mem.eql(u8, &c, &ids.meta_dictionary)) return "MetaDictionary";
    const base = classId(0);
    if (!std.mem.eql(u8, c[0..6], base[0..6]) or c[6] != 0 or !std.mem.eql(u8, c[8..], base[8..])) return "?";
    return switch (c[7]) {
        0x08 => "CommentMarker",
        0x09 => "Filler",
        0x0A => "OperationGroup",
        0x0F => "Sequence",
        0x11 => "SourceClip",
        0x14 => "Timecode",
        0x17 => "Transition",
        0x18 => "ContentStorage",
        0x19 => "ControlPoint",
        0x1B => "DataDefinition",
        0x1C => "OperationDefinition",
        0x1D => "ParameterDefinition",
        0x1F => "CodecDefinition",
        0x20 => "ContainerDefinition",
        0x21 => "InterpolationDefinition",
        0x22 => "Dictionary",
        0x23 => "EssenceData",
        0x26 => "AIFCDescriptor",
        0x2C => "WAVEDescriptor",
        0x2E => "TapeDescriptor",
        0x2F => "Header",
        0x30 => "Identification",
        0x32 => "NetworkLocator",
        0x35 => "CompositionMob",
        0x36 => "MasterMob",
        0x37 => "SourceMob",
        0x39 => "EventMobSlot",
        0x3A => "StaticMobSlot",
        0x3B => "TimelineMobSlot",
        0x3D => "ConstantValue",
        0x3E => "VaryingValue",
        0x3F => "TaggedValue",
        0x41 => "DescriptiveMarker",
        0x42 => "SoundDescriptor",
        0x44 => "MultipleDescriptor",
        0x48 => "PCMDescriptor",
        0x4A => "ImportDescriptor",
        else => "?",
    };
}

// ===================================================================================== shared

pub const Marker = struct {
    name: []const u8,
    comment: []const u8 = "",
    /// Position in samples at the project rate from the sequence start.
    sample: i64,
};

pub const Stamp = struct { year: i16 = 2026, month: u8 = 1, day: u8 = 1, hour: u8 = 0, minute: u8 = 0, second: u8 = 0 };

fn stampBytes(s: Stamp) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(i16, b[0..2], s.year, .little);
    b[2] = s.month;
    b[3] = s.day;
    b[4] = s.hour;
    b[5] = s.minute;
    b[6] = s.second;
    b[7] = 0;
    return b;
}

fn dbToAmp(db: f64) f64 {
    return std.math.pow(f64, 10, db / 20);
}
fn ampToDb(a: f64) f64 {
    return if (a <= 1e-8) -144 else 20 * std.math.log10(a);
}

/// A value as an AAF Rational with a fixed denominator.
fn rational(v: f64) [2]i32 {
    const den: i32 = 1_000_000;
    const x = std.math.clamp(v * den, -2.0e9, 2.0e9);
    return .{ @intFromFloat(@round(x)), den };
}
fn rationalBytes(r: [2]i32) [8]u8 {
    var b: [8]u8 = undefined;
    std.mem.writeInt(i32, b[0..4], r[0], .little);
    std.mem.writeInt(i32, b[4..8], r[1], .little);
    return b;
}
fn readRational(b: []const u8) ?f64 {
    if (b.len < 8) return null;
    const n = std.mem.readInt(i32, b[0..4], .little);
    const d = std.mem.readInt(i32, b[4..8], .little);
    if (d == 0) return null;
    return @as(f64, @floatFromInt(n)) / @as(f64, @floatFromInt(d));
}
pub fn readI64(b: ?[]const u8) ?i64 {
    const x = b orelse return null;
    return switch (x.len) {
        8 => std.mem.readInt(i64, x[0..8], .little),
        4 => std.mem.readInt(i32, x[0..4], .little),
        else => null,
    };
}
fn readU32(b: ?[]const u8) ?u32 {
    const x = b orelse return null;
    return switch (x.len) {
        4 => std.mem.readInt(u32, x[0..4], .little),
        2 => std.mem.readInt(u16, x[0..2], .little),
        1 => x[0],
        8 => @truncate(std.mem.readInt(u64, x[0..8], .little)),
        else => null,
    };
}

/// Indirect value: 0x4C, type AUID, value bytes.
fn indirect(a: std.mem.Allocator, typ: Auid, val: []const u8) ![]u8 {
    const out = try a.alloc(u8, 17 + val.len);
    out[0] = 0x4C;
    @memcpy(out[1..17], &typ);
    @memcpy(out[17..], val);
    return out;
}
const Indirect = struct { typ: Auid, val: []const u8 };
fn readIndirect(b: []const u8) ?Indirect {
    if (b.len < 17) return null;
    return .{ .typ = b[1..17].*, .val = b[17..] };
}
fn indirectNumber(b: []const u8) ?f64 {
    const v = readIndirect(b) orelse return null;
    if (std.mem.eql(u8, &v.typ, &ids.type_rational)) return readRational(v.val);
    if (v.val.len == 4) return @floatFromInt(std.mem.readInt(i32, v.val[0..4], .little));
    if (v.val.len == 8) return readRational(v.val);
    return null;
}

/// MobID: SMPTE UMID label (as pyaaf2/the AAF SDK write it), length 0x13, instance 0,
/// material = a version-4-shaped id derived from `seed` (deterministic exports).
fn mobId(seed: []const u8, n: u64) [32]u8 {
    var id: [32]u8 = .{ 0x06, 0x0A, 0x2B, 0x34, 0x01, 0x01, 0x01, 0x05, 0x01, 0x01, 0x0F, 0x20, 0x13, 0, 0, 0 } ++ [_]u8{0} ** 16;
    var h = std.crypto.hash.Blake3.init(.{});
    h.update(seed);
    var nb: [8]u8 = undefined;
    std.mem.writeInt(u64, &nb, n, .little);
    h.update(&nb);
    var m: [16]u8 = undefined;
    h.final(&m);
    m[7] = (m[7] & 0x0F) | 0x40; // Data3 high nibble = version 4 (Data3 is little-endian)
    m[8] = (m[8] & 0x3F) | 0x80; // variant
    @memcpy(id[16..32], &m);
    return id;
}

pub fn weakDef(path_last: u16, key: *const Auid) store.Weak {
    const paths = struct {
        const data = [_]u16{ 0x0002, 0x3B04, 0x2605 };
        const op = [_]u16{ 0x0002, 0x3B04, 0x2603 };
        const container = [_]u16{ 0x0002, 0x3B04, 0x2608 };
        const interp = [_]u16{ 0x0002, 0x3B04, 0x2609 };
    };
    const path: []const u16 = switch (path_last) {
        0x2605 => &paths.data,
        0x2603 => &paths.op,
        0x2608 => &paths.container,
        else => &paths.interp,
    };
    return .{ .path = path, .key_pid = pid.def_id, .key = key };
}

// ===================================================================================== export

pub const MediaMode = enum {
    /// PCM inside the .aaf (one self-contained file).
    embed,
    /// file:// links to the project's media files (absolute paths).
    link,
};

pub const ExportOptions = struct {
    media: MediaMode = .embed,
    markers: []const Marker = &.{},
    /// CFB 4 (4096-byte sectors, the usual "4K" AAF) or 3 (512).
    version: u16 = 4,
    stamp: Stamp = .{},
    sequence_name: ?[]const u8 = null,
};

pub const Counts = struct {
    tracks: usize = 0,
    clips: usize = 0,
    media: usize = 0,
    fades: usize = 0,
    clip_gain: usize = 0,
    gain_envelopes: usize = 0,
    markers: usize = 0,
    crossfades: usize = 0,
    missing_media: usize = 0,
};

pub const Report = struct {
    arena: std.heap.ArenaAllocator,
    counts: Counts = .{},
    /// One line per thing that was approximated, skipped or not carried.
    lines: std.ArrayList([]const u8) = .empty,
    /// Import: markers found (the project model has no markers yet, A54/G2).
    markers: std.ArrayList(Marker) = .empty,
    /// Import: media that could not be read (placeholders were added).
    missing: std.ArrayList([]const u8) = .empty,
    sample_rate: f64 = 0,
    tempo_bpm: f64 = 120,
    sequence_name: []const u8 = "",
    creator: []const u8 = "",

    pub fn deinit(r: *Report) void {
        r.arena.deinit();
        r.* = undefined;
    }
    fn line(r: *Report, comptime f: []const u8, args: anytype) !void {
        const a = r.arena.allocator();
        try r.lines.append(a, try std.fmt.allocPrint(a, f, args));
    }
};

/// Where the exporter gets each media file's audio.
pub const MediaSource = struct {
    ctx: ?*anyopaque = null,
    /// Decoded audio of a media id (caller of `render` frees nothing; the exporter frees with
    /// `Audio.deinit`). null = unreadable (the clip is still written, linked to the path).
    audio: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, m: *const P.Media) ?wav.Audio,
    /// Absolute path of a media file (for links).
    path: *const fn (ctx: ?*anyopaque, a: std.mem.Allocator, m: *const P.Media) []const u8,
};

pub const Rendered = struct {
    bytes: []u8,
    report: Report,

    pub fn deinit(r: *Rendered, gpa: std.mem.Allocator) void {
        gpa.free(r.bytes);
        r.report.deinit();
    }
};

pub const Ex = struct {
    gpa: std.mem.Allocator,
    g: *Graph,
    p: *const core.Project,
    opts: ExportOptions,
    src: MediaSource,
    report: *Report,
    rate: f64,
    seed: []const u8,
    next_mob: u64 = 1,
    mobs: std.ArrayList(*Obj) = .empty,
    essence: std.ArrayList(*Obj) = .empty,
    /// media id → master mob id (0 = not built yet)
    masters: std.AutoHashMapUnmanaged(core.MediaId, [32]u8) = .empty,
    used_defs: struct { gain: bool = false, pan: bool = false, dissolve: bool = false, linear: bool = false, descriptive: bool = false, external: bool = false, aaf: bool = false } = .{},

    fn a(x: *Ex) std.mem.Allocator {
        return x.g.alloc();
    }

    fn component(x: *Ex, class: Auid, dd: *const Auid, len: i64) !*Obj {
        const o = try x.g.new(class);
        try x.g.set(o, pid.data_definition, .{ .weak = weakDef(0x2605, dd) });
        try x.g.setInt(o, pid.length, i64, len);
        return o;
    }

    fn tagged(x: *Ex, name: []const u8, value: []const u8) !*Obj {
        const t = try x.g.new(ids.tagged_value);
        try x.g.setString(t, pid.tv_name, name);
        try x.g.set(t, pid.tv_value, .{ .data = try indirect(x.a(), ids.type_string, try store.utf16z(x.a(), value)) });
        return t;
    }

    fn newMob(x: *Ex, class: Auid, name: []const u8) !*Obj {
        const m = try x.g.new(class);
        const id = mobId(x.seed, x.next_mob);
        x.next_mob += 1;
        try x.g.setBytes(m, pid.mob_id, &id);
        try x.g.setString(m, pid.mob_name, name);
        const st = stampBytes(x.opts.stamp);
        try x.g.setBytes(m, pid.mob_last_modified, &st);
        try x.g.setBytes(m, pid.creation_time, &st);
        try x.mobs.append(x.a(), m);
        return m;
    }

    fn timelineSlot(x: *Ex, id: u32, name: []const u8, rate: [2]i32, seg: *Obj, track_no: ?u32) !*Obj {
        const s = try x.g.new(ids.timeline_mob_slot);
        try x.g.setInt(s, pid.slot_id, u32, id);
        try x.g.setString(s, pid.slot_name, name);
        try x.g.setBytes(s, pid.edit_rate, &rationalBytes(rate));
        try x.g.setInt(s, pid.origin, i64, 0);
        try x.g.set(s, pid.segment, .{ .strong = seg });
        if (track_no) |n| try x.g.setInt(s, pid.physical_track_number, u32, n);
        return s;
    }

    fn rateOf(r: f64) [2]i32 {
        return .{ @intFromFloat(@round(r)), 1 };
    }

    /// Master + file source mob (+ essence) for a media file, once.
    fn master(x: *Ex, m: *const P.Media) ![32]u8 {
        if (x.masters.get(m.id)) |id| return id;
        const base = std.fs.path.stem(m.path.slice());
        const frames: i64 = @intCast(m.frames);
        const ch: u32 = @max(1, m.channels);
        // file source mob
        const fsm = try x.newMob(ids.source_mob, base);
        const fclip = try x.component(ids.source_clip, &ids.dd_sound, frames);
        try x.g.setBytes(fclip, pid.source_id, &([_]u8{0} ** 32));
        try x.g.setInt(fclip, pid.source_mob_slot_id, u32, 0);
        try x.g.setInt(fclip, pid.start_time, i64, 0);
        const fslot = try x.timelineSlot(1, "", rateOf(m.sample_rate), fclip, null);
        try x.g.set(fsm, pid.slots, .{ .vector = try x.a().dupe(*Obj, &.{fslot}) });
        var desc: *Obj = undefined;
        const audio = if (x.opts.media == .embed) x.src.audio(x.src.ctx, x.gpa, m) else null;
        var embedded = false;
        if (x.opts.media == .embed) {
            if (audio) |au| {
                var aud = au;
                defer aud.deinit(x.gpa);
                desc = try x.g.new(ids.pcm_descriptor);
                const nch: u32 = @intCast(aud.channels.len);
                try x.g.setBytes(desc, pid.sample_rate, &rationalBytes(rateOf(m.sample_rate)));
                try x.g.setInt(desc, pid.file_length, i64, @intCast(aud.frames()));
                try x.g.set(desc, pid.container_format, .{ .weak = weakDef(0x2608, &ids.cd_aaf) });
                try x.g.setInt(desc, pid.quantization_bits, u32, 24);
                try x.g.setBytes(desc, pid.audio_sampling_rate, &rationalBytes(rateOf(m.sample_rate)));
                try x.g.setInt(desc, pid.channels, u32, nch);
                try x.g.setInt(desc, pid.block_align, u16, @intCast(3 * nch));
                try x.g.setInt(desc, pid.average_bps, u32, @intFromFloat(@round(m.sample_rate * 3 * @as(f64, @floatFromInt(nch)))));
                const pcm = try x.a().alloc(u8, aud.frames() * nch * 3);
                const views = try x.gpa.alloc([]const f32, aud.channels.len);
                defer x.gpa.free(views);
                for (aud.channels, views) |c, *v| v.* = c;
                wav.encodeFrames(.pcm24, views, 0, aud.frames(), pcm);
                const ed = try x.g.new(ids.essence_data);
                const fsm_id = fsm.data(pid.mob_id).?;
                try x.g.setBytes(ed, pid.ed_mob_id, fsm_id);
                try x.g.set(ed, pid.ed_data, .{ .stream = pcm });
                try x.essence.append(x.a(), ed);
                x.used_defs.aaf = true;
                embedded = true;
            }
        }
        if (!embedded) {
            if (x.opts.media == .embed) {
                try x.report.line("{s}: media not readable, linked instead of embedded", .{m.path.slice()});
                x.report.counts.missing_media += 1;
            }
            desc = try x.g.new(ids.wave_descriptor);
            try x.g.setBytes(desc, pid.sample_rate, &rationalBytes(rateOf(m.sample_rate)));
            try x.g.setInt(desc, pid.file_length, i64, frames);
            try x.g.set(desc, pid.container_format, .{ .weak = weakDef(0x2608, &ids.cd_external) });
            x.used_defs.external = true;
            // Summary: the file's RIFF header up to and including the fmt chunk
            const h = wav.header(.pcm24, @intCast(ch), @intFromFloat(@round(m.sample_rate)), m.frames);
            try x.g.setBytes(desc, pid.wave_summary, h[0..36]);
            const loc = try x.g.new(ids.network_locator);
            const path = x.src.path(x.src.ctx, x.a(), m);
            try x.g.setString(loc, pid.url_string, try fileUrl(x.a(), path));
            try x.g.set(desc, pid.locator, .{ .vector = try x.a().dupe(*Obj, &.{loc}) });
        }
        try x.g.set(fsm, pid.essence_description, .{ .strong = desc });
        // master mob, edit rate = the sequence's
        const mm = try x.newMob(ids.master_mob, base);
        const len_seq: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(frames)) * x.rate / m.sample_rate));
        const mclip = try x.component(ids.source_clip, &ids.dd_sound, len_seq);
        try x.g.setBytes(mclip, pid.source_id, fsm.data(pid.mob_id).?);
        try x.g.setInt(mclip, pid.source_mob_slot_id, u32, 1);
        try x.g.setInt(mclip, pid.start_time, i64, 0);
        const mslot = try x.timelineSlot(1, "", rateOf(x.rate), mclip, 1);
        try x.g.set(mm, pid.slots, .{ .vector = try x.a().dupe(*Obj, &.{mslot}) });
        var id: [32]u8 = undefined;
        @memcpy(&id, mm.data(pid.mob_id).?);
        try x.masters.put(x.a(), m.id, id);
        x.report.counts.media += 1;
        return id;
    }

    fn samples(x: *Ex, t: core.Tick) i64 {
        return @intFromFloat(@round(time.tickToSample(t, x.p.tempo_bpm, x.rate)));
    }

    fn constParam(x: *Ex, def: Auid, v: f64) !*Obj {
        const c = try x.g.new(ids.constant_value);
        try x.g.setBytes(c, pid.parameter_definition, &def);
        try x.g.set(c, pid.constant_value, .{ .data = try indirect(x.a(), ids.type_rational, &rationalBytes(rational(v))) });
        return c;
    }

    const Pt = struct { t: f64, v: f64 };
    fn varyingParam(x: *Ex, def: Auid, pts: []const Pt) !*Obj {
        const vv = try x.g.new(ids.varying_value);
        try x.g.setBytes(vv, pid.parameter_definition, &def);
        try x.g.set(vv, pid.interpolation, .{ .weak = weakDef(0x2609, &ids.interp_linear) });
        x.used_defs.linear = true;
        const list = try x.a().alloc(*Obj, pts.len);
        for (pts, list) |pt, *o| {
            o.* = try x.g.new(ids.control_point);
            try x.g.set(o.*, pid.cp_value, .{ .data = try indirect(x.a(), ids.type_rational, &rationalBytes(rational(pt.v))) });
            try x.g.setBytes(o.*, pid.cp_time, &rationalBytes(rational(pt.t)));
        }
        try x.g.set(vv, pid.point_list, .{ .vector = list });
        return vv;
    }

    fn opGroup(x: *Ex, op: *const Auid, len: i64, input: ?*Obj, params: []const *Obj) !*Obj {
        const og = try x.component(ids.operation_group, &ids.dd_sound, len);
        try x.g.set(og, pid.operation, .{ .weak = weakDef(0x2603, op) });
        if (input) |i| try x.g.set(og, pid.input_segments, .{ .vector = try x.a().dupe(*Obj, &.{i}) });
        if (params.len > 0) try x.g.set(og, pid.parameters, .{ .set = .{ .key_pid = pid.def_id, .key_size = 16, .items = try x.a().dupe(*Obj, params), .key_src = pid.parameter_definition } });
        return og;
    }

    /// Fade transition (`fade_in` true: Filler → clip).
    pub fn fadeTransition(x: *Ex, len: i64, shape: P.FadeShape, fade_in: bool) !*Obj {
        x.used_defs.dissolve = true;
        var pts: [9]Pt = undefined;
        for (&pts, 0..) |*pt, k| {
            const t = @as(f64, @floatFromInt(k)) / 8.0;
            // Level = the incoming segment's level: the clip (fade in) or the filler (fade out)
            pt.* = .{ .t = t, .v = if (fade_in) curve(shape, t) else 1 - curve(shape, 1 - t) };
        }
        const level = try x.varyingParam(ids.par_level, &pts);
        const og = try x.opGroup(&ids.op_mono_dissolve, len, null, &.{level});
        try x.g.set(og, pid.component_user_comments, .{ .vector = try x.a().dupe(*Obj, &.{try x.tagged("3DAW FadeShape", @tagName(shape))}) });
        const tr = try x.component(ids.transition, &ids.dd_sound, len);
        try x.g.set(tr, pid.transition_operation_group, .{ .strong = og });
        try x.g.setInt(tr, pid.cut_point, i64, @divTrunc(len, 2));
        x.report.counts.fades += 1;
        return tr;
    }

    fn track(x: *Ex, t: *const P.Track, slot_no: u32) !*Obj {
        const ar = x.a();
        // main-playlist clips, in time order; overlaps are cut (later clip wins)
        var clips: std.ArrayList(P.Clip) = .empty;
        var alt: usize = 0;
        for (t.clips.items) |c| {
            if (c.lane != P.none) {
                alt += 1;
                continue;
            }
            try clips.append(ar, c);
        }
        if (alt > 0) try x.report.line("{s}: {d} clip(s) on alternate playlists not exported (AAF carries the main playlist)", .{ t.name.slice(), alt });
        std.mem.sort(P.Clip, clips.items, {}, struct {
            fn lt(_: void, l: P.Clip, r: P.Clip) bool {
                return l.start < r.start;
            }
        }.lt);
        var comps: std.ArrayList(*Obj) = .empty;
        var pos: i64 = 0; // sequence end so far (edit units)
        var pending_out: i64 = 0; // fade-out of the previous clip still to overlap the next filler
        var total: i64 = 0;
        var warped: usize = 0;
        for (clips.items, 0..) |c, ci| {
            const m = x.p.findMedia(c.media) orelse {
                try x.report.line("{s}: clip {s} has no media, skipped", .{ t.name.slice(), c.name.slice() });
                continue;
            };
            if (c.warp.on) warped += 1;
            var start = x.samples(c.start);
            var len = x.samples(c.length);
            var off_media: f64 = @floatFromInt(c.offset);
            if (start < pos) { // overlap: trim this clip's head
                const cut = pos - start;
                if (cut >= len) {
                    try x.report.line("{s}: clip {s} hidden under the previous clip, skipped", .{ t.name.slice(), c.name.slice() });
                    continue;
                }
                start = pos;
                len -= cut;
                off_media += @as(f64, @floatFromInt(cut)) * m.sample_rate / x.rate;
                try x.report.line("{s}: clip {s} overlapped the previous clip; its start was trimmed", .{ t.name.slice(), c.name.slice() });
            }
            // a later clip that overlaps this one trims its tail
            if (ci + 1 < clips.items.len) {
                const nx = x.samples(clips.items[ci + 1].start);
                if (nx < start + len and nx > start) len = nx - start;
            }
            const fi = @min(x.samples(c.fade_in), len);
            const fo = @min(x.samples(c.fade_out), len - fi);
            const gap = start - pos;
            if (gap > 0 or fi > 0 or pending_out > 0) {
                try comps.append(ar, try x.component(ids.filler, &ids.dd_sound, gap + pending_out + fi));
                total += gap + pending_out + fi;
            }
            if (fi > 0) {
                try comps.append(ar, try x.fadeTransition(fi, c.fade_shape, true));
                total -= fi;
            }
            const mid = try x.master(m);
            const sc = try x.component(ids.source_clip, &ids.dd_sound, len);
            try x.g.setBytes(sc, pid.source_id, &mid);
            try x.g.setInt(sc, pid.source_mob_slot_id, u32, 1);
            try x.g.setInt(sc, pid.start_time, i64, @intFromFloat(@round(off_media * x.rate / m.sample_rate)));
            try x.g.set(sc, pid.component_user_comments, .{ .vector = try ar.dupe(*Obj, &.{try x.tagged("3DAW ClipName", c.name.slice())}) });
            const seg = try x.clipGain(t, &c, m, sc, len, off_media);
            try comps.append(ar, seg);
            total += len;
            pos = start + len;
            x.report.counts.clips += 1;
            if (fo > 0) {
                try comps.append(ar, try x.fadeTransition(fo, c.fade_shape, false));
                total -= fo;
                pending_out = fo;
            } else pending_out = 0;
        }
        if (pending_out > 0) {
            try comps.append(ar, try x.component(ids.filler, &ids.dd_sound, pending_out));
            total += pending_out;
        }
        // a fade-out is appended as clip, Transition, Filler (the Filler also covers the next
        // clip's fade-in): the order AAF wants
        if (warped > 0) try x.report.line("{s}: {d} warped clip(s) exported at their unwarped speed (AAF has no warp)", .{ t.name.slice(), warped });
        const seq = try x.component(ids.sequence, &ids.dd_sound, total);
        try x.g.set(seq, pid.components, .{ .vector = comps.items });
        var seg: *Obj = seq;
        if (@abs(t.pan) > 1e-4) {
            x.used_defs.pan = true;
            seg = try x.opGroup(&ids.op_mono_pan, total, seg, &.{try x.constParam(ids.par_pan, (std.math.clamp(t.pan, -1, 1) + 1) / 2)});
        }
        if (@abs(t.gain_db) > 1e-4) {
            x.used_defs.gain = true;
            seg = try x.opGroup(&ids.op_mono_gain, total, seg, &.{try x.constParam(ids.par_amplitude, dbToAmp(t.gain_db))});
        }
        x.report.counts.tracks += 1;
        if (t.mute or t.solo) try x.report.line("{s}: mute/solo state not carried", .{t.name.slice()});
        if (t.devices.items.len > 0) try x.report.line("{s}: {d} device(s)/plug-in(s) not carried (AAF has no inserts)", .{ t.name.slice(), t.devices.items.len });
        if (t.auto_lanes.items.len > 0) try x.report.line("{s}: automation not exported yet", .{t.name.slice()});
        return x.timelineSlot(slot_no, t.name.slice(), rateOf(x.rate), seg, slot_no);
    }

    /// Clip gain: static `gain_db` and the A54 envelope as one MonoAudioGain around the clip.
    fn clipGain(x: *Ex, t: *const P.Track, c: *const P.Clip, m: *const P.Media, sc: *Obj, len: i64, off_media: f64) !*Obj {
        const key = P.contentKey(c.link, c.id);
        var pts: std.ArrayList(P.GainPoint) = .empty;
        for (t.gain_points.items) |g| if (g.clip == key) try pts.append(x.a(), g);
        if (pts.items.len == 0) {
            if (@abs(c.gain_db) < 1e-4) return sc;
            x.used_defs.gain = true;
            x.report.counts.clip_gain += 1;
            return x.opGroup(&ids.op_mono_gain, len, sc, &.{try x.constParam(ids.par_amplitude, dbToAmp(c.gain_db))});
        }
        std.mem.sort(P.GainPoint, pts.items, {}, struct {
            fn lt(_: void, l: P.GainPoint, r: P.GainPoint) bool {
                return l.frame < r.frame;
            }
        }.lt);
        const len_media = @as(f64, @floatFromInt(len)) * m.sample_rate / x.rate;
        var out: std.ArrayList(Pt) = .empty;
        const envAt = struct {
            fn f(ps: []const P.GainPoint, fr: f64) f64 {
                if (fr <= @as(f64, @floatFromInt(ps[0].frame))) return ps[0].db;
                for (ps[1..], 0..) |q, i| {
                    const p0 = ps[i];
                    const qf: f64 = @floatFromInt(q.frame);
                    if (fr <= qf) {
                        const pf: f64 = @floatFromInt(p0.frame);
                        const u = if (qf > pf) (fr - pf) / (qf - pf) else 1;
                        return p0.db + (q.db - p0.db) * u;
                    }
                }
                return ps[ps.len - 1].db;
            }
        }.f;
        try out.append(x.a(), .{ .t = 0, .v = dbToAmp(c.gain_db + envAt(pts.items, off_media)) });
        for (pts.items) |g| {
            const tt = (@as(f64, @floatFromInt(g.frame)) - off_media) / len_media;
            if (tt <= 0 or tt >= 1) continue;
            try out.append(x.a(), .{ .t = tt, .v = dbToAmp(c.gain_db + g.db) });
        }
        try out.append(x.a(), .{ .t = 1, .v = dbToAmp(c.gain_db + envAt(pts.items, off_media + len_media)) });
        x.used_defs.gain = true;
        x.report.counts.gain_envelopes += 1;
        return x.opGroup(&ids.op_mono_gain, len, sc, &.{try x.varyingParam(ids.par_amplitude, out.items)});
    }

    fn markerSlot(x: *Ex, slot_no: u32) !*Obj {
        x.used_defs.descriptive = true;
        const list = try x.a().alloc(*Obj, x.opts.markers.len);
        for (x.opts.markers, list) |mk, *o| {
            o.* = try x.component(ids.descriptive_marker, &ids.dd_descriptive, 1);
            try x.g.setInt(o.*, pid.position, i64, mk.sample);
            try x.g.setString(o.*, pid.comment, mk.name);
            if (mk.comment.len > 0) try x.g.set(o.*, pid.component_user_comments, .{ .vector = try x.a().dupe(*Obj, &.{try x.tagged("Comment", mk.comment)}) });
            x.report.counts.markers += 1;
        }
        const seq = try x.component(ids.sequence, &ids.dd_descriptive, 0);
        try x.g.set(seq, pid.components, .{ .vector = list });
        const s = try x.g.new(ids.event_mob_slot);
        try x.g.setInt(s, pid.slot_id, u32, slot_no);
        try x.g.setString(s, pid.slot_name, "Markers");
        try x.g.setBytes(s, pid.event_edit_rate, &rationalBytes(rateOf(x.rate)));
        try x.g.set(s, pid.segment, .{ .strong = seq });
        return s;
    }

    fn defObj(x: *Ex, class: Auid, id: Auid, name: []const u8, desc: []const u8) !*Obj {
        const d = try x.g.new(class);
        try x.g.setBytes(d, pid.def_id, &id);
        try x.g.setString(d, pid.def_name, name);
        try x.g.setString(d, pid.def_description, desc);
        return d;
    }

    fn opDef(x: *Ex, id: Auid, name: []const u8, inputs: i32) !*Obj {
        const d = try x.defObj(ids.operation_definition, id, name, "");
        try x.g.set(d, pid.opdef_data_definition, .{ .weak = weakDef(0x2605, &ids.dd_sound) });
        try x.g.setInt(d, pid.opdef_is_time_warp, u8, 0);
        try x.g.setBytes(d, pid.opdef_category, &ids.op_category_effect);
        try x.g.setInt(d, pid.opdef_number_inputs, i32, inputs);
        try x.g.setInt(d, pid.opdef_bypass, u32, 1);
        return d;
    }

    pub fn dictionary(x: *Ex) !*Obj {
        const ar = x.a();
        const d = try x.g.new(ids.dictionary);
        var dds: std.ArrayList(*Obj) = .empty;
        try dds.append(ar, try x.defObj(ids.data_definition, ids.dd_sound, "DataDef_Sound", "Sound data"));
        try dds.append(ar, try x.defObj(ids.data_definition, ids.dd_legacy_sound, "DataDef_LegacySound", "Sound data (legacy)"));
        if (x.used_defs.descriptive) try dds.append(ar, try x.defObj(ids.data_definition, ids.dd_descriptive, "DataDef_DescriptiveMetadata", "Descriptive metadata"));
        try x.g.set(d, pid.data_definitions, .{ .set = .{ .key_pid = pid.def_id, .key_size = 16, .items = dds.items } });
        var cds: std.ArrayList(*Obj) = .empty;
        try cds.append(ar, try x.defObj(ids.container_definition, ids.cd_external, "External", ""));
        try cds.append(ar, try x.defObj(ids.container_definition, ids.cd_aaf, "AAF", ""));
        try x.g.set(d, pid.container_definitions, .{ .set = .{ .key_pid = pid.def_id, .key_size = 16, .items = cds.items } });
        var ops: std.ArrayList(*Obj) = .empty;
        if (x.used_defs.gain) try ops.append(ar, try x.opDef(ids.op_mono_gain, "Mono Audio Gain", 1));
        if (x.used_defs.pan) try ops.append(ar, try x.opDef(ids.op_mono_pan, "Mono Audio Pan", 1));
        if (x.used_defs.dissolve) try ops.append(ar, try x.opDef(ids.op_mono_dissolve, "Mono Audio Dissolve", 2));
        if (ops.items.len > 0) try x.g.set(d, pid.operation_definitions, .{ .set = .{ .key_pid = pid.def_id, .key_size = 16, .items = ops.items } });
        if (x.used_defs.linear) try x.g.set(d, pid.interpolation_definitions, .{ .set = .{ .key_pid = pid.def_id, .key_size = 16, .items = try ar.dupe(*Obj, &.{try x.defObj(ids.interpolation_definition, ids.interp_linear, "LinearInterp", "")}) } });
        return d;
    }
};

fn curve(shape: P.FadeShape, x_in: f64) f64 {
    const x = std.math.clamp(x_in, 0, 1);
    return switch (shape) {
        .linear => x,
        .equal_power => @sin(x * std.math.pi / 2),
        .s_curve => 0.5 - 0.5 * @cos(x * std.math.pi),
    };
}

/// `file:///abs/path` with RFC 3986 percent-encoding (UTF-8 bytes).
pub fn fileUrl(a: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "file://");
    if (path.len == 0 or path[0] != '/') try out.append(a, '/');
    for (path) |ch| {
        const keep = std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "/-._~", ch) != null;
        if (keep) try out.append(a, ch) else try out.print(a, "%{X:0>2}", .{ch});
    }
    return out.toOwnedSlice(a);
}

/// Path of a `file:` URL (percent-decoded); `file://host/...` keeps the path part.
pub fn urlPath(a: std.mem.Allocator, url: []const u8) ![]u8 {
    var s = url;
    if (std.ascii.startsWithIgnoreCase(s, "file://")) {
        s = s[7..];
        if (s.len > 0 and s[0] != '/') s = if (std.mem.indexOfScalar(u8, s, '/')) |k| s[k..] else "";
    } else if (std.ascii.startsWithIgnoreCase(s, "file:")) s = s[5..];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |v| {
                try out.append(a, v);
                i += 2;
                continue;
            } else |_| {}
        }
        try out.append(a, s[i]);
    }
    // Windows drive paths: "/C:/x" → "C:/x"
    if (out.items.len >= 3 and out.items[0] == '/' and out.items[2] == ':') _ = out.orderedRemove(0);
    return out.toOwnedSlice(a);
}

/// Build the AAF bytes for `p` (pure apart from `src`).
pub fn render(gpa: std.mem.Allocator, p: *const core.Project, src: MediaSource, opts: ExportOptions) !Rendered {
    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.deinit();
    var g = try Graph.init(gpa, ids.root);
    defer g.deinit();
    const seed = try std.fmt.allocPrint(g.alloc(), "{s}|{d}|{d}", .{ p.name.slice(), p.tracks.items.len, p.revision });
    var x: Ex = .{ .gpa = gpa, .g = &g, .p = p, .opts = opts, .src = src, .report = &report, .rate = p.sample_rate, .seed = seed };
    const ar = g.alloc();

    // the sequence
    const seq_name = opts.sequence_name orelse p.name.slice();
    const comp = try x.newMob(ids.composition_mob, seq_name);
    var slots: std.ArrayList(*Obj) = .empty;
    var n: u32 = 1;
    var skipped: [4]usize = .{ 0, 0, 0, 0 };
    for (p.tracks.items) |*t| {
        if (t.role != .normal) {
            skipped[@intFromEnum(t.role)] += 1;
            continue;
        }
        if (t.kind != .audio) {
            skipped[3] += 1;
            continue;
        }
        try slots.append(ar, try x.track(t, n));
        n += 1;
    }
    if (skipped[1] > 0) try report.line("{d} group track(s) not exported (no buses in AAF); their child tracks are", .{skipped[1]});
    if (skipped[2] > 0) try report.line("{d} return track(s) not exported; sends are not carried", .{skipped[2]});
    if (skipped[3] > 0) try report.line("{d} MIDI track(s) not exported (use Export MIDI)", .{skipped[3]});
    if (opts.markers.len > 0) try slots.append(ar, try x.markerSlot(n));
    try g.set(comp, pid.slots, .{ .vector = slots.items });
    var tb: [32]u8 = undefined;
    var mb: [8]u8 = undefined;
    try g.set(comp, pid.user_comments, .{ .vector = try ar.dupe(*Obj, &.{
        try x.tagged("3DAW Tempo", try std.fmt.bufPrint(&tb, "{d}", .{p.tempo_bpm})),
        try x.tagged("3DAW BeatsPerBar", try std.fmt.bufPrint(&mb, "{d}", .{p.beats_per_bar})),
    }) });
    // the CompositionMob first in the set, as editors list it
    if (std.mem.indexOfScalar(*Obj, x.mobs.items, comp)) |k| std.mem.rotate(*Obj, x.mobs.items[0 .. k + 1], k);

    // header
    const header = try g.new(ids.header);
    try g.set(g.root, pid.header, .{ .strong = header });
    try g.set(g.root, pid.meta_dictionary, .{ .strong = try g.new(ids.meta_dictionary) });
    try g.setInt(header, pid.byte_order, i16, 0x4949);
    const st = stampBytes(opts.stamp);
    try g.setBytes(header, pid.last_modified, &st);
    try g.setBytes(header, pid.version, &.{ 1, 2 });
    try g.setInt(header, pid.object_model_version, u32, 1);
    try g.setBytes(header, pid.operational_pattern, &ids.op_edit_protocol);
    const ident = try g.new(ids.identification);
    try g.setString(ident, pid.company_name, "3DAW");
    try g.setString(ident, pid.product_name, "3DAW");
    try g.setString(ident, pid.product_version_string, "0.1");
    try g.setBytes(ident, pid.product_id, &ids.product_3daw);
    try g.setBytes(ident, pid.date, &st);
    try g.setString(ident, pid.platform, "3DAW (Zig)");
    var gen: Auid = undefined;
    @memcpy(&gen, mobId(seed, 0)[16..32]);
    try g.setBytes(ident, pid.generation_auid, &gen);
    try g.set(header, pid.identification_list, .{ .vector = try ar.dupe(*Obj, &.{ident}) });
    const content = try g.new(ids.content_storage);
    try g.set(content, pid.mobs, .{ .set = .{ .key_pid = pid.mob_id, .key_size = 32, .items = x.mobs.items } });
    if (x.essence.items.len > 0) try g.set(content, pid.essence_data, .{ .set = .{ .key_pid = pid.ed_mob_id, .key_size = 32, .items = x.essence.items } });
    try g.set(header, pid.content, .{ .strong = content });
    try g.set(header, pid.dictionary, .{ .strong = try x.dictionary() });

    const bytes = try store.write(gpa, &g, .{
        .version = opts.version,
        .root_clsid = ids.root,
        .header_clsid = if (opts.version == 4) ids.signature_4k else ids.signature_512,
        .names = pidName,
    });
    report.sample_rate = p.sample_rate;
    report.tempo_bpm = p.tempo_bpm;
    return .{ .bytes = bytes, .report = report };
}

/// Write `p` (folder `project_dir`) as `aaf_path`. Media is read from the project folder.
pub fn exportAaf(gpa: std.mem.Allocator, io: Io, p: *const core.Project, project_dir: []const u8, aaf_path: []const u8, opts: ExportOptions) !Report {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const proj_abs = Io.Dir.cwd().realPathFileAlloc(io, project_dir, scratch.allocator()) catch try scratch.allocator().dupe(u8, project_dir);
    const Ctx = struct {
        io: Io,
        dir: []const u8,
        fn audio(c: ?*anyopaque, g: std.mem.Allocator, m: *const P.Media) ?wav.Audio {
            const self: *@This() = @ptrCast(@alignCast(c.?));
            const full = std.fs.path.join(g, &.{ self.dir, m.path.slice() }) catch return null;
            defer g.free(full);
            return wav.readFile(g, self.io, Io.Dir.cwd(), full) catch null;
        }
        fn path(c: ?*anyopaque, a: std.mem.Allocator, m: *const P.Media) []const u8 {
            const self: *@This() = @ptrCast(@alignCast(c.?));
            return std.fs.path.join(a, &.{ self.dir, m.path.slice() }) catch m.path.slice();
        }
    };
    var ctx: Ctx = .{ .io = io, .dir = proj_abs };
    var r = try render(gpa, p, .{ .ctx = &ctx, .audio = Ctx.audio, .path = Ctx.path }, opts);
    defer gpa.free(r.bytes);
    errdefer r.report.deinit();
    if (std.fs.path.dirname(aaf_path)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = aaf_path, .data = r.bytes });
    return r.report;
}

// ===================================================================================== import

pub const ImportOptions = struct {
    /// Read essence and write media files (off: placeholders only, nothing written).
    write_media: bool = true,
};

pub const Result = struct {
    project: core.Project,
    report: Report,

    pub fn deinit(r: *Result, gpa: std.mem.Allocator) void {
        r.project.deinit(gpa);
        r.report.deinit();
    }
};

pub const ImportError = error{ NotAaf, BadAaf, NoSequence, ImportCommandRejected } || store.Error || std.mem.Allocator.Error;

pub fn importAaf(gpa: std.mem.Allocator, io: Io, aaf_path: []const u8, project_dir: []const u8, opts: ImportOptions) !Result {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, aaf_path, gpa, .limited(4 << 30));
    defer gpa.free(bytes);
    return importAafBytes(gpa, io, bytes, aaf_path, project_dir, opts);
}

const Rate = struct {
    num: f64,
    den: f64,
    fn hz(r: Rate) f64 {
        return r.num / r.den;
    }
    fn of(b: ?[]const u8) ?Rate {
        const x = b orelse return null;
        if (x.len < 8) return null;
        const n = std.mem.readInt(i32, x[0..4], .little);
        const d = std.mem.readInt(i32, x[4..8], .little);
        if (n <= 0 or d <= 0) return null;
        return .{ .num = @floatFromInt(n), .den = @floatFromInt(d) };
    }
};

const FileMedia = struct { id: core.MediaId, rate: f64 };

const Im = struct {
    gpa: std.mem.Allocator,
    io: Io,
    ar: std.mem.Allocator,
    p: *core.Project,
    report: *Report,
    opts: ImportOptions,
    aaf_dir: []const u8,
    project_dir: []const u8,
    mobs: std.AutoHashMapUnmanaged([32]u8, *Obj) = .empty,
    essence: std.AutoHashMapUnmanaged([32]u8, *Obj) = .empty,
    files: std.AutoHashMapUnmanaged([32]u8, FileMedia) = .empty,
    made_media_dir: bool = false,
    xfades: usize = 0,

    fn cmd(m: *Im, c: core.Command) !core.Id {
        return (m.p.apply(m.gpa, c) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.ImportCommandRejected,
        }).created;
    }

    fn isSound(o: *const Obj) bool {
        const w = o.weak(pid.data_definition) orelse return false;
        return std.mem.eql(u8, w.key, &ids.dd_sound) or std.mem.eql(u8, w.key, &ids.dd_legacy_sound);
    }

    fn len(o: *const Obj) i64 {
        return readI64(o.data(pid.length)) orelse 0;
    }

    fn opOf(o: *const Obj) ?[]const u8 {
        const w = o.weak(pid.operation) orelse return null;
        return w.key;
    }

    fn param(o: *const Obj, def: Auid) ?*Obj {
        for (o.items(pid.parameters)) |prm| if (prm.data(pid.parameter_definition)) |d| if (std.mem.eql(u8, d, &def)) return prm;
        return null;
    }

    fn tag(o: *const Obj, list_pid: u16, name: []const u8, a: std.mem.Allocator) ?[]const u8 {
        for (o.items(list_pid)) |tv| {
            const nb = tv.data(pid.tv_name) orelse continue;
            const n = store.fromUtf16(a, nb) catch continue;
            if (!std.mem.eql(u8, n, name)) continue;
            const v = readIndirect(tv.data(pid.tv_value) orelse continue) orelse continue;
            return store.fromUtf16(a, v.val) catch null;
        }
        return null;
    }

    /// Follow a SourceClip to the file it plays: returns the file mob and the offset in seconds.
    fn resolve(m: *Im, sc: *const Obj, rate: Rate) ?struct { file: *Obj, off: f64 } {
        var off: f64 = @as(f64, @floatFromInt(readI64(sc.data(pid.start_time)) orelse 0)) / rate.hz();
        var cur = sc;
        var depth: usize = 0;
        while (depth < 16) : (depth += 1) {
            const idb = cur.data(pid.source_id) orelse return null;
            if (idb.len != 32) return null;
            const mob = m.mobs.get(idb[0..32].*) orelse return null;
            if (mob.isA(ids.source_mob)) if (mob.strong(pid.essence_description)) |d| {
                if (d.data(pid.sample_rate) != null and !d.isA(ids.tape_descriptor) and !d.isA(ids.import_descriptor)) return .{ .file = mob, .off = off };
            };
            const want = readU32(cur.data(pid.source_mob_slot_id)) orelse 1;
            var next: ?*const Obj = null;
            var srate: Rate = .{ .num = 1, .den = 1 };
            for (mob.items(pid.slots)) |s| {
                if ((readU32(s.data(pid.slot_id)) orelse 0) != want) continue;
                srate = Rate.of(s.data(pid.edit_rate)) orelse srate;
                var seg = s.strong(pid.segment) orelse break;
                while (true) {
                    if (seg.isA(ids.sequence)) {
                        const cs = seg.items(pid.components);
                        if (cs.len == 0) break;
                        seg = cs[0];
                    } else if (seg.isA(ids.operation_group)) {
                        const ins = seg.items(pid.input_segments);
                        if (ins.len == 0) break;
                        seg = ins[0];
                    } else break;
                }
                if (seg.isA(ids.source_clip)) next = seg;
                break;
            }
            const n = next orelse return null;
            off += @as(f64, @floatFromInt(readI64(n.data(pid.start_time)) orelse 0)) / srate.hz();
            cur = n;
        }
        return null;
    }

    fn mediaName(m: *Im, id: core.MediaId, src: []const u8) ![]const u8 {
        var st = std.fs.path.stem(std.fs.path.basename(src));
        if (st.len == 0) st = "audio";
        const room = 48 - "media/0000-".len - ".wav".len;
        if (st.len > room) {
            var cut = room;
            while (cut > 0 and (st[cut] & 0xC0) == 0x80) cut -= 1;
            st = st[0..cut];
        }
        var clean = try m.ar.dupe(u8, st);
        for (clean) |*ch| if (ch.* == '/' or ch.* == '\\' or ch.* == ':' or ch.* < 0x20) {
            ch.* = '_';
        };
        _ = &clean;
        return std.fmt.allocPrint(m.ar, "media/{d:0>4}-{s}.wav", .{ id, clean });
    }

    fn writeMedia(m: *Im, rel: []const u8, bytes: []const u8) !void {
        var pd = try Io.Dir.cwd().createDirPathOpen(m.io, m.project_dir, .{});
        defer pd.close(m.io);
        if (!m.made_media_dir) {
            try pd.createDirPath(m.io, "media");
            m.made_media_dir = true;
        }
        try pd.writeFile(m.io, .{ .sub_path = rel, .data = bytes });
    }

    /// The project media for a file mob (decoded/copied once).
    fn media(m: *Im, file: *Obj) !FileMedia {
        const key = file.data(pid.mob_id).?[0..32].*;
        if (m.files.get(key)) |f| return f;
        const d = file.strong(pid.essence_description).?;
        const fallback: Rate = Rate.of(d.data(pid.sample_rate)) orelse .{ .num = 48000, .den = 1 };
        const rate = (Rate.of(d.data(pid.audio_sampling_rate)) orelse fallback).hz();
        var name = if (file.data(pid.mob_name)) |b| try store.fromUtf16(m.ar, b) else "audio";
        var ch: u32 = readU32(d.data(pid.channels)) orelse 1;
        var frames: u64 = @intCast(@max(0, readI64(d.data(pid.file_length)) orelse 0));
        const id: core.MediaId = @intCast(m.p.media.items.len + 1);
        var wav_bytes: ?[]u8 = null;
        var what: []const u8 = name;
        // embedded essence
        if (m.essence.get(key)) |ed| if (ed.get(pid.ed_data)) |v| if (v == .stream) {
            wav_bytes = m.embedded(d, v.stream, rate, &ch) catch null;
        };
        // linked files
        if (wav_bytes == null) for (d.items(pid.locator)) |loc| {
            const ub = loc.data(pid.url_string) orelse continue;
            const url = try store.fromUtf16(m.ar, ub);
            const path = try urlPath(m.ar, url);
            what = path;
            if (std.fs.path.stem(path).len > 0) name = std.fs.path.stem(path);
            const cands = [_][]const u8{ path, try std.fs.path.join(m.ar, &.{ m.aaf_dir, std.fs.path.basename(path) }), try std.fs.path.join(m.ar, &.{ m.aaf_dir, "Audio Files", std.fs.path.basename(path) }) };
            for (cands) |c| {
                const raw = Io.Dir.cwd().readFileAlloc(m.io, c, m.ar, .limited(4 << 30)) catch continue;
                if (wav.info(raw)) |_| {
                    wav_bytes = raw;
                } else |_| {
                    wav_bytes = als.aiffToWav(m.ar, raw) catch null;
                }
                if (wav_bytes != null) break;
            }
            if (wav_bytes != null) break;
        };
        const rel = try m.mediaName(id, name);
        if (wav_bytes) |wb| {
            const h = wav.info(wb) catch null;
            if (h) |hh| {
                ch = hh.channels;
                frames = hh.data.len / ((@as(usize, hh.bits) + 7) / 8 * hh.channels);
                if (m.opts.write_media) try m.writeMedia(rel, wb);
            }
        } else {
            m.report.counts.missing_media += 1;
            try m.report.missing.append(m.report.arena.allocator(), try m.report.arena.allocator().dupe(u8, what));
        }
        const got = try m.p.addMedia(m.gpa, rel, rate, @intCast(@max(1, @min(ch, 255))), @max(frames, 1));
        std.debug.assert(got == id);
        const f: FileMedia = .{ .id = id, .rate = rate };
        try m.files.put(m.ar, key, f);
        m.report.counts.media += 1;
        return f;
    }

    /// Embedded essence → WAV bytes. PCM: raw interleaved little-endian samples; a stream that
    /// starts with RIFF is a whole WAV file; WAVE descriptors give the format in their Summary.
    fn embedded(m: *Im, d: *const Obj, data: []const u8, rate: f64, ch_out: *u32) ![]u8 {
        if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF")) return m.ar.dupe(u8, data);
        var bits: u32 = readU32(d.data(pid.quantization_bits)) orelse 0;
        var ch: u32 = readU32(d.data(pid.channels)) orelse 1;
        var float = false;
        if (d.isA(ids.wave_descriptor)) if (d.data(pid.wave_summary)) |sum| {
            var buf: std.ArrayList(u8) = .empty;
            try buf.appendSlice(m.ar, sum);
            try buf.appendSlice(m.ar, "data\x00\x00\x00\x00");
            const h = wav.info(buf.items) catch return error.BadAaf;
            bits = h.bits;
            ch = h.channels;
            float = h.tag == 3;
        };
        if (d.isA(ids.aifc_descriptor)) return error.BadAaf; // big-endian essence: not handled
        if (bits == 0) bits = 24;
        if (ch == 0) ch = 1;
        const bps = (bits + 7) / 8;
        const frames = data.len / (bps * ch);
        // a WAV header in front of the raw data, in the file's own format
        var out = try m.ar.alloc(u8, 44 + frames * bps * ch);
        @memcpy(out[0..4], "RIFF");
        std.mem.writeInt(u32, out[4..8], @intCast(@min(36 + frames * bps * ch, std.math.maxInt(u32))), .little);
        @memcpy(out[8..16], "WAVEfmt ");
        std.mem.writeInt(u32, out[16..20], 16, .little);
        std.mem.writeInt(u16, out[20..22], if (float) 3 else 1, .little);
        std.mem.writeInt(u16, out[22..24], @intCast(ch), .little);
        const r: u32 = @intFromFloat(@round(rate));
        std.mem.writeInt(u32, out[24..28], r, .little);
        std.mem.writeInt(u32, out[28..32], r * bps * ch, .little);
        std.mem.writeInt(u16, out[32..34], @intCast(bps * ch), .little);
        std.mem.writeInt(u16, out[34..36], @intCast(bits), .little);
        @memcpy(out[36..40], "data");
        std.mem.writeInt(u32, out[40..44], @intCast(@min(frames * bps * ch, std.math.maxInt(u32))), .little);
        @memcpy(out[44..], data[0 .. frames * bps * ch]);
        ch_out.* = ch;
        return out;
    }

    const Pending = struct { len: i64, shape: P.FadeShape };

    fn fadeShapeOf(m: *Im, tr: *const Obj) P.FadeShape {
        const og = tr.strong(pid.transition_operation_group) orelse return .linear;
        if (tag(og, pid.component_user_comments, "3DAW FadeShape", m.ar)) |s| {
            if (std.meta.stringToEnum(P.FadeShape, s)) |v| return v;
        }
        return .linear;
    }

    /// One sound slot → one audio track.
    fn track(m: *Im, slot: *const Obj, rate: Rate, bpm: f64) !void {
        const name = if (slot.data(pid.slot_name)) |b| try store.fromUtf16(m.ar, b) else "";
        const tid = try m.cmd(.{ .add_track = .{ .name = Name.from(if (name.len > 0) name else "Audio") } });
        var seg = slot.strong(pid.segment) orelse return;
        // track-level gain / pan around the sequence
        while (seg.isA(ids.operation_group)) {
            const op = opOf(seg) orelse break;
            if (std.mem.eql(u8, op, &ids.op_mono_gain) or std.mem.eql(u8, op, &ids.op_stereo_gain)) {
                if (param(seg, ids.par_amplitude)) |prm| if (prm.isA(ids.constant_value)) if (indirectNumber(prm.data(pid.constant_value) orelse "")) |v| {
                    _ = try m.cmd(.{ .set_track_gain = .{ .track = tid, .db = @floatCast(std.math.clamp(ampToDb(v), -144, 24)) } });
                };
            } else if (std.mem.eql(u8, op, &ids.op_mono_pan)) {
                if (param(seg, ids.par_pan)) |prm| if (prm.isA(ids.constant_value)) if (indirectNumber(prm.data(pid.constant_value) orelse "")) |v| {
                    _ = try m.cmd(.{ .set_track_pan = .{ .track = tid, .pan = @floatCast(std.math.clamp(v * 2 - 1, -1, 1)) } });
                };
            } else try m.report.line("{s}: track effect skipped", .{name});
            const ins = seg.items(pid.input_segments);
            if (ins.len == 0) return;
            seg = ins[0];
        }
        const comps: []const *Obj = if (seg.isA(ids.sequence)) seg.items(pid.components) else &.{seg};
        var pos: i64 = 0;
        var pending_in: ?Pending = null;
        var last_clip: ?core.Id = null; // clip that may take a fade-out
        var last_clip_end: i64 = 0;
        var i: usize = 0;
        while (i < comps.len) : (i += 1) {
            const c = comps[i];
            const l = len(c);
            if (c.isA(ids.transition)) {
                pos -= l;
                const shape = m.fadeShapeOf(c);
                const prev_clip = i > 0 and !comps[i - 1].isA(ids.filler) and last_clip != null and last_clip_end == pos + l;
                const next_clip = i + 1 < comps.len and !comps[i + 1].isA(ids.filler);
                if (prev_clip and next_clip) {
                    // crossfade: butt cut at the cut point, a fade on each side
                    const cut = std.math.clamp(readI64(c.data(pid.cut_point)) orelse @divTrunc(l, 2), 0, l);
                    const pc = m.p.findClip(last_clip.?).?;
                    const clip = &m.p.tracks.items[pc.track].clips.items[pc.clip];
                    const new_len = time.sampleToTick(@floatFromInt(pos + cut), bpm, rate.hz()) - clip.start;
                    if (new_len > 0) _ = try m.cmd(.{ .trim_clip = .{ .clip = clip.id, .start = clip.start, .length = new_len, .offset = clip.offset } });
                    const fo = time.sampleToTick(@floatFromInt(cut), bpm, rate.hz());
                    const cl = m.p.findClip(last_clip.?).?;
                    const c2 = m.p.tracks.items[cl.track].clips.items[cl.clip];
                    _ = try m.cmd(.{ .set_clip_fades = .{ .clip = c2.id, .fade_in = c2.fade_in, .fade_out = @min(fo, c2.length - c2.fade_in), .shape = shape } });
                    pending_in = .{ .len = l - cut, .shape = shape };
                    // the next clip starts at the cut, its head skipped by `cut`
                    try m.clipAt(tid, comps[i + 1], rate, bpm, pos + cut, cut, &pending_in, &last_clip, &last_clip_end);
                    pos += l;
                    i += 1;
                    pos += len(comps[i]) - l;
                    m.xfades += 1;
                    continue;
                } else if (prev_clip) {
                    const cl = m.p.findClip(last_clip.?).?;
                    const c2 = m.p.tracks.items[cl.track].clips.items[cl.clip];
                    const fo = time.sampleToTick(@floatFromInt(l), bpm, rate.hz());
                    _ = try m.cmd(.{ .set_clip_fades = .{ .clip = c2.id, .fade_in = c2.fade_in, .fade_out = @min(fo, c2.length - c2.fade_in), .shape = shape } });
                    m.report.counts.fades += 1;
                } else if (next_clip) {
                    pending_in = .{ .len = l, .shape = shape };
                }
                continue;
            }
            if (c.isA(ids.filler)) {
                pos += l;
                continue;
            }
            try m.clipAt(tid, c, rate, bpm, pos, 0, &pending_in, &last_clip, &last_clip_end);
            pos += l;
        }
    }

    /// A clip segment (SourceClip, possibly inside a gain OperationGroup) at `pos` edit units,
    /// with its first `skip` units dropped.
    fn clipAt(m: *Im, tid: core.Id, seg0: *const Obj, rate: Rate, bpm: f64, pos: i64, skip: i64, pending_in: *?Pending, last_clip: *?core.Id, last_end: *i64) !void {
        var seg = seg0;
        var gain_op: ?*const Obj = null;
        while (seg.isA(ids.operation_group)) {
            const op = opOf(seg) orelse break;
            if (std.mem.eql(u8, op, &ids.op_mono_gain) or std.mem.eql(u8, op, &ids.op_stereo_gain)) gain_op = seg else try m.report.line("clip effect skipped (operation not supported)", .{});
            const ins = seg.items(pid.input_segments);
            if (ins.len == 0) return;
            seg = ins[0];
        }
        if (!seg.isA(ids.source_clip)) {
            if (seg.isA(ids.sequence) or !isSound(seg)) try m.report.line("nested {s} skipped", .{className(seg.class)});
            return;
        }
        const l = len(seg0) - skip;
        if (l <= 0) return;
        const res = m.resolve(seg, rate) orelse {
            try m.report.line("clip without a source file skipped", .{});
            return;
        };
        const f = try m.media(res.file);
        const hz = rate.hz();
        const start = time.sampleToTick(@as(f64, @floatFromInt(pos)), bpm, hz);
        const end = time.sampleToTick(@as(f64, @floatFromInt(pos + l)), bpm, hz);
        const off_sec = res.off + @as(f64, @floatFromInt(skip)) / hz;
        const offset: u64 = @intFromFloat(@max(0, @round(off_sec * f.rate)));
        const nm = tag(seg, pid.component_user_comments, "3DAW ClipName", m.ar) orelse (if (res.file.data(pid.mob_name)) |b| try store.fromUtf16(m.ar, b) else "");
        const cid = try m.cmd(.{ .add_clip = .{ .track = tid, .media = f.id, .start = start, .length = end - start, .offset = offset, .name = Name.from(nm) } });
        m.report.counts.clips += 1;
        if (pending_in.*) |pi| {
            const fi = @min(time.sampleToTick(@floatFromInt(pi.len), bpm, hz), end - start);
            _ = try m.cmd(.{ .set_clip_fades = .{ .clip = cid, .fade_in = fi, .fade_out = 0, .shape = pi.shape } });
            m.report.counts.fades += 1;
            pending_in.* = null;
        }
        if (gain_op) |og| try m.clipGain(cid, og, offset, @as(f64, @floatFromInt(l)) * f.rate / hz);
        last_clip.* = cid;
        last_end.* = pos + l;
    }

    fn clipGain(m: *Im, cid: core.Id, og: *const Obj, offset: u64, len_media: f64) !void {
        const prm = param(og, ids.par_amplitude) orelse return;
        if (prm.isA(ids.constant_value)) {
            const v = indirectNumber(prm.data(pid.constant_value) orelse "") orelse return;
            _ = try m.cmd(.{ .set_clip_gain = .{ .clip = cid, .db = @floatCast(std.math.clamp(ampToDb(v), -144, 36)) } });
            m.report.counts.clip_gain += 1;
            return;
        }
        if (!prm.isA(ids.varying_value)) return;
        for (prm.items(pid.point_list)) |cp| {
            const t = readRational(cp.data(pid.cp_time) orelse "") orelse continue;
            const v = indirectNumber(cp.data(pid.cp_value) orelse "") orelse continue;
            const frame: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(offset)) + std.math.clamp(t, 0, 1) * len_media));
            _ = try m.cmd(.{ .add_gain_point = .{ .clip = cid, .frame = frame, .db = @floatCast(std.math.clamp(ampToDb(v), P.gain_point_min_db, P.gain_point_max_db)) } });
        }
        m.report.counts.gain_envelopes += 1;
    }

    fn markers(m: *Im, slot: *const Obj, rate: Rate) !void {
        const seg = slot.strong(pid.segment) orelse return;
        const list: []const *Obj = if (seg.isA(ids.sequence)) seg.items(pid.components) else &.{seg};
        const ra = m.report.arena.allocator();
        for (list) |e| {
            if (!e.isA(ids.descriptive_marker) and !e.isA(ids.comment_marker)) continue;
            const posu = readI64(e.data(pid.position)) orelse continue;
            const name = if (e.data(pid.comment)) |b| try store.fromUtf16(ra, b) else "";
            const cm = tag(e, pid.component_user_comments, "Comment", ra) orelse "";
            const sample: i64 = @intFromFloat(@round(@as(f64, @floatFromInt(posu)) / rate.hz() * m.p.sample_rate));
            try m.report.markers.append(ra, .{ .name = name, .comment = cm, .sample = sample });
            m.report.counts.markers += 1;
        }
    }
};

/// `bytes` is the .aaf content; `aaf_path` names the project and anchors relative media.
pub fn importAafBytes(gpa: std.mem.Allocator, io: Io, bytes: []const u8, aaf_path: []const u8, project_dir: []const u8, opts: ImportOptions) !Result {
    var rd = try store.read(gpa, bytes, .{ .streams = opts.write_media });
    defer rd.graph.deinit();
    var report: Report = .{ .arena = .init(gpa) };
    errdefer report.deinit();
    for (rd.warnings.items) |w| try report.line("file: {s}", .{w});
    const header = rd.graph.root.strong(pid.header) orelse return error.NotAaf;
    const content = header.strong(pid.content) orelse return error.BadAaf;
    if (header.items(pid.identification_list).len > 0) {
        const id = header.items(pid.identification_list)[header.items(pid.identification_list).len - 1];
        const ra = report.arena.allocator();
        const co = if (id.data(pid.company_name)) |b| try store.fromUtf16(ra, b) else "";
        const pr = if (id.data(pid.product_name)) |b| try store.fromUtf16(ra, b) else "";
        const ve = if (id.data(pid.product_version_string)) |b| try store.fromUtf16(ra, b) else "";
        report.creator = try std.fmt.allocPrint(ra, "{s} {s} {s}", .{ co, pr, ve });
    }

    var p: core.Project = .{ .name = Name.from(std.fs.path.stem(aaf_path)) };
    errdefer p.deinit(gpa);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var m: Im = .{ .gpa = gpa, .io = io, .ar = scratch.allocator(), .p = &p, .report = &report, .opts = opts, .aaf_dir = std.fs.path.dirname(aaf_path) orelse ".", .project_dir = project_dir };
    for (content.items(pid.mobs)) |mob| if (mob.data(pid.mob_id)) |idb| if (idb.len == 32) try m.mobs.put(m.ar, idb[0..32].*, mob);
    for (content.items(pid.essence_data)) |ed| if (ed.data(pid.ed_mob_id)) |idb| if (idb.len == 32) try m.essence.put(m.ar, idb[0..32].*, ed);

    // top-level sequence: a CompositionMob no other CompositionMob references
    var referenced: std.AutoHashMapUnmanaged([32]u8, void) = .empty;
    const Walk = struct {
        fn refs(o: *const Obj, set: *std.AutoHashMapUnmanaged([32]u8, void), a: std.mem.Allocator, depth: u32) !void {
            if (depth > 64) return;
            if (o.data(pid.source_id)) |b| if (b.len == 32) try set.put(a, b[0..32].*, {});
            for (o.props.items) |pr| switch (pr.value) {
                .strong => |c| try refs(c, set, a, depth + 1),
                .vector => |l| for (l) |c| try refs(c, set, a, depth + 1),
                .set => |s| for (s.items) |c| try refs(c, set, a, depth + 1),
                else => {},
            };
        }
    };
    var comps: std.ArrayList(*Obj) = .empty;
    for (content.items(pid.mobs)) |mob| if (mob.isA(ids.composition_mob)) {
        try comps.append(m.ar, mob);
        for (mob.items(pid.slots)) |s| try Walk.refs(s, &referenced, m.ar, 0);
    };
    var top: ?*Obj = null;
    var best: usize = 0;
    for (comps.items) |c| {
        const cid = c.data(pid.mob_id) orelse continue;
        if (cid.len != 32 or referenced.contains(cid[0..32].*)) continue;
        var n: usize = 0;
        for (c.items(pid.slots)) |s| if (s.strong(pid.segment)) |seg| if (Im.isSound(seg)) {
            n += 1;
        };
        if (top == null or n > best) {
            top = c;
            best = n;
        }
    }
    const comp = top orelse return error.NoSequence;
    if (comps.items.len > 1) try report.line("{d} sequences in the file; imported the top-level one", .{comps.items.len});
    report.sequence_name = if (comp.data(pid.mob_name)) |b| try store.fromUtf16(report.arena.allocator(), b) else "";

    // tempo / meter tags (3DAW-written files), sample rate from the first sound slot
    var bpm: f64 = 120;
    if (Im.tag(comp, pid.user_comments, "3DAW Tempo", m.ar)) |s| bpm = std.fmt.parseFloat(f64, s) catch 120;
    if (Im.tag(comp, pid.user_comments, "3DAW BeatsPerBar", m.ar)) |s| p.beats_per_bar = std.fmt.parseInt(u8, s, 10) catch 4;
    if (!(bpm >= 20 and bpm <= 999)) bpm = 120;
    _ = try m.cmd(.{ .set_tempo = .{ .bpm = bpm } });
    report.tempo_bpm = bpm;
    var sr: f64 = 0;
    for (comp.items(pid.slots)) |s| {
        if (!s.isA(ids.timeline_mob_slot)) continue;
        const seg = s.strong(pid.segment) orelse continue;
        if (!Im.isSound(seg)) continue;
        if (Rate.of(s.data(pid.edit_rate))) |r| if (r.hz() >= 8000) {
            sr = r.hz();
            break;
        };
    }
    if (sr == 0) {
        sr = 48000;
        try report.line("sequence edit rate is not an audio rate (video-based edit); project rate 48 kHz", .{});
    }
    p.sample_rate = sr;
    report.sample_rate = sr;

    for (comp.items(pid.slots)) |s| {
        if (s.isA(ids.event_mob_slot)) {
            try m.markers(s, Rate.of(s.data(pid.event_edit_rate)) orelse .{ .num = sr, .den = 1 });
            continue;
        }
        if (!s.isA(ids.timeline_mob_slot)) continue;
        const seg = s.strong(pid.segment) orelse continue;
        if (!Im.isSound(seg)) {
            if (seg.isA(ids.sequence)) {
                // markers may also live in a timeline slot holding DescriptiveMarkers
                var has_marker = false;
                for (seg.items(pid.components)) |c| if (c.isA(ids.descriptive_marker) or c.isA(ids.comment_marker)) {
                    has_marker = true;
                };
                if (has_marker) try m.markers(s, Rate.of(s.data(pid.edit_rate)) orelse .{ .num = sr, .den = 1 });
            }
            continue;
        }
        try m.track(s, Rate.of(s.data(pid.edit_rate)) orelse .{ .num = sr, .den = 1 }, bpm);
        report.counts.tracks += 1;
    }
    report.counts.crossfades = m.xfades;
    if (m.xfades > 0) try report.line("{d} crossfade(s) imported as a cut with a fade on each side (no overlapping clips in 3DAW)", .{m.xfades});
    if (report.counts.markers > 0) try report.line("{d} marker(s) read; 3DAW has no markers yet, listed in the report only", .{report.counts.markers});
    if (report.missing.items.len > 0) try report.line("{d} media file(s) not found or not readable: placeholders added", .{report.missing.items.len});
    _ = try P.ensureMain(&p, gpa);
    return .{ .project = p, .report = report };
}

// ===================================================================================== check

/// Structural rules of the AAF object spec / edit protocol that our files must meet (and that
/// imported files are checked against). Returns one line per violation (empty = valid).
pub fn validate(a: std.mem.Allocator, root: *const Obj) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    const V = struct {
        a: std.mem.Allocator,
        out: *std.ArrayList([]const u8),
        root: *const Obj,
        mob_ids: std.AutoHashMapUnmanaged([32]u8, *const Obj) = .empty,
        fn bad(v: *@This(), comptime f: []const u8, args: anytype) !void {
            try v.out.append(v.a, try std.fmt.allocPrint(v.a, f, args));
        }
        fn need(v: *@This(), o: *const Obj, p: u16, what: []const u8) !void {
            if (o.get(p) == null) try v.bad("{s}: required property {s} ({x:0>4}) missing", .{ what, pidName(p), p });
        }
        /// Resolve a weak reference by walking its path from the root.
        fn resolveWeak(v: *@This(), w: store.Weak) bool {
            var o: *const Obj = v.root;
            for (w.path, 0..) |p, k| {
                const val = o.get(p) orelse return false;
                switch (val) {
                    .strong => |c| o = c,
                    .set => |s| {
                        if (k + 1 != w.path.len) return false;
                        for (s.items) |it| if (it.data(w.key_pid)) |key| if (std.mem.eql(u8, key, w.key)) return true;
                        return false;
                    },
                    else => return false,
                }
            }
            return false;
        }
        fn walk(v: *@This(), o: *const Obj, depth: u32) !void {
            if (depth > 100) return v.bad("object graph deeper than 100", .{});
            const cn = className(o.class);
            for (o.props.items) |pr| switch (pr.value) {
                .weak => |w| if (!v.resolveWeak(w)) try v.bad("{s}.{s}: weak reference does not resolve", .{ cn, pidName(pr.pid) }),
                .weak_vector => |l| for (l) |w| if (!v.resolveWeak(w)) try v.bad("{s}.{s}: weak reference does not resolve", .{ cn, pidName(pr.pid) }),
                .set => |s| {
                    var seen: std.StringHashMapUnmanaged(void) = .empty;
                    for (s.items) |it| {
                        const key = it.data(if (s.key_src != 0) s.key_src else s.key_pid) orelse {
                            try v.bad("{s}.{s}: set element without its key", .{ cn, pidName(pr.pid) });
                            continue;
                        };
                        if (key.len != s.key_size) try v.bad("{s}.{s}: key size {d} != {d}", .{ cn, pidName(pr.pid), key.len, s.key_size });
                        if ((try seen.fetchPut(v.a, key, {})) != null) try v.bad("{s}.{s}: duplicate key", .{ cn, pidName(pr.pid) });
                    }
                },
                else => {},
            };
            // class rules
            const is_component = o.isA(ids.sequence) or o.isA(ids.source_clip) or o.isA(ids.filler) or o.isA(ids.transition) or o.isA(ids.operation_group) or o.isA(ids.descriptive_marker) or o.isA(ids.comment_marker);
            if (is_component) try v.need(o, pid.data_definition, cn);
            if (is_component and !o.isA(ids.descriptive_marker) and !o.isA(ids.comment_marker)) try v.need(o, pid.length, cn);
            if (o.isA(ids.source_clip)) {
                try v.need(o, pid.source_mob_slot_id, cn);
                if (o.data(pid.source_id)) |sid| {
                    const zero = std.mem.allEqual(u8, sid, 0);
                    if (!zero and sid.len == 32) {
                        if (v.mob_ids.get(sid[0..32].*)) |target| {
                            const want = readU32(o.data(pid.source_mob_slot_id)) orelse 0;
                            var found = false;
                            for (target.items(pid.slots)) |s| if ((readU32(s.data(pid.slot_id)) orelse 0) == want) {
                                found = true;
                            };
                            if (!found) try v.bad("SourceClip: mob has no slot {d}", .{want});
                        } else try v.bad("SourceClip: SourceID names no mob in this file", .{});
                    }
                }
            }
            if (o.isA(ids.sequence)) {
                const cs = o.items(pid.components);
                var sum: i64 = 0;
                for (cs, 0..) |c, k| {
                    const l = readI64(c.data(pid.length)) orelse 0;
                    if (c.isA(ids.transition)) {
                        if (k == 0 or k + 1 == cs.len) try v.bad("Sequence: a Transition may not be first or last", .{});
                        if (k > 0 and cs[k - 1].isA(ids.transition)) try v.bad("Sequence: two Transitions in a row", .{});
                        if (k > 0 and (readI64(cs[k - 1].data(pid.length)) orelse 0) < l) try v.bad("Sequence: Transition longer than the segment before it", .{});
                        if (k + 1 < cs.len and (readI64(cs[k + 1].data(pid.length)) orelse 0) < l) try v.bad("Sequence: Transition longer than the segment after it", .{});
                        sum -= l;
                    } else if (!(c.isA(ids.descriptive_marker) or c.isA(ids.comment_marker))) sum += l;
                }
                const own = readI64(o.data(pid.length)) orelse 0;
                const is_events = cs.len > 0 and (cs[0].isA(ids.descriptive_marker) or cs[0].isA(ids.comment_marker));
                if (!is_events and own != sum) try v.bad("Sequence: Length {d} != sum of its components {d}", .{ own, sum });
            }
            if (o.isA(ids.operation_group)) {
                try v.need(o, pid.operation, cn);
                for (o.items(pid.input_segments)) |in| {
                    const il = readI64(in.data(pid.length)) orelse 0;
                    const ol = readI64(o.data(pid.length)) orelse 0;
                    if (il != ol) try v.bad("OperationGroup: input length {d} != {d}", .{ il, ol });
                }
            }
            if (o.isA(ids.timeline_mob_slot)) {
                try v.need(o, pid.slot_id, cn);
                try v.need(o, pid.edit_rate, cn);
                try v.need(o, pid.origin, cn);
                try v.need(o, pid.segment, cn);
            }
            if (o.isA(ids.composition_mob) or o.isA(ids.master_mob) or o.isA(ids.source_mob)) {
                try v.need(o, pid.mob_id, cn);
                try v.need(o, pid.slots, cn);
                try v.need(o, pid.mob_last_modified, cn);
                try v.need(o, pid.creation_time, cn);
                var slot_ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
                for (o.items(pid.slots)) |s| if (readU32(s.data(pid.slot_id))) |sid| {
                    if ((try slot_ids.fetchPut(v.a, sid, {})) != null) try v.bad("{s}: duplicate SlotID {d}", .{ cn, sid });
                };
            }
            if (o.isA(ids.source_mob)) try v.need(o, pid.essence_description, cn);
            if (o.isA(ids.pcm_descriptor)) {
                for ([_]u16{ pid.sample_rate, pid.file_length, pid.quantization_bits, pid.audio_sampling_rate, pid.channels, pid.block_align, pid.average_bps }) |q| try v.need(o, q, cn);
            }
            if (o.isA(ids.header)) {
                for ([_]u16{ pid.byte_order, pid.last_modified, pid.content, pid.dictionary, pid.version, pid.identification_list }) |q| try v.need(o, q, cn);
            }
            for (o.props.items) |pr| switch (pr.value) {
                .strong => |c| try v.walk(c, depth + 1),
                .vector => |l| for (l) |c| try v.walk(c, depth + 1),
                .set => |s| for (s.items) |c| try v.walk(c, depth + 1),
                else => {},
            };
        }
    };
    var v: V = .{ .a = a, .out = &out, .root = root };
    const header = root.strong(pid.header) orelse {
        try out.append(a, "Root: no Header");
        return out.items;
    };
    if (root.strong(pid.meta_dictionary) == null) try out.append(a, "Root: no MetaDictionary");
    if (header.strong(pid.content)) |c| for (c.items(pid.mobs)) |m| if (m.data(pid.mob_id)) |b| if (b.len == 32) try v.mob_ids.put(a, b[0..32].*, m);
    if (header.strong(pid.content)) |c| for (c.items(pid.essence_data)) |ed| if (ed.data(pid.ed_mob_id)) |b| if (b.len == 32) {
        if (v.mob_ids.get(b[0..32].*)) |sm| {
            if (!sm.isA(ids.source_mob)) try v.bad("EssenceData: MobID is not a SourceMob", .{});
        } else try v.bad("EssenceData: MobID names no mob", .{});
    };
    try v.walk(root, 0);
    return out.items;
}

/// Human-readable tree: class names, property names + pids, values (data shown as hex, strings
/// decoded, streams by size). For docs and debugging.
pub fn dump(a: std.mem.Allocator, w: *std.ArrayList(u8), o: *const Obj, depth: u32) !void {
    const ind = "                                                                ";
    const pad = ind[0..@min(ind.len, depth * 2)];
    var cb: [36]u8 = undefined;
    try w.print(a, "{s}{s} {s}\n", .{ pad, className(o.class), store.fmtAuid(o.class, &cb) });
    for (o.props.items) |pr| {
        const nm = pidName(pr.pid);
        switch (pr.value) {
            .data => |d| {
                const is_str = d.len >= 2 and d.len % 2 == 0 and d[d.len - 1] == 0 and d[d.len - 2] == 0 and (pr.pid == pid.mob_name or pr.pid == pid.slot_name or pr.pid == pid.def_name or pr.pid == pid.tv_name or pr.pid == pid.comment or pr.pid == pid.url_string or pr.pid == pid.company_name or pr.pid == pid.product_name or pr.pid == pid.product_version_string or pr.pid == pid.platform or pr.pid == pid.def_description);
                if (is_str) {
                    try w.print(a, "{s}  {s} {x:0>4} = \"{s}\"\n", .{ pad, nm, pr.pid, try store.fromUtf16(a, d) });
                } else {
                    try w.print(a, "{s}  {s} {x:0>4} = ", .{ pad, nm, pr.pid });
                    for (d[0..@min(d.len, 40)]) |byte| try w.print(a, "{x:0>2}", .{byte});
                    try w.appendSlice(a, if (d.len > 40) "…\n" else "\n");
                }
            },
            .strong => |c| {
                try w.print(a, "{s}  {s} {x:0>4} →\n", .{ pad, nm, pr.pid });
                try dump(a, w, c, depth + 2);
            },
            .vector => |l| {
                try w.print(a, "{s}  {s} {x:0>4} [{d}]\n", .{ pad, nm, pr.pid, l.len });
                for (l) |c| try dump(a, w, c, depth + 2);
            },
            .set => |s| {
                try w.print(a, "{s}  {s} {x:0>4} {{{d}}} key {x:0>4}\n", .{ pad, nm, pr.pid, s.items.len, s.key_pid });
                for (s.items) |c| try dump(a, w, c, depth + 2);
            },
            .weak => |r| {
                try w.print(a, "{s}  {s} {x:0>4} ~> ", .{ pad, nm, pr.pid });
                for (r.path) |q| try w.print(a, "/{s}", .{pidName(q)});
                if (r.key.len == 16) try w.print(a, " {s}\n", .{store.fmtAuid(r.key[0..16].*, &cb)}) else try w.appendSlice(a, "\n");
            },
            .weak_vector => |l| try w.print(a, "{s}  {s} {x:0>4} ~> [{d} weak refs]\n", .{ pad, nm, pr.pid, l.len }),
            .stream => |s| try w.print(a, "{s}  {s} {x:0>4} = stream {d} bytes\n", .{ pad, nm, pr.pid, s.len }),
            .other => |x| try w.print(a, "{s}  {s} {x:0>4} = form {x} ({d} bytes)\n", .{ pad, nm, pr.pid, x.form, x.bytes.len }),
        }
    }
}

/// Read a file and return (dump text, validation lines). For the MCP/CLI check and tests.
pub fn inspect(gpa: std.mem.Allocator, a: std.mem.Allocator, bytes: []const u8) !struct { dump: []const u8, problems: []const []const u8 } {
    var rd = try store.read(gpa, bytes, .{ .streams = false });
    defer rd.graph.deinit();
    var w: std.ArrayList(u8) = .empty;
    try dump(a, &w, rd.graph.root, 0);
    const probs = try validate(a, rd.graph.root);
    // copy out (the graph dies here)
    const pr = try a.alloc([]const u8, probs.len);
    for (probs, pr) |s, *o| o.* = try a.dupe(u8, s);
    return .{ .dump = w.items, .problems = pr };
}

// ===================================================================================== tests

test {
    _ = @import("aaf_test.zig");
}
