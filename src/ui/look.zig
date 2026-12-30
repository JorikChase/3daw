//! The non-colour half of a theme (D59, R14 §5): shape per element class, frames, materials,
//! control styles, type, data drawing, density, glow, per-tool neons and families, plus the
//! colours the base token set does not have (device bodies, display wells, rims).
//! Lives inside `tokens.Tokens` (`t.look`) so every panel that has the tokens has the look.
//! Defaults = Studio (the pre-theme look: grey, flat, no frames), so code and tests that never
//! load a theme draw exactly as before. Themes are data only; they cannot change layout, ids,
//! hit sizes or behaviour (enforced in theme.zig).
const std = @import("std");
const tk = @import("tokens.zig");
const prim = @import("prim.zig");

const Rgba = tk.Rgba;
const hex = tk.parseHex;

/// Element classes a theme can shape (R14 §5.2). Qualified keys narrow to one tool
/// (`device[eq]`) and live in `Look.tool_shape`.
pub const Class = enum {
    panel, // area bodies: device panel, browser, mixer
    device, // a device module in the rack / a tool editor
    display, // display wells inside devices (spectra, curves, histories)
    control, // knob faces, value fields
    chip, // toggle chips, segmented keys
    button, // transport keys, "+" buttons
    header, // device header tab ("01 EQ")
    area_header, // area / panel title strips
    track_header, // track plates
    clip, // arrangement clips
    transport, // the top console
    readout, // position / tempo / value readouts
    overlay, // ⌘K, menus, dialogs
};
pub const n_class = @typeInfo(Class).@"enum".fields.len;

pub const Frame = enum {
    none,
    /// one stroke in the class colour
    line,
    /// Console: outer neon rim + darker inner rim
    rim,
};

pub const Shape = struct {
    corner: [4]prim.Corner = @splat(.round),
    /// Per corner, points (TL TR BR BL).
    size: [4]f32 = @splat(2),
    frame: Frame = .none,
    /// Frame (outer rim) width, points.
    stroke: f32 = 1,
    /// Inner rim inset and width (rim frames), points.
    inset: f32 = 3,
    inner: f32 = 1,
    /// Corner brackets (length, points; 0 = none).
    brackets: f32 = 0,
    screws: bool = false,
    /// A notch tab carrying the title (device headers).
    tab: bool = false,
    material: prim.Material = .flat,
    mat: f32 = 0,
    /// Outer glow of the frame (points; multiplied by `Look.glow`).
    glow: f32 = 0,

    pub fn style(s: Shape) prim.ShapeStyle {
        return .{ .corner = s.corner, .size = s.size, .material = s.material, .mat = s.mat };
    }
    /// The same corners shrunk by `d` (chamfers shrink by d·tan(22.5°)·… ≈ 0.41·d, rounds by d).
    pub fn insetStyle(s: Shape, d: f32) prim.ShapeStyle {
        var st = s.style();
        for (&st.size, s.corner) |*z, c| z.* = @max(0, z.* - (if (c == .chamfer) d * 0.41 else d));
        return st;
    }
};

/// Built-in tools with their own neon (A44). Order = `Tool` index in theme files.
/// `analyzer` (D79) is shared by the analysis devices (scope, correlation, spectrum, loudness, width).
pub const Tool = enum { eq, compressor, limiter, multiband, delay, saturator, reverb, tune, shaper, goodizer, plugin, analyzer };
pub const n_tool = @typeInfo(Tool).@"enum".fields.len;
pub const Family = enum { spectral, dynamics, time, pitch, other };

pub const ToolColor = struct {
    /// The tool's neon.
    a: Rgba,
    /// Dim / counter colour (unlit cells, soft fills).
    b: Rgba,
};

/// Which drawing family the panels use (R14 rev 3 looks, D64 Minimal). `studio` keeps the
/// pre-theme drawing in every panel; the others share the instrument drawing (skin.zig and the
/// console_* files), which reads every other look option (frames, knob, bar, viz, tabs, wells).
/// `die` = D79 3die (R17): the instrument drawing plus the 3die extras (`Die`).
/// `hud` = D195 Vantage HUD: the instrument drawing, and the Synth Station's own HUD drawing
/// (station_hud.zig).
pub const Skin = enum { studio, console, terminal, field, minimal, die, hud };

/// How a title sits on a module / header / clip.
pub const TabStyle = enum {
    /// Console: a neon plate with a 45° cut
    notch,
    /// Terminal: the title inset into the top hairline, neon text, no plate
    inset,
    /// Field: a rounded pill in the neon, ink text
    pill,
    /// Minimal: plain text, no plate
    text,
    /// 3die: `> NAME` outlined specimen tag with a colour spine (R17 §4.5)
    tag,
};

/// What a display well is (R14 §4.5 `surface.tool`).
pub const WellStyle = enum {
    /// near-black well, data in the neon
    dark,
    /// Field: the well is the tool's neon, data in ink
    tool,
};
/// Colour of data masses (spectra, GR, histories) on a dark well.
pub const DataInk = enum { tool, text };
/// Colour of the main curve (EQ sum, transfer, shaper curve) on a dark well.
pub const CurveInk = enum { text, tool };

pub const KnobStyle = enum {
    /// Studio: grey face, value bar, pointer dot. In an instrument skin: a thin value arc on a
    /// hairline track (Minimal).
    ring,
    /// Console: lit tick ring + glowing value arc + pointer line.
    dial,
    /// filled wedge from the start angle
    wedge,
    /// plain disc with a pointer
    disc,
    /// Terminal: a numeric drag field — hairline box, 1 px value rule along the bottom
    field,
    /// Field: a fat slider — pill track and a round thumb across the rect
    slider,
};
/// fill: solid value fill; outline: LED cells (Console); rule: hairline box + 1 px value rule.
pub const BarStyle = enum { fill, outline, rule };
pub const ButtonStyle = enum { flat, tinted, outline, bevel, pill, chamfer, gel };
pub const MeterStyle = enum { bar, led };
pub const HandleStyle = enum { disc, ring, square, diamond };
pub const VizStyle = enum { line, terrain, cells, dots };
/// `dots`: the 3DAW Dot 5×7 face (D79/R17, die.zig).
pub const Numerals = enum { font, seg7, dots };
pub const Case = enum { asis, upper };
pub const DataColour = enum { tool, frequency };

pub const Control = struct {
    knob: KnobStyle = .ring,
    /// Ticks on a dial ring (R14 Console: 30 intervals).
    ticks: u8 = 30,
    bar: BarStyle = .fill,
    /// D204: button chrome style (default `.flat` keeps every existing look unchanged).
    button: ButtonStyle = .flat,
    meter: MeterStyle = .bar,
    handle: HandleStyle = .disc,
    /// LED meter cell length and gap (points).
    segment: f32 = 3,
    gap: f32 = 1,
    tab: TabStyle = .notch,
};

pub const Type = struct {
    label_case: Case = .asis,
    numerals: Numerals = .font,
    /// Height of 7-segment / big readouts in device editors (points).
    readout: f32 = 20,
};

pub const Viz = struct {
    spectrum: VizStyle = .line,
    waveform: VizStyle = .line,
    gr: VizStyle = .line,
    pitch: VizStyle = .line,
    curve: VizStyle = .line,
    curve_width: f32 = 1.5,
    fill_top: f32 = 0.28,
    /// LED cell pitch (points) for cell displays and dot columns.
    cell: [2]f32 = .{ 6, 5 },
    data_colour: DataColour = .tool,
    well: WellStyle = .dark,
    data: DataInk = .tool,
    curve_ink: CurveInk = .text,
    /// Terminal: track and clip colours drawn as greys of the same lightness (R14 "monochrome
    /// plus one neon"); the colours stay in the project.
    monochrome: bool = false,
};

/// R14 §4.5 density scale. Themes cannot move hit targets or areas, so density drives what sits
/// inside fixed rects: frame insets, cell pitch, readout padding (see docs/theme/README.md).
pub const Density = struct {
    unit: f32 = 4,
    row: f32 = 22,
    gutter: f32 = 6,
    margin: f32 = 8,
};

/// A52: FL-style global transforms applied to every colour after the theme stack resolves.
pub const Transform = struct {
    /// Hue rotation, degrees.
    hue: f32 = 0,
    /// Saturation multiplier.
    saturation: f32 = 1,
    /// Lightness offset, −1..1.
    lightness: f32 = 0,
    /// Contrast around mid grey, multiplier.
    contrast: f32 = 1,
    pub fn isIdentity(t: Transform) bool {
        return t.hue == 0 and t.saturation == 1 and t.lightness == 0 and t.contrast == 1;
    }
};

/// D78 Alien Studio: the Frutiger Aero half of a theme — a living backdrop behind translucent
/// glass areas, soft shadows, the orb look, and whether this theme may animate (D65).
pub const Backdrop = enum { none, lagoon, daylight, abyss };
pub const Aero = struct {
    backdrop: Backdrop = .none,
    /// Backdrop gradient top / middle / bottom.
    sky: [3]Rgba = .{ hex("#bdf0ff"), hex("#139fd0"), hex("#064a7c") },
    /// Rising bubbles in the backdrop (count per 1000 × 1000 pt).
    floaters: f32 = 0,
    /// Light shafts / aurora strength 0..1.
    shafts: f32 = 0,
    /// Glass panels under every area (material strength 0..1; 0 = off).
    glass: f32 = 0,
    /// Glass tint and its alpha (the area body is drawn over it).
    glass_tint: Rgba = hex("#ffffff8c"),
    /// Gutter between glass panels, corner radius (points).
    gutter: f32 = 4,
    radius: f32 = 10,
    /// Soft drop shadow under glass panels and floats: colour (alpha = strength), blur (points).
    shadow: Rgba = hex("#06325a40"),
    shadow_blur: f32 = 10,
    /// Liquid orb look.
    orb: prim.OrbLook = .aero,
    /// The theme may animate (D65: Alien Studio only; the motion switch still decides).
    motion: bool = false,
};

/// D79 3die (R17) extras, read only by the `die` skin.
pub const Die = struct {
    /// Top-bar status line of live counters (CPU · PEERS · MCP · SR) and the tri-chevron mark.
    status: bool = true,
    /// Giant outlined dot letters behind the arrangement ("" = none).
    watermark: Name = Name.from("3DAW"),
    /// Watermark strength 0..1.
    watermark_alpha: f32 = 0.10,
    /// Browser shows the specimen map (tags with counts, glowing nodes, scale bar).
    specimen: bool = true,
    /// ⌘K shows the radial orb launcher next to the result list.
    orb: bool = true,
    /// Dot style of readouts: round dots (true) or square cells.
    round: bool = true,
    /// Tri-chevron colours (top, middle, bottom).
    chevrons: [3]Rgba = .{ hex("#5fd38a"), hex("#6ab7f0"), hex("#f5b84a") },
    /// Second ink (R17 "hot"): danger, gain reduction, the selected band's tag.
    hot: Rgba = hex("#ff3fd0"),
};

pub const Look = struct {
    id: Name = Name.from("studio-dark"),
    name: Name = Name.from("Studio Dark"),
    /// Light-on-dark or dark-on-light base (picked by the theme's `variant`).
    light: bool = false,
    /// Drawing family (theme key `skin`; inferred `console` for a rim-framed theme without it).
    skin: Skin = .studio,

    shape: [n_class]Shape = defaultShapes(),
    /// `device[<tool>]` overrides (null = use `shape[.device]`).
    tool_shape: [n_tool]?Shape = @splat(null),
    tool: [n_tool]ToolColor = defaultTools(),
    family: [n_tool]Family = .{ .spectral, .dynamics, .dynamics, .dynamics, .time, .dynamics, .time, .pitch, .time, .dynamics, .other, .other },
    control: Control = .{},
    type: Type = .{},
    viz: Viz = .{},
    density: Density = .{},
    transform: Transform = .{},
    /// Global glow amount (A40: off in the base look); multiplies every glow radius.
    glow: f32 = 0,
    /// D78: backdrop, glass, shadows, orbs, motion permission (off in every other theme).
    aero: Aero = .{},
    /// D79: 3die extras (die skin only).
    die: Die = .{},

    // colours the base tokens lack (theme `color` keys in parentheses)
    /// (device.body) module plate
    device_body: Rgba = hex("#26272a"),
    /// (display.well) the near-black well data is drawn on
    display_well: Rgba = hex("#161719"),
    /// (device.line) hairlines and inner rims
    device_line: Rgba = hex("#0f1011"),
    /// (device.rim) neutral outer rim where a frame has no tool neon
    device_rim: Rgba = hex("#3a3b40"),
    /// (screw) screw heads
    screw: Rgba = hex("#3a3c41"),
    /// (ghost) unlit 7-segment / LED cells, as a tint of the lit colour (alpha used)
    ghost: Rgba = hex("#ffffff1c"),
    /// (track.plate) track header plate
    track_plate: Rgba = hex("#303135"),
    /// (clip.body) clip body behind the waveform (alpha = how much clip colour shows)
    clip_tint: f32 = 0.26,

    pub fn shapeOf(l: *const Look, c: Class) Shape {
        return l.shape[@intFromEnum(c)];
    }
    pub fn deviceShape(l: *const Look, t: Tool) Shape {
        return l.tool_shape[@intFromEnum(t)] orelse l.shape[@intFromEnum(Class.device)];
    }
    pub fn neon(l: *const Look, t: Tool) Rgba {
        return l.tool[@intFromEnum(t)].a;
    }
    pub fn dim(l: *const Look, t: Tool) Rgba {
        return l.tool[@intFromEnum(t)].b;
    }
    pub fn glowOf(l: *const Look, radius: f32) f32 {
        return radius * l.glow;
    }
    /// Device modules have rim frames (Console-class chrome).
    pub fn framed(l: *const Look) bool {
        return l.shape[@intFromEnum(Class.device)].frame == .rim;
    }
    /// An R14 instrument skin is in effect (Console, Terminal, Field, Minimal): panels use the
    /// instrument drawing, which follows the rest of the look. Studio/Classic keep theirs.
    pub fn skinned(l: *const Look) bool {
        return l.skin != .studio;
    }
    /// The D77 toggle's lit state: the Console theme itself is current.
    pub fn isConsole(l: *const Look) bool {
        return std.mem.eql(u8, l.id.slice(), "console");
    }
    /// Is this an Aero (Alien Studio-class) look: a backdrop behind glass areas?
    /// D79: the 3die skin is in effect.
    pub fn isDie(l: *const Look) bool {
        return l.skin == .die;
    }
    pub fn aeroOn(l: *const Look) bool {
        return l.aero.backdrop != .none;
    }
};

/// Fixed-size name (keeps `Tokens` a plain copyable value).
pub const Name = struct {
    buf: [40]u8 = @splat(0),
    len: u8 = 0,
    pub fn from(s: []const u8) Name {
        var n: Name = .{};
        n.len = @intCast(@min(s.len, n.buf.len));
        @memcpy(n.buf[0..n.len], s[0..n.len]);
        return n;
    }
    pub fn slice(n: *const Name) []const u8 {
        return n.buf[0..n.len];
    }
};

fn defaultShapes() [n_class]Shape {
    var s: [n_class]Shape = @splat(.{});
    s[@intFromEnum(Class.panel)] = .{ .corner = @splat(.square), .size = @splat(0) };
    s[@intFromEnum(Class.area_header)] = .{ .corner = @splat(.square), .size = @splat(0) };
    s[@intFromEnum(Class.track_header)] = .{ .corner = @splat(.square), .size = @splat(0) };
    s[@intFromEnum(Class.transport)] = .{ .corner = @splat(.square), .size = @splat(0) };
    s[@intFromEnum(Class.device)] = .{ .corner = @splat(.square), .size = @splat(0) };
    s[@intFromEnum(Class.overlay)] = .{ .size = @splat(8) };
    return s;
}

fn defaultTools() [n_tool]ToolColor {
    // Studio: the R16/R14-provisional tool hues, used for data only.
    const a = [n_tool][]const u8{ "#3cc8e6", "#f2a33a", "#ff5a36", "#e8d23a", "#4fd67a", "#ff7a2e", "#9a7bff", "#e04fd0", "#c6ff3b", "#ffffff", "#8a9bb0", "#7af0c8" };
    var out: [n_tool]ToolColor = undefined;
    for (a, &out) |h, *o| o.* = .{ .a = hex(h), .b = tk.mix(hex(h), hex("#161719"), 0.78) };
    return out;
}

test "look defaults keep the studio (unframed) look" {
    const l: Look = .{};
    try std.testing.expect(!l.framed());
    try std.testing.expect(!l.skinned());
    try std.testing.expectEqualStrings("studio-dark", l.id.slice());
    try std.testing.expectEqual(@as(f32, 0), l.glow);
    try std.testing.expectEqual(KnobStyle.ring, l.control.knob);
}
