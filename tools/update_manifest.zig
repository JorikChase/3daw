//! D112 release helper (docs/release.md). Never uploads anything.
//!
//!   zig build update-manifest -- keygen <secret-key-file>
//!       Makes an Ed25519 key pair: writes the secret (128 hex) to the file (mode 600; keep it out
//!       of the repo) and prints the public key for buildcfg/update_pubkey.hex.
//!   zig build update-manifest -- make --zip Z --url U --version V --build N
//!                                     [--build-id ID] [--min-macos 26.0] [--notes TEXT]
//!                                     [--key <secret-key-file>] [--out update.json]
//!       Hashes the zip and writes the manifest (signed when --key is given).
//!   zig build update-manifest -- verify --manifest update.json --pubkey HEX [--zip Z]
const std = @import("std");
const update = @import("update");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return usage();
    const cwd = std.Io.Dir.cwd();
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "keygen")) {
        if (args.len != 3) return usage();
        const kp = std.crypto.sign.Ed25519.KeyPair.generate(io);
        var sk: [128]u8 = undefined;
        _ = std.fmt.bufPrint(&sk, "{x}", .{&kp.secret_key.toBytes()}) catch unreachable;
        var f = try cwd.createFile(io, args[2], .{ .exclusive = true, .permissions = .fromMode(0o600) });
        defer f.close(io);
        try f.writeStreamingAll(io, &sk);
        try f.writeStreamingAll(io, "\n");
        std.debug.print("secret key written to {s} (keep it private and backed up)\npublic key: {x}\n", .{ args[2], &kp.public_key.toBytes() });
        return;
    }
    var o: struct { zip: ?[]const u8 = null, url: ?[]const u8 = null, overlay: ?[]const u8 = null, overlay_url: ?[]const u8 = null, deps_hash: []const u8 = "", version: ?[]const u8 = null, build: ?u32 = null, build_id: []const u8 = "", min_macos: []const u8 = "", notes: []const u8 = "", key: ?[]const u8 = null, out: ?[]const u8 = null, manifest: ?[]const u8 = null, pubkey: ?[]const u8 = null } = .{};
    var i: usize = 2;
    while (i + 1 < args.len) : (i += 2) {
        const k = args[i];
        const v = args[i + 1];
        if (std.mem.eql(u8, k, "--zip")) o.zip = v else if (std.mem.eql(u8, k, "--url")) o.url = v else if (std.mem.eql(u8, k, "--overlay")) o.overlay = v else if (std.mem.eql(u8, k, "--overlay-url")) o.overlay_url = v else if (std.mem.eql(u8, k, "--deps-hash")) o.deps_hash = v else if (std.mem.eql(u8, k, "--version")) o.version = v else if (std.mem.eql(u8, k, "--build")) o.build = try std.fmt.parseInt(u32, v, 10) else if (std.mem.eql(u8, k, "--build-id")) o.build_id = v else if (std.mem.eql(u8, k, "--min-macos")) o.min_macos = v else if (std.mem.eql(u8, k, "--notes")) o.notes = v else if (std.mem.eql(u8, k, "--key")) o.key = v else if (std.mem.eql(u8, k, "--out")) o.out = v else if (std.mem.eql(u8, k, "--manifest")) o.manifest = v else if (std.mem.eql(u8, k, "--pubkey")) o.pubkey = v else return usage();
    }
    if (std.mem.eql(u8, cmd, "make")) {
        var hex: [64]u8 = undefined;
        const size = try update.hashFile(io, o.zip orelse return usage(), &hex);
        var ohex: [64]u8 = undefined;
        var osize: u64 = 0;
        const has_overlay = o.overlay != null and o.overlay_url != null;
        if (has_overlay) {
            osize = try update.hashFile(io, o.overlay.?, &ohex);
            _ = try update.source(o.overlay_url.?);
        }
        var m: update.Manifest = .{
            .schema = if (has_overlay) 2 else 1,
            .version = o.version orelse return usage(),
            .build = o.build orelse return usage(),
            .build_id = o.build_id,
            .url = o.url orelse return usage(),
            .sha256 = &hex,
            .size = size,
            .min_macos = o.min_macos,
            .notes = o.notes,
            .overlay_url = if (has_overlay) o.overlay_url.? else "",
            .overlay_sha256 = if (has_overlay) &ohex else "",
            .overlay_size = osize,
            .deps_hash = o.deps_hash,
        };
        _ = try update.source(m.url); // https only
        var sig: [128]u8 = undefined;
        if (o.key) |kf| {
            const secret = try cwd.readFileAlloc(io, kf, gpa, .limited(512));
            defer gpa.free(secret);
            try update.sign(m, secret, &sig);
            m.sig = &sig;
        }
        var aw: std.Io.Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try std.json.Stringify.value(m, .{ .whitespace = .indent_2 }, &aw.writer);
        try aw.writer.writeByte('\n');
        if (o.out) |p| try cwd.writeFile(io, .{ .sub_path = p, .data = aw.written() }) else std.debug.print("{s}", .{aw.written()});
        std.debug.print("{s}: {s} build {d} (schema {d}), {d} bytes{s}, {s}\n", .{ o.out orelse "stdout", m.version, m.build, m.schema, size, if (has_overlay) " + thin overlay" else "", if (m.sig.len > 0) "signed" else "UNSIGNED" });
        return;
    }
    if (std.mem.eql(u8, cmd, "verify")) {
        const bytes = try cwd.readFileAlloc(io, o.manifest orelse return usage(), gpa, .limited(update.max_manifest_bytes));
        defer gpa.free(bytes);
        const p = try update.parse(gpa, bytes);
        defer p.deinit();
        try update.verify(p.value, o.pubkey orelse return usage());
        if (o.zip) |z| {
            var hex: [64]u8 = undefined;
            const size = try update.hashFile(io, z, &hex);
            if (!std.ascii.eqlIgnoreCase(&hex, p.value.sha256) or (p.value.size != 0 and size != p.value.size)) return error.ChecksumMismatch;
        }
        std.debug.print("ok: {s} build {d} signature valid{s}\n", .{ p.value.version, p.value.build, if (o.zip != null) ", zip matches" else "" });
        return;
    }
    return usage();
}

fn usage() error{BadArguments} {
    std.debug.print(
        \\usage: update-manifest keygen <secret-key-file>
        \\       update-manifest make --zip Z --url https://… --version V --build N [--build-id ID] [--min-macos 26.0] [--notes T] [--key F] [--out update.json]
        \\       update-manifest verify --manifest update.json --pubkey HEX [--zip Z]
        \\
    , .{});
    return error.BadArguments;
}
