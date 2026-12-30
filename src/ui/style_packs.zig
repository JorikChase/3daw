//! R36 Curated Style Packs: 1-click immersive UI genres bundling a base theme,
//! complete Zen + Blender `StyleOverride` chrome/widget/viz/type settings,
//! app-wide glass preference, and optional role-based per-panel look pairings.
const std = @import("std");
const tk = @import("tokens.zig");
const lk = @import("look.zig");
const prim = @import("prim.zig");
const at = @import("area_tree.zig");
const plooks = @import("panel_looks.zig");

fn nib(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => 0,
    };
}

fn hex(comptime s: *const [7]u8) tk.Rgba {
    return tk.rgba(nib(s[1]) * 16 + nib(s[2]), nib(s[3]) * 16 + nib(s[4]), nib(s[5]) * 16 + nib(s[6]), 255);
}

pub const PackCategory = enum(u8) {
    retro_os,
    hardware,
    studio_mood,

    /// Compact subtitle displayed on Style Pack cards.
    pub fn label(c: PackCategory) []const u8 {
        return switch (c) {
            .retro_os => "OS Era",
            .hardware => "Hardware",
            .studio_mood => "Mood",
        };
    }

    /// Filter pill label in the Style Packs header.
    pub fn filterLabel(c: PackCategory) []const u8 {
        return switch (c) {
            .retro_os => "Retro OS",
            .hardware => "Hardware",
            .studio_mood => "Studio Moods",
        };
    }
};

/// Optional per-role panel override applied when `pair_panels` is enabled.
/// Matches any live area in the active workspace whose `node.editor` is in `editors`.
pub const RolePairing = struct {
    editors: []const at.Editor,
    look: []const u8,
    palette: []const u8 = "",
    glass: ?at.Glass = null,
};

pub const StylePack = struct {
    id: []const u8,
    label: []const u8,
    category: PackCategory,
    tagline: []const u8,
    /// Theme JSON id in `design/themes/<base_look>.json` (registered in `sm.themes`).
    base_look: []const u8,
    /// Optional separate palette theme id ("" = base_look's own colours).
    base_palette: []const u8 = "",
    /// App-wide Clear Glass preference (`null` = leave user's setting untouched).
    glass_off: ?bool = null,
    /// Complete widget, chrome, viz, type, and color-transform preset.
    style: plooks.StyleOverride = .{},
    /// Optional role-based panel pairings (e.g. dark OLED device well inside light chassis).
    pairings: []const RolePairing = &.{},
    /// Swatch preview colours: [bg, panel, inset, accent, text, dim] as `tk.Rgba`.
    swatch: [6]tk.Rgba,
};

pub const packs = [_]StylePack{
    // ------------------------------------------------------------------ Retro OS (6)
    .{
        .id = "win95-classic",
        .label = "Win 95 Classic",
        .category = .retro_os,
        .tagline = "Teal bevel desktop",
        .base_look = "win95-classic",
        .glass_off = true,
        .style = .{
            .button = .bevel,
            .knob = .disc,
            .bar = .fill,
            .meter = .bar,
            .tab = .text,
            .handle = .square,
            .corner = .square,
            .radius = 0,
            .frame = .line,
            .brackets = false,
            .screws = false,
            .viz = .line,
            .monochrome = false,
            .numerals = .font,
            .label_case = .asis,
            .glow = 0,
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .tool }, .look = "win311" },
        },
        .swatch = .{ hex("#008686"), hex("#c0c0c0"), hex("#ffffff"), hex("#000080"), hex("#000000"), hex("#363636") },
    },
    .{
        .id = "osx-aqua",
        .label = "Mac OS X Aqua",
        .category = .retro_os,
        .tagline = "2001 gel & glass",
        .base_look = "osx-aqua",
        .glass_off = false,
        .style = .{
            .button = .gel,
            .knob = .ring,
            .bar = .fill,
            .meter = .bar,
            .tab = .pill,
            .handle = .disc,
            .corner = .round,
            .radius = 8,
            .frame = .line,
            .brackets = false,
            .screws = false,
            .viz = .terrain,
            .monochrome = false,
            .numerals = .font,
            .label_case = .asis,
            .glow = 0.15,
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .tool }, .look = "soft-console-light" },
        },
        .swatch = .{ hex("#d8dee6"), hex("#e8ecf2"), hex("#ffffff"), hex("#005cc5"), hex("#12161c"), hex("#4a525e") },
    },
    .{
        .id = "vista-aero",
        .label = "Vista Aero Glass",
        .category = .retro_os,
        .tagline = "Aurora dark glass",
        .base_look = "vista-aero",
        .glass_off = false,
        .style = .{
            .button = .gel,
            .knob = .ring,
            .bar = .fill,
            .meter = .led,
            .tab = .pill,
            .handle = .ring,
            .corner = .round,
            .radius = 6,
            .frame = .line,
            .brackets = false,
            .screws = false,
            .viz = .terrain,
            .monochrome = false,
            .numerals = .font,
            .label_case = .asis,
            .glow = 0.45,
        },
        .pairings = &.{
            .{ .editors = &.{ .mixer, .control_bar }, .look = "vista-aero", .glass = .clear },
            .{ .editors = &.{.device_chain}, .look = "liquid-obsidian" },
        },
        .swatch = .{ hex("#0a1b28"), hex("#112738"), hex("#081520"), hex("#38b6ff"), hex("#eef7ff"), hex("#9dc0d8") },
    },
    .{
        .id = "dos-turbo",
        .label = "DOS Turbo Vision",
        .category = .retro_os,
        .tagline = "Cobalt CRT console",
        .base_look = "dos-turbo",
        .glass_off = true,
        .style = .{
            .button = .outline,
            .knob = .field,
            .bar = .rule,
            .meter = .bar,
            .tab = .inset,
            .handle = .square,
            .corner = .square,
            .radius = 0,
            .frame = .line,
            .brackets = true,
            .screws = false,
            .viz = .cells,
            .monochrome = false,
            .numerals = .font,
            .label_case = .upper,
            .glow = 0,
        },
        .pairings = &.{
            .{ .editors = &.{ .browser, .inspector, .cmdline }, .look = "terminal" },
        },
        .swatch = .{ hex("#000088"), hex("#0000aa"), hex("#000055"), hex("#ffff55"), hex("#ffffff"), hex("#a8c4ff") },
    },
    .{
        .id = "amiga-wb",
        .label = "Amiga Workbench",
        .category = .retro_os,
        .tagline = "1.3 blue & orange",
        .base_look = "amiga-wb",
        .glass_off = true,
        .style = .{
            .button = .bevel,
            .knob = .field,
            .bar = .rule,
            .meter = .bar,
            .tab = .inset,
            .handle = .square,
            .corner = .square,
            .radius = 0,
            .frame = .line,
            .brackets = false,
            .screws = false,
            .viz = .cells,
            .monochrome = false,
            .numerals = .dots,
            .label_case = .upper,
            .glow = 0,
        },
        .pairings = &.{
            .{ .editors = &.{.device_chain}, .look = "amiga-wb" },
        },
        .swatch = .{ hex("#004c99"), hex("#0055aa"), hex("#003366"), hex("#ff8800"), hex("#ffffff"), hex("#cce4ff") },
    },
    .{
        .id = "beos-r5",
        .label = "BeOS R5",
        .category = .retro_os,
        .tagline = "Iconic yellow tabs",
        .base_look = "beos-r5",
        .glass_off = true,
        .style = .{
            .button = .bevel,
            .knob = .slider,
            .bar = .fill,
            .meter = .bar,
            .tab = .notch,
            .handle = .square,
            .corner = .square,
            .radius = 0,
            .frame = .line,
            .brackets = false,
            .screws = false,
            .viz = .line,
            .monochrome = false,
            .numerals = .font,
            .label_case = .asis,
            .glow = 0,
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .mixer }, .look = "macos9-platinum" },
        },
        .swatch = .{ hex("#d4d4d4"), hex("#dcdcdc"), hex("#f4f4f4"), hex("#f2c200"), hex("#101010"), hex("#4a4a4a") },
    },

    // ------------------------------------------------------------------ Hardware (5)
    .{
        .id = "mpc-tactile",
        .label = "MPC Tactile",
        .category = .hardware,
        .tagline = "Beige pads & LCD",
        .base_look = "mpc-tactile",
        .glass_off = true,
        .style = .{
            .button = .bevel,
            .knob = .disc,
            .bar = .fill,
            .meter = .led,
            .tab = .notch,
            .handle = .square,
            .corner = .round,
            .radius = 2,
            .frame = .rim,
            .brackets = false,
            .screws = true,
            .viz = .cells,
            .monochrome = false,
            .numerals = .seg7,
            .label_case = .upper,
            .glow = 0.10,
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .tool, .step_seq }, .look = "pocket-lcd" },
        },
        .swatch = .{ hex("#d2cec5"), hex("#dedad0"), hex("#16181c"), hex("#c42828"), hex("#181715"), hex("#524e47") },
    },
    .{
        .id = "elektron-oled",
        .label = "Elektron OLED",
        .category = .hardware,
        .tagline = "Matte black matrix",
        .base_look = "elektron-oled",
        .glass_off = true,
        .style = .{
            .button = .outline,
            .knob = .dial,
            .bar = .outline,
            .meter = .led,
            .tab = .inset,
            .handle = .square,
            .corner = .square,
            .radius = 1,
            .frame = .line,
            .brackets = true,
            .screws = false,
            .viz = .dots,
            .monochrome = true,
            .numerals = .dots,
            .label_case = .upper,
            .glow = 0.25,
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .synth_station, .step_seq }, .look = "3die-amber" },
        },
        .swatch = .{ hex("#070809"), hex("#0e1012"), hex("#040506"), hex("#ff5e1a"), hex("#f2f5f7"), hex("#8d969e") },
    },
    .{
        .id = "tr-808-909",
        .label = "Roland 808 / 909",
        .category = .hardware,
        .tagline = "Drum machine rim",
        .base_look = "tr-808-909",
        .glass_off = true,
        .style = .{
            .button = .bevel,
            .knob = .dial,
            .bar = .outline,
            .meter = .led,
            .tab = .notch,
            .handle = .disc,
            .corner = .round,
            .radius = 2,
            .frame = .rim,
            .brackets = false,
            .screws = true,
            .viz = .cells,
            .monochrome = false,
            .numerals = .seg7,
            .label_case = .upper,
            .glow = 0.30,
        },
        .pairings = &.{
            .{ .editors = &.{ .step_seq, .mixer }, .look = "console" },
        },
        .swatch = .{ hex("#1a1918"), hex("#262422"), hex("#121110"), hex("#f05a1e"), hex("#f4efe6"), hex("#aba296") },
    },
    .{
        .id = "eurorack-patch",
        .label = "Eurorack Patch",
        .category = .hardware,
        .tagline = "Brushed aluminum",
        .base_look = "eurorack-patch",
        .glass_off = true,
        .style = .{
            .button = .chamfer,
            .knob = .dial,
            .bar = .rule,
            .meter = .led,
            .tab = .tag,
            .handle = .ring,
            .corner = .chamfer,
            .radius = 3,
            .frame = .rim,
            .brackets = true,
            .screws = true,
            .viz = .line,
            .monochrome = false,
            .numerals = .font,
            .label_case = .upper,
            .glow = 0,
        },
        .pairings = &.{
            .{ .editors = &.{ .synth_station, .tool }, .look = "op-tactile" },
            .{ .editors = &.{.device_chain}, .look = "minimal" },
        },
        .swatch = .{ hex("#c8ccd0"), hex("#dadde0"), hex("#141618"), hex("#005fb8"), hex("#141618"), hex("#4a4f55") },
    },
    .{
        .id = "ssl-neve-desk",
        .label = "SSL / Neve Desk",
        .category = .hardware,
        .tagline = "Large-format VU",
        .base_look = "analog-console",
        .glass_off = true,
        .style = .{
            .button = .bevel,
            .knob = .dial,
            .bar = .fill,
            .meter = .led,
            .tab = .notch,
            .handle = .disc,
            .corner = .round,
            .radius = 3,
            .frame = .rim,
            .brackets = false,
            .screws = true,
            .viz = .terrain,
            .monochrome = false,
            .numerals = .font,
            .label_case = .upper,
            .glow = 0.25,
        },
        .pairings = &.{
            .{ .editors = &.{.mixer}, .look = "analog-console" },
            .{ .editors = &.{.arrangement}, .look = "studio-dark" },
        },
        .swatch = .{ hex("#141619"), hex("#1e2227"), hex("#0e1013"), hex("#e5a93c"), hex("#edf1f5"), hex("#94a0ad") },
    },

    // ------------------------------------------------------------------ Studio Moods (4)
    .{
        .id = "club-techno-oled",
        .label = "Club Techno OLED",
        .category = .studio_mood,
        .tagline = "Zero-black cyan",
        .base_look = "3die",
        .glass_off = true,
        .style = .{
            .button = .chamfer,
            .knob = .dial,
            .bar = .outline,
            .meter = .led,
            .tab = .tag,
            .handle = .diamond,
            .corner = .chamfer,
            .radius = 4,
            .frame = .rim,
            .brackets = true,
            .screws = false,
            .viz = .dots,
            .monochrome = false,
            .numerals = .dots,
            .label_case = .upper,
            .glow = 0.55,
            .tint_color = hex("#00e5ff"),
            .tint_strength = 0.06,
            .accent_color = hex("#00e5ff"),
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .tool, .mixer }, .look = "3die" },
        },
        .swatch = .{ hex("#000000"), hex("#07080a"), hex("#000000"), hex("#00e5ff"), hex("#f2f6f8"), hex("#8a949e") },
    },
    .{
        .id = "dub-tape-warmth",
        .label = "Dub Tape Warmth",
        .category = .studio_mood,
        .tagline = "Warm amber console",
        .base_look = "console",
        .glass_off = true,
        .style = .{
            .button = .tinted,
            .knob = .wedge,
            .bar = .fill,
            .meter = .led,
            .tab = .notch,
            .handle = .disc,
            .corner = .round,
            .radius = 4,
            .frame = .rim,
            .brackets = false,
            .screws = true,
            .viz = .terrain,
            .monochrome = false,
            .numerals = .seg7,
            .label_case = .upper,
            .glow = 0.40,
            .tint_color = hex("#e08a2e"),
            .tint_strength = 0.08,
            .accent_color = hex("#e08a2e"),
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .tool }, .look = "crt-amber" },
            .{ .editors = &.{.arrangement}, .look = "nocturne" },
        },
        .swatch = .{ hex("#16110d"), hex("#211913"), hex("#0f0b08"), hex("#e08a2e"), hex("#f2e6d4"), hex("#b09b82") },
    },
    .{
        .id = "editorial-swiss",
        .label = "Editorial Swiss",
        .category = .studio_mood,
        .tagline = "Swiss grid mono",
        .base_look = "swiss-grid",
        .glass_off = true,
        .style = .{
            .button = .outline,
            .knob = .ring,
            .bar = .rule,
            .meter = .bar,
            .tab = .text,
            .handle = .square,
            .corner = .square,
            .radius = 0,
            .frame = .line,
            .brackets = false,
            .screws = false,
            .viz = .line,
            .monochrome = true,
            .numerals = .font,
            .label_case = .upper,
            .glow = 0,
        },
        .pairings = &.{
            .{ .editors = &.{ .browser, .info, .history }, .look = "3die-paper" },
        },
        .swatch = .{ hex("#e4e6e6"), hex("#f4f5f5"), hex("#ffffff"), hex("#cc1818"), hex("#0c0c0c"), hex("#525454") },
    },
    .{
        .id = "vapor-dreamglass",
        .label = "Vapor Dreamglass",
        .category = .studio_mood,
        .tagline = "Plum neon glass",
        .base_look = "vapor-dreamglass",
        .glass_off = false,
        .style = .{
            .button = .pill,
            .knob = .ring,
            .bar = .fill,
            .meter = .led,
            .tab = .pill,
            .handle = .diamond,
            .corner = .round,
            .radius = 10,
            .frame = .line,
            .brackets = false,
            .screws = false,
            .viz = .terrain,
            .monochrome = false,
            .numerals = .font,
            .label_case = .asis,
            .glow = 0.75,
            .accent_color = hex("#ff6ad5"),
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .tool }, .look = "synthwave", .glass = .clear },
        },
        .swatch = .{ hex("#180d29"), hex("#24153d"), hex("#110920"), hex("#ff6ad5"), hex("#f7ecff"), hex("#bfa6db") },
    },
    .{
        .id = "helix-cryo",
        .label = "Helix Cryo (ATG)",
        .category = .studio_mood,
        .tagline = "PDB 8EE9 cryo-EM slice",
        .base_look = "helix-cryo",
        .glass_off = false,
        .style = .{
            .button = .chamfer,
            .knob = .ring,
            .bar = .fill,
            .meter = .led,
            .tab = .notch,
            .handle = .diamond,
            .corner = .chamfer,
            .radius = 6,
            .frame = .line,
            .brackets = true,
            .screws = false,
            .viz = .terrain,
            .monochrome = false,
            .numerals = .font,
            .label_case = .asis,
            .glow = 0.35,
            .accent_color = hex("#00f0d8"),
        },
        .pairings = &.{
            .{ .editors = &.{ .device_chain, .tool, .specimen_lab, .helix_slice }, .look = "helix-cryo", .glass = .clear },
        },
        .swatch = .{ hex("#070b10"), hex("#0d141d"), hex("#04070b"), hex("#00f0d8"), hex("#e8f6ff"), hex("#82a3bc") },
    },
};

pub fn find(id: []const u8) ?*const StylePack {
    if (id.len == 0) return null;
    for (&packs) |*p| if (std.mem.eql(u8, p.id, id)) return p;
    return null;
}

pub fn indexOf(id: []const u8) ?usize {
    if (id.len == 0) return null;
    for (&packs, 0..) |*p, i| if (std.mem.eql(u8, p.id, id)) return i;
    return null;
}

pub fn pairingFor(pack: *const StylePack, ed: at.Editor) ?*const RolePairing {
    for (pack.pairings) |*pr| {
        for (pr.editors) |e| if (e == ed) return pr;
    }
    return null;
}
