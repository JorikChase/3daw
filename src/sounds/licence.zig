//! Licence normalisation and the per-file licence record (D34, R11 §5).
//!
//! `normalise` maps Openverse codes (`by`, `by-nc`, `cc0`, `pdm`, `sampling+`), Freesound names
//! (`Attribution`, `Creative Commons 0` …) and Creative Commons URLs to an SPDX-style id plus
//! obligation flags. Anything it does not recognise is `UNKNOWN` (severity `block`).
//! `Licence` is the record written next to each imported file as `<file>.licence.json`.
const std = @import("std");
const Io = std.Io;

pub const Severity = enum {
    /// Public domain / CC0: nothing to do (still listed in credits).
    ok,
    /// Attribution required: credit only.
    credit,
    /// NonCommercial or ShareAlike: export needs the user's OK.
    warn,
    /// NoDerivatives or unknown licence: should not be used in a mix without an override.
    block,
};

/// Normalised licence terms (no strings owned except `id`/`url`, which may point at static data).
pub const Terms = struct {
    /// SPDX-style: CC0-1.0, CC-BY-4.0, CC-BY-NC-3.0, Sampling+-1.0, PDM-1.0, LicenseRef-User, UNKNOWN.
    id: []const u8,
    url: []const u8,
    attribution: bool,
    noncommercial: bool,
    sharealike: bool,
    noderivs: bool,
    known: bool = true,

    pub fn severity(t: Terms) Severity {
        if (!t.known or t.noderivs) return .block;
        if (t.noncommercial or t.sharealike) return .warn;
        if (t.attribution) return .credit;
        return .ok;
    }
};

pub const Quality = enum { preview, original };

/// The licence record stored as `<file>.licence.json` and listed in CREDITS.txt.
/// Strings are borrowed or owned by whoever built it (use `dupe`/`parse` for owned copies).
pub const Licence = struct {
    /// SPDX-style licence id (see `Terms.id`).
    licence_id: []const u8,
    licence_url: []const u8,
    author: []const u8,
    author_url: []const u8 = "",
    title: []const u8,
    /// Source that served the file: "local", "freesound", "openverse".
    source: []const u8,
    /// Id inside that source.
    source_id: []const u8 = "",
    /// Where the file really lives (Openverse aggregates freesound/jamendo/wikimedia_audio).
    upstream: []const u8 = "",
    /// Human landing page (the credit link).
    landing_url: []const u8,
    /// Ready-made attribution line.
    attribution: []const u8,
    attribution_required: bool = true,
    noncommercial: bool = false,
    sharealike: bool = false,
    noderivs: bool = false,
    known: bool = true,
    quality: Quality = .preview,
    /// SHA-256 of the file bytes (hex), empty if not computed.
    sha256: []const u8 = "",
    /// ISO-8601 UTC, e.g. "2026-12-05T10:00:00Z"; empty if unknown.
    fetched_at: []const u8 = "",

    pub fn terms(l: *const Licence) Terms {
        return .{
            .id = l.licence_id,
            .url = l.licence_url,
            .attribution = l.attribution_required,
            .noncommercial = l.noncommercial,
            .sharealike = l.sharealike,
            .noderivs = l.noderivs,
            .known = l.known,
        };
    }

    pub fn severity(l: *const Licence) Severity {
        return l.terms().severity();
    }

    pub fn setTerms(l: *Licence, t: Terms) void {
        l.licence_id = t.id;
        l.licence_url = t.url;
        l.attribution_required = t.attribution;
        l.noncommercial = t.noncommercial;
        l.sharealike = t.sharealike;
        l.noderivs = t.noderivs;
        l.known = t.known;
    }

    pub fn toJson(l: *const Licence, gpa: std.mem.Allocator) ![]u8 {
        return std.json.Stringify.valueAlloc(gpa, l.*, .{ .whitespace = .indent_2 });
    }

    /// Parse a sidecar. Strings are owned by the returned `Parsed` (call `deinit`).
    pub fn parse(gpa: std.mem.Allocator, text: []const u8) !std.json.Parsed(Licence) {
        return std.json.parseFromSlice(Licence, gpa, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    }

    /// Write `<file_name>.licence.json` into `dir`.
    pub fn writeSidecar(l: *const Licence, gpa: std.mem.Allocator, io: Io, dir: Io.Dir, file_name: []const u8) !void {
        const text = try l.toJson(gpa);
        defer gpa.free(text);
        const name = try sidecarName(gpa, file_name);
        defer gpa.free(name);
        try dir.writeFile(io, .{ .sub_path = name, .data = text });
    }

    /// Read `<file_name>.licence.json` from `dir`, or null if there is none.
    pub fn readSidecar(gpa: std.mem.Allocator, io: Io, dir: Io.Dir, file_name: []const u8) !?std.json.Parsed(Licence) {
        const name = try sidecarName(gpa, file_name);
        defer gpa.free(name);
        const text = dir.readFileAlloc(io, name, gpa, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => return e,
        };
        defer gpa.free(text);
        return try parse(gpa, text);
    }
};

pub fn sidecarName(gpa: std.mem.Allocator, file_name: []const u8) ![]u8 {
    return std.fmt.allocPrint(gpa, "{s}.licence.json", .{file_name});
}

/// "<title>" by <author> (<landing>)[ via <upstream>], licensed <id> (<url>)
pub fn attributionLine(gpa: std.mem.Allocator, title: []const u8, author: []const u8, landing: []const u8, source: []const u8, upstream: []const u8, t: Terms) ![]u8 {
    const via = upstream.len != 0 and !std.mem.eql(u8, upstream, source);
    return std.fmt.allocPrint(gpa, "\"{s}\" by {s} ({s}){s}{s}, licensed {s}{s}{s}{s}", .{
        title,                            author,                    landing,
        if (via) " via " else "",         if (via) upstream else "", t.id,
        if (t.url.len != 0) " (" else "", t.url,                     if (t.url.len != 0) ")" else "",
    });
}

// ---------------------------------------------------------------- normaliser

/// Terms for files the user brought themselves (local library without a sidecar).
pub const user_owned: Terms = .{ .id = "LicenseRef-User", .url = "", .attribution = false, .noncommercial = false, .sharealike = false, .noderivs = false };

pub const unknown: Terms = .{ .id = "UNKNOWN", .url = "", .attribution = true, .noncommercial = true, .sharealike = false, .noderivs = false, .known = false };

const cc_ids = [_]struct { code: []const u8, base: []const u8 }{
    .{ .code = "by", .base = "CC-BY" },
    .{ .code = "by-sa", .base = "CC-BY-SA" },
    .{ .code = "by-nd", .base = "CC-BY-ND" },
    .{ .code = "by-nc", .base = "CC-BY-NC" },
    .{ .code = "by-nc-sa", .base = "CC-BY-NC-SA" },
    .{ .code = "by-nc-nd", .base = "CC-BY-NC-ND" },
};

/// Static table of every id/url pair we can emit, so `Terms` never owns memory.
const Known = struct { id: []const u8, url: []const u8 };
fn ccTable() [cc_ids.len * versions.len]Known {
    var out: [cc_ids.len * versions.len]Known = undefined;
    for (cc_ids, 0..) |c, i| for (versions, 0..) |v, j| {
        out[i * versions.len + j] = .{
            .id = c.base ++ "-" ++ v,
            .url = "https://creativecommons.org/licenses/" ++ c.code ++ "/" ++ v ++ "/",
        };
    };
    return out;
}
const versions = [_][]const u8{ "1.0", "2.0", "2.5", "3.0", "4.0" };
const cc_table = ccTable();

fn ccTerms(code: []const u8, version: []const u8) ?Terms {
    const v = if (version.len == 0) "4.0" else version;
    for (cc_ids, 0..) |c, i| {
        if (!std.mem.eql(u8, c.code, code)) continue;
        for (versions, 0..) |vv, j| {
            if (!std.mem.eql(u8, vv, v)) continue;
            const k = cc_table[i * versions.len + j];
            return .{
                .id = k.id,
                .url = k.url,
                .attribution = true,
                .noncommercial = std.mem.indexOf(u8, code, "nc") != null,
                .sharealike = std.mem.indexOf(u8, code, "sa") != null,
                .noderivs = std.mem.indexOf(u8, code, "nd") != null,
            };
        }
        return null; // unknown version
    }
    return null;
}

const cc0: Terms = .{ .id = "CC0-1.0", .url = "https://creativecommons.org/publicdomain/zero/1.0/", .attribution = false, .noncommercial = false, .sharealike = false, .noderivs = false };
const pdm: Terms = .{ .id = "PDM-1.0", .url = "https://creativecommons.org/publicdomain/mark/1.0/", .attribution = false, .noncommercial = false, .sharealike = false, .noderivs = false };
/// CC Sampling+ 1.0 (retired by CC): sampling/remix incl. commercial OK, attribution required.
const sampling_plus: Terms = .{ .id = "Sampling+-1.0", .url = "https://creativecommons.org/licenses/sampling+/1.0/", .attribution = true, .noncommercial = false, .sharealike = false, .noderivs = false };

/// Split a CC URL ("http(s)://creativecommons.org/licenses/by-nc/3.0/…") into code + version.
fn parseCcUrl(url: []const u8) ?struct { code: []const u8, version: []const u8 } {
    const host = "creativecommons.org/";
    const at = std.mem.indexOf(u8, url, host) orelse return null;
    var it = std.mem.tokenizeScalar(u8, url[at + host.len ..], '/');
    const kind = it.next() orelse return null; // licenses | publicdomain
    if (!std.mem.eql(u8, kind, "licenses") and !std.mem.eql(u8, kind, "publicdomain")) return null;
    const code = it.next() orelse return null;
    const version = it.next() orelse "";
    return .{ .code = code, .version = version };
}

fn lowerBuf(buf: []u8, s: []const u8) []const u8 {
    const n = @min(buf.len, s.len);
    return std.ascii.lowerString(buf[0..n], std.mem.trim(u8, s[0..n], " \t\r\n"));
}

/// Normalise a licence from any of: an Openverse code + version, a Freesound licence name, or a
/// Creative Commons URL (in `code` or `url`). Returned strings are static.
pub fn normalise(code_in: []const u8, version: []const u8, url: []const u8) Terms {
    var buf: [128]u8 = undefined;
    var code = lowerBuf(&buf, code_in);
    var ver = std.mem.trim(u8, version, " ");

    // A URL in either slot wins.
    var url_buf: [256]u8 = undefined;
    const as_url = if (std.mem.indexOf(u8, code, "creativecommons.org") != null) code else lowerBuf(&url_buf, url);
    if (parseCcUrl(as_url)) |p| {
        code = p.code;
        ver = p.version;
    } else if (code.len == 0) {
        return unknown;
    }

    const names = [_]struct { a: []const u8, b: []const u8 }{
        .{ .a = "attribution", .b = "by" },
        .{ .a = "attribution noncommercial", .b = "by-nc" },
        .{ .a = "noncommercial", .b = "by-nc" },
        .{ .a = "creative commons 0", .b = "cc0" },
        .{ .a = "zero", .b = "cc0" },
        .{ .a = "mark", .b = "pdm" },
        .{ .a = "publicdomain", .b = "pdm" },
    };
    for (names) |n| if (std.mem.eql(u8, code, n.a)) {
        code = n.b;
        break;
    };

    if (std.mem.eql(u8, code, "cc0")) return cc0;
    if (std.mem.eql(u8, code, "pdm")) return pdm;
    if (std.mem.eql(u8, code, "sampling+")) return sampling_plus;
    if (std.mem.startsWith(u8, code, "by")) {
        if (ccTerms(code, ver)) |t| return t;
    }
    return unknown;
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "normaliser golden table (R11 §5)" {
    const Case = struct { code: []const u8, ver: []const u8 = "", url: []const u8 = "", id: []const u8, sev: Severity };
    const cases = [_]Case{
        .{ .code = "cc0", .ver = "1.0", .id = "CC0-1.0", .sev = .ok },
        .{ .code = "by", .ver = "4.0", .id = "CC-BY-4.0", .sev = .credit },
        .{ .code = "by-nc", .ver = "3.0", .id = "CC-BY-NC-3.0", .sev = .warn },
        .{ .code = "by-sa", .ver = "4.0", .id = "CC-BY-SA-4.0", .sev = .warn },
        .{ .code = "by-nc-nd", .ver = "4.0", .id = "CC-BY-NC-ND-4.0", .sev = .block },
        .{ .code = "BY-ND", .ver = "2.5", .id = "CC-BY-ND-2.5", .sev = .block },
        .{ .code = "pdm", .ver = "1.0", .id = "PDM-1.0", .sev = .ok },
        .{ .code = "sampling+", .ver = "1.0", .id = "Sampling+-1.0", .sev = .credit },
        .{ .code = "Attribution", .id = "CC-BY-4.0", .sev = .credit },
        .{ .code = "Attribution NonCommercial", .id = "CC-BY-NC-4.0", .sev = .warn },
        .{ .code = "Creative Commons 0", .id = "CC0-1.0", .sev = .ok },
        .{ .code = "Sampling+", .id = "Sampling+-1.0", .sev = .credit },
        .{ .code = "http://creativecommons.org/licenses/by/3.0/", .id = "CC-BY-3.0", .sev = .credit },
        .{ .code = "", .url = "https://creativecommons.org/licenses/by-nc/4.0/", .id = "CC-BY-NC-4.0", .sev = .warn },
        .{ .code = "", .url = "http://creativecommons.org/publicdomain/zero/1.0/", .id = "CC0-1.0", .sev = .ok },
        .{ .code = "by", .ver = "9.9", .id = "UNKNOWN", .sev = .block },
        .{ .code = "all rights reserved", .id = "UNKNOWN", .sev = .block },
        .{ .code = "", .id = "UNKNOWN", .sev = .block },
    };
    for (cases) |c| {
        const t = normalise(c.code, c.ver, c.url);
        testing.expectEqualStrings(c.id, t.id) catch |e| {
            std.debug.print("case {s}/{s}/{s}\n", .{ c.code, c.ver, c.url });
            return e;
        };
        try testing.expectEqual(c.sev, t.severity());
    }
    try testing.expectEqualStrings("https://creativecommons.org/licenses/by-nc/3.0/", normalise("by-nc", "3.0", "").url);
}

test "licence sidecar round trip" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var l: Licence = .{
        .licence_id = "",
        .licence_url = "",
        .author = "Some \"Author\"",
        .title = "Kick 01",
        .source = "openverse",
        .source_id = "abc",
        .upstream = "freesound",
        .landing_url = "https://freesound.org/people/x/sounds/1",
        .attribution = "line",
    };
    l.setTerms(normalise("by-nc", "4.0", ""));
    try l.writeSidecar(testing.allocator, io, tmp.dir, "kick.mp3");
    var back = (try Licence.readSidecar(testing.allocator, io, tmp.dir, "kick.mp3")).?;
    defer back.deinit();
    try testing.expectEqualStrings("CC-BY-NC-4.0", back.value.licence_id);
    try testing.expectEqualStrings("Some \"Author\"", back.value.author);
    try testing.expect(back.value.noncommercial);
    try testing.expectEqual(Severity.warn, back.value.severity());
    try testing.expect((try Licence.readSidecar(testing.allocator, io, tmp.dir, "none.wav")) == null);
}

test "attribution line" {
    const a = try attributionLine(testing.allocator, "Kick", "ann", "https://x/1", "openverse", "freesound", normalise("cc0", "", ""));
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("\"Kick\" by ann (https://x/1) via freesound, licensed CC0-1.0 (https://creativecommons.org/publicdomain/zero/1.0/)", a);
}
