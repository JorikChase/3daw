//! Continual updates for the packaged 3DAW.app (D112; docs/release.md).
//!
//! A release publishes two assets: the zipped bundle and `update.json`, a small manifest:
//!
//!     { "schema": 1, "version": "0.1.2345", "build": 2345, "build_id": "abc1234-20261210",
//!       "url": "https://github.com/JorikChase/3daw/releases/download/v0.1.2345/3DAW-0.1.2345.zip",
//!       "sha256": "<hex>", "size": 41234567, "min_macos": "26.0", "notes": "…", "sig": "<hex>" }
//!
//! The app reads the manifest from `default_manifest_url` (GitHub's "latest release" redirect,
//! so no API token or rate limit), or from TDAW_UPDATE_URL (tests: a local file). `build` is the
//! git commit count, so newer = larger. `sig` is an Ed25519 signature over `signedPayload`; when
//! the app was built with a public key (-Dupdate_pubkey) a manifest without a valid signature is
//! refused. Without a key the zip is still checked against `sha256`, and only https / local URLs
//! are fetched.
//!
//! Installing: download → sha256 → `ditto -x -k` into a hidden folder next to the running app →
//! check the bundle id and build in its Info.plist → `codesign --verify` → swap with two renames
//! (the running app moves to `.3DAW-old-<build>.app`, the new one takes its name; a failed second
//! rename puts the old one back). The running process keeps its mapped files, so it carries on
//! until the user picks Relaunch; the old copy is deleted at the next start.
//!
//! Std only (no app imports): the app and tools/update_manifest.zig share it.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Ed25519 = std.crypto.sign.Ed25519;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const default_manifest_url = "https://github.com/JorikChase/3daw/releases/latest/download/update.json";
/// D199: fast live tester channel hosted on 3die.fr (thin overlay + full fallback, 30 s check).
pub const live_manifest_url = "https://3die.fr/3daw/updates/update.json";
pub const bundle_id = "org.3daw.dev"; // kept from scripts/package.sh: testers' privacy grants stay
pub const max_manifest_bytes = 64 * 1024;
pub const max_zip_bytes: u64 = 1 << 30;
const old_prefix = ".3DAW-old-";
const stage_prefix = ".3DAW-update-";

pub const Manifest = struct {
    schema: u32 = 1,
    version: []const u8,
    build: u32,
    build_id: []const u8 = "",
    url: []const u8,
    sha256: []const u8,
    size: u64 = 0,
    min_macos: []const u8 = "",
    notes: []const u8 = "",
    /// D199 schema 2: optional thin overlay zip (only changed binary/resources when bundled
    /// `.dylib`s match `deps_hash`), applied over an APFS clone of the running bundle.
    overlay_url: []const u8 = "",
    overlay_sha256: []const u8 = "",
    overlay_size: u64 = 0,
    deps_hash: []const u8 = "",
    sig: []const u8 = "",
};

pub const Error = error{
    BadManifest,
    BadSignature,
    Unsigned,
    InsecureUrl,
    FetchFailed,
    ChecksumMismatch,
    SizeMismatch,
    UnpackFailed,
    WrongBundle,
    WrongBuild,
    CodesignFailed,
    NotWritable,
    NotABundle,
    SwapFailed,
    TooOld,
};

/// Parses a manifest (schema 1 or 2; unknown fields ignored). Free with `.deinit()`.
pub fn parse(gpa: std.mem.Allocator, json: []const u8) Error!std.json.Parsed(Manifest) {
    const p = std.json.parseFromSlice(Manifest, gpa, json, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch return error.BadManifest;
    const m = p.value;
    if ((m.schema != 1 and m.schema != 2) or m.version.len == 0 or m.url.len == 0 or m.sha256.len != 64) {
        p.deinit();
        return error.BadManifest;
    }
    if (m.overlay_url.len > 0 and m.overlay_sha256.len != 64) {
        p.deinit();
        return error.BadManifest;
    }
    return p;
}

/// The bytes the release key signs: every field the install depends on, one per line.
pub fn signedPayload(buf: []u8, m: Manifest) ![]const u8 {
    if (m.schema == 2) {
        return std.fmt.bufPrint(buf, "3daw-update-v2\n{s}\n{d}\n{s}\n{s}\n{d}\n{s}\n{s}\n{s}\n{d}\n{s}\n", .{ m.version, m.build, m.url, m.sha256, m.size, m.min_macos, m.overlay_url, m.overlay_sha256, m.overlay_size, m.deps_hash });
    }
    return std.fmt.bufPrint(buf, "3daw-update-v1\n{s}\n{d}\n{s}\n{s}\n{d}\n{s}\n", .{ m.version, m.build, m.url, m.sha256, m.size, m.min_macos });
}

/// Checks `m.sig` against `pubkey_hex` (64 hex chars). Empty key: nothing to check.
pub fn verify(m: Manifest, pubkey_hex: []const u8) Error!void {
    if (pubkey_hex.len == 0) return;
    if (m.sig.len == 0) return error.Unsigned;
    var pk: [32]u8 = undefined;
    var sg: [64]u8 = undefined;
    _ = std.fmt.hexToBytes(&pk, pubkey_hex) catch return error.BadSignature;
    _ = std.fmt.hexToBytes(&sg, m.sig) catch return error.BadSignature;
    const key = Ed25519.PublicKey.fromBytes(pk) catch return error.BadSignature;
    var b: [4096]u8 = undefined;
    const msg = signedPayload(&b, m) catch return error.BadManifest;
    Ed25519.Signature.fromBytes(sg).verify(msg, key) catch return error.BadSignature;
}

/// Signs `m` (release tool and tests). `secret_hex` = 128 hex chars (Ed25519 secret key).
pub fn sign(m: Manifest, secret_hex: []const u8, out: *[128]u8) !void {
    var sk: [64]u8 = undefined;
    _ = try std.fmt.hexToBytes(&sk, std.mem.trim(u8, secret_hex, " \r\n\t"));
    const kp = try Ed25519.KeyPair.fromSecretKey(try Ed25519.SecretKey.fromBytes(sk));
    var b: [4096]u8 = undefined;
    const sig = try kp.sign(try signedPayload(&b, m), null);
    _ = std.fmt.bufPrint(out, "{x}", .{&sig.toBytes()}) catch unreachable;
}

/// Dotted-number compare ("26.0" < "26.1.2"); non-digits end a part.
pub fn versionLess(a: []const u8, b: []const u8) bool {
    var ia = std.mem.splitScalar(u8, a, '.');
    var ib = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const x = ia.next();
        const y = ib.next();
        if (x == null and y == null) return false;
        const nx = num(x orelse "0");
        const ny = num(y orelse "0");
        if (nx != ny) return nx < ny;
    }
}

fn num(s: []const u8) u64 {
    var n: u64 = 0;
    for (s) |c| {
        if (c < '0' or c > '9') break;
        n = n *| 10 +| (c - '0');
    }
    return n;
}

/// What a check found, for the menu.
pub const Offer = enum { newer, same_or_older, needs_newer_macos };

pub fn compare(m: Manifest, current_build: u32, macos: []const u8) Offer {
    if (m.build <= current_build) return .same_or_older;
    if (m.min_macos.len > 0 and macos.len > 0 and versionLess(macos, m.min_macos)) return .needs_newer_macos;
    return .newer;
}

// ------------------------------------------------------------------ fetching

pub const Source = union(enum) { https: []const u8, file: []const u8 };

/// https:// → curl; file:// or an absolute path → the file; anything else is refused.
pub fn source(url: []const u8) Error!Source {
    if (std.mem.startsWith(u8, url, "https://")) return .{ .https = url };
    if (std.mem.startsWith(u8, url, "file://")) return .{ .file = url["file://".len..] };
    if (url.len > 0 and url[0] == '/') return .{ .file = url };
    return error.InsecureUrl;
}

/// The manifest's bytes (caller frees).
pub fn fetchManifest(gpa: std.mem.Allocator, io: Io, url: []const u8) ![]u8 {
    switch (try source(url)) {
        .file => |p| return Io.Dir.cwd().readFileAlloc(io, p, gpa, .limited(max_manifest_bytes)) catch error.FetchFailed,
        .https => |u| {
            var mb: [32]u8 = undefined;
            const r = std.process.run(gpa, io, .{
                .argv = &.{ "/usr/bin/curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "--max-time", "20", "--max-filesize", std.fmt.bufPrint(&mb, "{d}", .{max_manifest_bytes}) catch unreachable, u },
                .stdout_limit = .limited(max_manifest_bytes),
            }) catch return error.FetchFailed;
            gpa.free(r.stderr);
            if (r.term != .exited or r.term.exited != 0) {
                gpa.free(r.stdout);
                return error.FetchFailed;
            }
            return r.stdout;
        },
    }
}

/// Downloads (or copies) `url` to the absolute path `dest`.
pub fn download(gpa: std.mem.Allocator, io: Io, url: []const u8, dest: []const u8) !void {
    const cwd = Io.Dir.cwd();
    switch (try source(url)) {
        .file => |p| cwd.copyFile(p, cwd, dest, io, .{}) catch return error.FetchFailed,
        .https => |u| {
            var mb: [32]u8 = undefined;
            try runOk(gpa, io, &.{ "/usr/bin/curl", "-fsSL", "--proto", "=https", "--proto-redir", "=https", "--max-time", "900", "--max-filesize", std.fmt.bufPrint(&mb, "{d}", .{max_zip_bytes}) catch unreachable, "-o", dest, u }, error.FetchFailed);
        },
    }
}

fn runOk(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, err: Error) Error!void {
    const r = std.process.run(gpa, io, .{ .argv = argv, .stdout_limit = .limited(1 << 16), .stderr_limit = .limited(1 << 16) }) catch return err;
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.log.warn("update: {s} failed: {s}", .{ argv[0], std.mem.trim(u8, r.stderr, " \n") });
        return err;
    }
}

/// sha256 of a file as lowercase hex, plus its size.
pub fn hashFile(io: Io, path: []const u8, out: *[64]u8) !u64 {
    var f = try Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var h = Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = try f.readPositional(io, &.{&buf}, off);
        if (n == 0) break;
        h.update(buf[0..n]);
        off += n;
    }
    _ = std.fmt.bufPrint(out, "{x}", .{&h.finalResult()}) catch unreachable;
    return off;
}

// ------------------------------------------------------------------ bundles

/// `<X>.app` for an executable at `<X>.app/Contents/MacOS/<exe>`, else null (a dev build).
pub fn bundleOf(exe_path: []const u8) ?[]const u8 {
    const macos = std.fs.path.dirname(exe_path) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(macos), "MacOS")) return null;
    const contents = std.fs.path.dirname(macos) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(contents), "Contents")) return null;
    const app = std.fs.path.dirname(contents) orelse return null;
    if (!std.mem.endsWith(u8, app, ".app")) return null;
    return app;
}

/// The `<string>` after `<key>name</key>` in an XML Info.plist.
pub fn plistString(xml: []const u8, name: []const u8) ?[]const u8 {
    var kb: [128]u8 = undefined;
    const key = std.fmt.bufPrint(&kb, "<key>{s}</key>", .{name}) catch return null;
    const k = std.mem.indexOf(u8, xml, key) orelse return null;
    const rest = xml[k + key.len ..];
    const s = std.mem.indexOf(u8, rest, "<string>") orelse return null;
    const e = std.mem.indexOf(u8, rest[s..], "</string>") orelse return null;
    // the next element must be the string (not another key)
    if (std.mem.indexOf(u8, rest[0..s], "<key>") != null) return null;
    return rest[s + "<string>".len .. s + e];
}

pub const Policy = struct {
    bundle_id: []const u8 = bundle_id,
    /// `codesign --verify --deep --strict` on the new bundle (tests of the swap may skip it).
    codesign: bool = true,
};

/// Reads `Contents/Resources/deps.sha256` from a bundle (trimmed), or null if absent.
pub fn bundleDepsHash(io: Io, app_path: []const u8, buf: []u8) ?[]const u8 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "{s}/Contents/Resources/deps.sha256", .{app_path}) catch return null;
    var f = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    const n = f.readPositional(io, &.{buf}, 0) catch return null;
    const s = std.mem.trim(u8, buf[0..n], " \r\n\t");
    return if (s.len > 0) s else null;
}

/// Downloads, checks, unpacks and swaps `m` into place of the bundle at `app_path`. `cache`
/// (absolute) holds the download. On success the old bundle is `<parent>/.3DAW-old-<n>.app`.
/// When `m` provides a thin overlay whose `deps_hash` matches the running bundle's `.dylib`s,
/// only the overlay is downloaded and applied on top of an APFS clone of `app_path` (D199).
pub fn install(gpa: std.mem.Allocator, io: Io, m: Manifest, app_path: []const u8, cache: []const u8, pol: Policy) !void {
    const cwd = Io.Dir.cwd();
    const parent = std.fs.path.dirname(app_path) orelse return error.NotABundle;
    cwd.access(io, parent, .{ .write = true }) catch return error.NotWritable;

    var dhb: [128]u8 = undefined;
    const use_overlay = m.overlay_url.len > 0 and m.overlay_sha256.len == 64 and m.deps_hash.len > 0 and
        if (bundleDepsHash(io, app_path, &dhb)) |cur| std.ascii.eqlIgnoreCase(cur, m.deps_hash) else false;
    const dl_url = if (use_overlay) m.overlay_url else m.url;
    const dl_sha = if (use_overlay) m.overlay_sha256 else m.sha256;
    const dl_size = if (use_overlay) m.overlay_size else m.size;

    // 1. download + checksum
    cwd.createDirPath(io, cache) catch return error.NotWritable;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const zip = try std.fmt.bufPrint(&pb, "{s}/3DAW-{d}{s}.zip", .{ cache, m.build, if (use_overlay) "-overlay" else "" });
    cwd.deleteFile(io, zip) catch {};
    try download(gpa, io, dl_url, zip);
    defer cwd.deleteFile(io, zip) catch {};
    var hex: [64]u8 = undefined;
    const size = hashFile(io, zip, &hex) catch return error.FetchFailed;
    if (dl_size != 0 and size != dl_size) return error.SizeMismatch;
    if (!std.ascii.eqlIgnoreCase(&hex, dl_sha)) return error.ChecksumMismatch;

    // 2. unpack next to the running app (same volume: the swap is two renames)
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    const stage = try std.fmt.bufPrint(&sb, "{s}/{s}{d}", .{ parent, stage_prefix, m.build });
    cwd.deleteTree(io, stage) catch {};
    cwd.createDirPath(io, stage) catch return error.NotWritable;
    defer cwd.deleteTree(io, stage) catch {};
    var nb: [std.fs.max_path_bytes]u8 = undefined;
    const new_app = if (use_overlay) blk: {
        // APFS copy-on-write clone of the running bundle (keeps unchanged dylibs/fonts), then
        // unpack the thin overlay on top and re-seal the ad-hoc signature.
        const cloned = try std.fmt.bufPrint(&nb, "{s}/3DAW.app", .{stage});
        runOk(gpa, io, &.{ "/bin/cp", "-cR", app_path, cloned }, error.UnpackFailed) catch
            try runOk(gpa, io, &.{ "/bin/cp", "-R", app_path, cloned }, error.UnpackFailed);
        try runOk(gpa, io, &.{ "/usr/bin/ditto", "-x", "-k", zip, stage }, error.UnpackFailed);
        if (pol.codesign) {
            var eb: [std.fs.max_path_bytes]u8 = undefined;
            const ent = try std.fmt.bufPrint(&eb, "{s}/Contents/Resources/3DAW.entitlements", .{cloned});
            const has_ent = if (cwd.access(io, ent, .{})) |_| true else |_| false;
            if (has_ent) {
                try runOk(gpa, io, &.{ "/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", "--options", "runtime", "--entitlements", ent, cloned }, error.CodesignFailed);
            } else {
                try runOk(gpa, io, &.{ "/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", cloned }, error.CodesignFailed);
            }
        }
        break :blk cloned;
    } else blk: {
        try runOk(gpa, io, &.{ "/usr/bin/ditto", "-x", "-k", zip, stage }, error.UnpackFailed);
        break :blk try findApp(io, stage, &nb);
    };

    // 3. is it what the manifest says?
    try checkBundle(gpa, io, new_app, pol.bundle_id, m.build);
    if (pol.codesign) try runOk(gpa, io, &.{ "/usr/bin/codesign", "--verify", "--deep", "--strict", new_app }, error.CodesignFailed);

    // 4. swap
    try swap(io, app_path, new_app);
}

fn findApp(io: Io, stage: []const u8, out: []u8) ![]const u8 {
    var d = Io.Dir.cwd().openDir(io, stage, .{ .iterate = true }) catch return error.UnpackFailed;
    defer d.close(io);
    var it = d.iterate();
    while (it.next(io) catch return error.UnpackFailed) |e| {
        if (e.kind == .directory and std.mem.endsWith(u8, e.name, ".app")) return std.fmt.bufPrint(out, "{s}/{s}", .{ stage, e.name }) catch error.UnpackFailed;
    }
    return error.UnpackFailed;
}

/// The bundle at `app` has `id` and CFBundleVersion `build`.
pub fn checkBundle(gpa: std.mem.Allocator, io: Io, app: []const u8, id: []const u8, build: u32) !void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const plist = try std.fmt.bufPrint(&pb, "{s}/Contents/Info.plist", .{app});
    const xml = Io.Dir.cwd().readFileAlloc(io, plist, gpa, .limited(1 << 20)) catch return error.WrongBundle;
    defer gpa.free(xml);
    if (!std.mem.eql(u8, plistString(xml, "CFBundleIdentifier") orelse "", id)) return error.WrongBundle;
    const v = plistString(xml, "CFBundleVersion") orelse return error.WrongBuild;
    if ((std.fmt.parseInt(u32, v, 10) catch return error.WrongBuild) != build) return error.WrongBuild;
}

/// Moves `app_path` aside and `new_app` into its place; puts the old one back if that fails.
pub fn swap(io: Io, app_path: []const u8, new_app: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const parent = std.fs.path.dirname(app_path) orelse return error.NotABundle;
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const old = try std.fmt.bufPrint(&ob, "{s}/{s}{d}.app", .{ parent, old_prefix, std.c.getpid() });
    cwd.deleteTree(io, old) catch {};
    cwd.rename(app_path, cwd, old, io) catch return error.SwapFailed;
    cwd.rename(new_app, cwd, app_path, io) catch {
        cwd.rename(old, cwd, app_path, io) catch {};
        return error.SwapFailed;
    };
}

/// Deletes what earlier updates left next to the bundle (old copies, half-done stages).
/// Returns how many it removed.
pub fn cleanup(io: Io, app_path: []const u8) usize {
    const parent = std.fs.path.dirname(app_path) orelse return 0;
    var d = Io.Dir.cwd().openDir(io, parent, .{ .iterate = true }) catch return 0;
    defer d.close(io);
    var names: [16][128]u8 = undefined;
    var lens: [16]usize = undefined;
    var n: usize = 0;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (n == names.len) break;
        if (e.kind != .directory or e.name.len > 128) continue;
        if (!std.mem.startsWith(u8, e.name, old_prefix) and !std.mem.startsWith(u8, e.name, stage_prefix)) continue;
        @memcpy(names[n][0..e.name.len], e.name);
        lens[n] = e.name.len;
        n += 1;
    }
    var removed: usize = 0;
    for (0..n) |k| {
        d.deleteTree(io, names[k][0..lens[k]]) catch continue;
        removed += 1;
    }
    return removed;
}

/// Starts `open -n <app> [--env K=V…] --args <args…>` once process `pid` has exited (the
/// relaunch after an update: same arguments, same HOME and TDAW_* settings as this run).
pub fn relaunchAfterExit(gpa: std.mem.Allocator, io: Io, app_path: []const u8, pid: std.c.pid_t, args: []const []const u8, env: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    var b: [24]u8 = undefined;
    try argv.appendSlice(gpa, &.{ "/bin/sh", "-c", "pid=$1; shift; while kill -0 \"$pid\" 2>/dev/null; do sleep 0.05; done; exec /usr/bin/open -n \"$@\"", "3daw-relaunch", try std.fmt.bufPrint(&b, "{d}", .{pid}) });
    for (env) |e| try argv.appendSlice(gpa, &.{ "--env", e });
    try argv.append(gpa, app_path);
    if (args.len > 0) {
        try argv.append(gpa, "--args");
        try argv.appendSlice(gpa, args);
    }
    var child = try std.process.spawn(io, .{ .argv = argv.items, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    _ = &child; // detached: it outlives us
}

// ------------------------------------------------------------------ the app's updater

/// What the menu shows. Written by the worker thread before `phase` (release); read by the UI
/// thread after it (acquire). One job at a time, so there is a single writer.
pub const Phase = enum(u8) { off, idle, checking, up_to_date, available, too_new_macos, installing, ready, failed };

pub const Updater = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// The running bundle (null: a dev build, which never updates itself).
    app_path: ?[]const u8,
    cache: []const u8,
    url: []const u8,
    pubkey: []const u8,
    current_build: u32,
    macos: []const u8,
    policy: Policy = .{},
    phase: std.atomic.Value(Phase) = .init(.idle),
    thread: ?std.Thread = null,
    last_check_ns: i96 = 0,
    // the found release (valid while phase is available / installing / ready / too_new_macos)
    version_buf: [32]u8 = undefined,
    version_len: usize = 0,
    notes_buf: [160]u8 = undefined,
    notes_len: usize = 0,
    err_buf: [96]u8 = undefined,
    err_len: usize = 0,
    manifest: ?std.json.Parsed(Manifest) = null,

    pub fn version(u: *const Updater) []const u8 {
        return u.version_buf[0..u.version_len];
    }
    pub fn notes(u: *const Updater) []const u8 {
        return u.notes_buf[0..u.notes_len];
    }
    pub fn err(u: *const Updater) []const u8 {
        return u.err_buf[0..u.err_len];
    }
    pub fn busy(u: *const Updater) bool {
        const p = u.phase.load(.acquire);
        return p == .checking or p == .installing;
    }

    /// Starts a check in the background (no-op while one runs).
    pub fn check(u: *Updater) void {
        u.start(.checking, checkJob);
    }

    /// Downloads and swaps the found release in the background.
    pub fn installFound(u: *Updater) void {
        if (u.phase.load(.acquire) != .available) return;
        u.start(.installing, installJob);
    }

    fn start(u: *Updater, p: Phase, comptime job: fn (*Updater) void) void {
        if (u.busy() or u.phase.load(.acquire) == .off) return;
        u.join();
        u.phase.store(p, .release);
        u.thread = std.Thread.spawn(.{}, job, .{u}) catch {
            u.fail("no thread");
            return;
        };
    }

    pub fn join(u: *Updater) void {
        if (u.thread) |t| t.join();
        u.thread = null;
    }

    pub fn deinit(u: *Updater) void {
        u.join();
        if (u.manifest) |m| m.deinit();
        u.manifest = null;
    }

    fn fail(u: *Updater, msg: []const u8) void {
        u.err_len = @min(msg.len, u.err_buf.len);
        @memcpy(u.err_buf[0..u.err_len], msg[0..u.err_len]);
        std.log.warn("update: {s}", .{msg});
        u.phase.store(.failed, .release);
    }

    fn setText(buf: []u8, len: *usize, s: []const u8) void {
        len.* = @min(s.len, buf.len);
        @memcpy(buf[0..len.*], s[0..len.*]);
    }

    /// Synchronous check (the worker, and tests).
    pub fn checkNow(u: *Updater) Phase {
        u.last_check_ns = Io.Timestamp.now(u.io, .awake).nanoseconds;
        const bytes = fetchManifest(u.gpa, u.io, u.url) catch |e| return u.failErr("check", e);
        defer u.gpa.free(bytes);
        const p = parse(u.gpa, bytes) catch |e| return u.failErr("check", e);
        verify(p.value, u.pubkey) catch |e| {
            p.deinit();
            return u.failErr("check", e);
        };
        if (u.manifest) |old| old.deinit();
        u.manifest = p;
        const m = p.value;
        setText(&u.version_buf, &u.version_len, m.version);
        setText(&u.notes_buf, &u.notes_len, m.notes);
        const ph: Phase = switch (compare(m, u.current_build, u.macos)) {
            .newer => .available,
            .same_or_older => .up_to_date,
            .needs_newer_macos => .too_new_macos,
        };
        std.log.info("update: checked {s}: {s} (build {d}; running {d}) -> {t}", .{ u.url, m.version, m.build, u.current_build, ph });
        u.phase.store(ph, .release);
        return ph;
    }

    /// Synchronous install of the found release (the worker, and tests).
    pub fn installNow(u: *Updater) Phase {
        const p = u.manifest orelse return u.failErr("install", error.BadManifest);
        const app = u.app_path orelse return u.failErr("install", error.NotABundle);
        install(u.gpa, u.io, p.value, app, u.cache, u.policy) catch |e| return u.failErr("install", e);
        std.log.info("update: {s} installed at {s}; relaunch to use it", .{ p.value.version, app });
        u.phase.store(.ready, .release);
        return .ready;
    }

    fn failErr(u: *Updater, what: []const u8, e: anyerror) Phase {
        var b: [96]u8 = undefined;
        u.fail(std.fmt.bufPrint(&b, "{s} failed: {s}", .{ what, describe(e) }) catch what);
        return .failed;
    }

    fn checkJob(u: *Updater) void {
        _ = u.checkNow();
    }
    fn installJob(u: *Updater) void {
        _ = u.installNow();
    }
};

/// A short reason for the menu.
pub fn describe(e: anyerror) []const u8 {
    return switch (e) {
        error.FetchFailed => "no connection or no release",
        error.BadManifest => "the release manifest is malformed",
        error.BadSignature => "the release signature is wrong",
        error.Unsigned => "the release is not signed",
        error.InsecureUrl => "not an https link",
        error.ChecksumMismatch, error.SizeMismatch => "the download is damaged",
        error.UnpackFailed => "the download did not unpack",
        error.WrongBundle, error.WrongBuild => "the download is not this release of 3DAW",
        error.CodesignFailed => "the download's signature is broken",
        error.NotWritable => "the app's folder is read-only",
        error.NotABundle => "not running from 3DAW.app",
        error.SwapFailed => "could not replace the app",
        else => @errorName(e),
    };
}

// ------------------------------------------------------------------ tests (local fake releases only; never the network)

const testing = std.testing;

const test_secret = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a";
const test_public = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a";

fn sampleManifest() Manifest {
    return .{ .version = "0.1.900", .build = 900, .url = "/nowhere/3DAW.zip", .sha256 = "a" ** 64, .size = 10, .min_macos = "26.0" };
}

test "manifest: parse, signature, newer / older / macOS gate" {
    var m = sampleManifest();
    var sig: [128]u8 = undefined;
    try sign(m, test_secret, &sig);
    m.sig = &sig;
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try std.json.Stringify.value(m, .{}, &aw.writer);
    const p = try parse(testing.allocator, aw.written());
    defer p.deinit();
    try testing.expectEqualStrings("0.1.900", p.value.version);
    try verify(p.value, test_public);
    try verify(p.value, ""); // no key built in: nothing to check
    // any signed field changed: refused
    var t = p.value;
    t.url = "/elsewhere/3DAW.zip";
    try testing.expectError(error.BadSignature, verify(t, test_public));
    t = p.value;
    t.build = 901;
    try testing.expectError(error.BadSignature, verify(t, test_public));
    t = p.value;
    t.sig = "";
    try testing.expectError(error.Unsigned, verify(t, test_public));
    try testing.expectEqual(Offer.newer, compare(p.value, 899, "26.6.2"));
    try testing.expectEqual(Offer.same_or_older, compare(p.value, 900, "26.6.2"));
    try testing.expectEqual(Offer.same_or_older, compare(p.value, 1000, "26.6.2"));
    try testing.expectEqual(Offer.needs_newer_macos, compare(p.value, 1, "15.4"));
    try testing.expectError(error.BadManifest, parse(testing.allocator, "{\"version\":\"1\",\"build\":2}"));
    try testing.expectError(error.BadManifest, parse(testing.allocator, "not json"));
}

test "urls, versions, plist, bundle path" {
    try testing.expectError(error.InsecureUrl, source("http://example.com/update.json"));
    try testing.expectError(error.InsecureUrl, source("ftp://x"));
    try testing.expect(source("https://github.com/x") catch unreachable == .https);
    try testing.expectEqualStrings("/tmp/u.json", (try source("file:///tmp/u.json")).file);
    try testing.expect(versionLess("15.4", "26.0"));
    try testing.expect(!versionLess("26.0", "26"));
    try testing.expect(versionLess("26.0", "26.0.1"));
    try testing.expect(!versionLess("26.10", "26.9"));
    const xml = "<dict><key>CFBundleIdentifier</key><string>org.3daw.dev</string><key>CFBundleVersion</key>\n  <string>42</string></dict>";
    try testing.expectEqualStrings("org.3daw.dev", plistString(xml, "CFBundleIdentifier").?);
    try testing.expectEqualStrings("42", plistString(xml, "CFBundleVersion").?);
    try testing.expect(plistString(xml, "CFBundleName") == null);
    try testing.expectEqualStrings("/Applications/3DAW.app", bundleOf("/Applications/3DAW.app/Contents/MacOS/3daw").?);
    try testing.expect(bundleOf("/Users/x/3DAW/zig-out/bin/3daw") == null);
}

/// A fake release: `<dir>/rel/3DAW.app` (Info.plist + a script executable, ad-hoc signed when
/// `signed`), zipped to `<dir>/rel/3DAW.zip`; returns the manifest JSON pointing at it.
fn fakeRelease(io: Io, base: []const u8, build: u32, id: []const u8, signed: bool, buf: []u8) ![]const u8 {
    const gpa = testing.allocator;
    const cwd = Io.Dir.cwd();
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrint(&b1, "{s}/rel{d}", .{ base, build });
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const macos = try std.fmt.bufPrint(&b2, "{s}/3DAW.app/Contents/MacOS", .{rel});
    try cwd.createDirPath(io, macos);
    var b3: [std.fs.max_path_bytes]u8 = undefined;
    var xb: [1024]u8 = undefined;
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&b3, "{s}/3DAW.app/Contents/Info.plist", .{rel}), .data = try std.fmt.bufPrint(&xb,
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<plist version="1.0"><dict>
        \\  <key>CFBundleIdentifier</key><string>{s}</string>
        \\  <key>CFBundleExecutable</key><string>3daw</string>
        \\  <key>CFBundlePackageType</key><string>APPL</string>
        \\  <key>CFBundleVersion</key><string>{d}</string>
        \\</dict></plist>
        \\
    , .{ id, build }) });
    var b4: [std.fs.max_path_bytes]u8 = undefined;
    const exe = try std.fmt.bufPrint(&b4, "{s}/3daw", .{macos});
    try cwd.writeFile(io, .{ .sub_path = exe, .data = "#!/bin/sh\necho 3daw\n" });
    try runOk(gpa, io, &.{ "/bin/chmod", "+x", exe }, error.UnpackFailed);
    var b5: [std.fs.max_path_bytes]u8 = undefined;
    const app = try std.fmt.bufPrint(&b5, "{s}/3DAW.app", .{rel});
    if (signed) try runOk(gpa, io, &.{ "/usr/bin/codesign", "--force", "--sign", "-", app }, error.CodesignFailed);
    var b6: [std.fs.max_path_bytes]u8 = undefined;
    const zip = try std.fmt.bufPrint(&b6, "{s}/3DAW.zip", .{rel});
    try runOk(gpa, io, &.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", app, zip }, error.UnpackFailed);
    var hex: [64]u8 = undefined;
    const size = try hashFile(io, zip, &hex);
    var m: Manifest = .{ .version = "0.1.999", .build = build, .url = zip, .sha256 = &hex, .size = size, .notes = "fake release for tests" };
    var sig: [128]u8 = undefined;
    try sign(m, test_secret, &sig);
    m.sig = &sig;
    var w: Io.Writer = .fixed(buf);
    try std.json.Stringify.value(m, .{}, &w);
    return w.buffered();
}

fn tmpPath(io: Io, tmp: *testing.TmpDir, buf: []u8) ![]const u8 {
    const n = try tmp.dir.realPath(io, buf);
    return buf[0..n];
}

fn readVersion(io: Io, app: []const u8) !u32 {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const xml = try Io.Dir.cwd().readFileAlloc(io, try std.fmt.bufPrint(&pb, "{s}/Contents/Info.plist", .{app}), testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(xml);
    return std.fmt.parseInt(u32, plistString(xml, "CFBundleVersion").?, 10);
}

test "updater: local fake manifest → check → install swaps the bundle → cleanup" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmpPath(io, &tmp, &bb);
    const cwd = Io.Dir.cwd();

    // "installed" build 100 in <base>/Apps, release 101 next to it
    var jb: [2048]u8 = undefined;
    const json100 = try fakeRelease(io, base, 100, bundle_id, true, &jb);
    _ = json100;
    var ab: [std.fs.max_path_bytes]u8 = undefined;
    const apps = try std.fmt.bufPrint(&ab, "{s}/Apps", .{base});
    try cwd.createDirPath(io, apps);
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    const installed = try std.fmt.bufPrint(&ib, "{s}/3DAW.app", .{apps});
    var sb: [std.fs.max_path_bytes]u8 = undefined;
    try cwd.rename(try std.fmt.bufPrint(&sb, "{s}/rel100/3DAW.app", .{base}), cwd, installed, io);

    var jb2: [2048]u8 = undefined;
    const json = try fakeRelease(io, base, 101, bundle_id, true, &jb2);
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    const manifest = try std.fmt.bufPrint(&mb, "{s}/update.json", .{base});
    try cwd.writeFile(io, .{ .sub_path = manifest, .data = json });
    var ub: [std.fs.max_path_bytes + 8]u8 = undefined;
    const url = try std.fmt.bufPrint(&ub, "file://{s}", .{manifest});
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cb, "{s}/cache", .{base});

    var u: Updater = .{ .gpa = gpa, .io = io, .app_path = installed, .cache = cache, .url = url, .pubkey = test_public, .current_build = 100, .macos = "26.0" };
    defer u.deinit();
    try testing.expectEqual(Phase.available, u.checkNow());
    try testing.expectEqualStrings("0.1.999", u.version());
    try testing.expectEqual(Phase.ready, u.installNow());
    try testing.expectEqual(@as(u32, 101), try readVersion(io, installed));
    // the old copy sits hidden next to it until the next start
    try testing.expectEqual(@as(usize, 1), cleanup(io, installed));
    try testing.expectEqual(@as(usize, 0), cleanup(io, installed));
    try testing.expectEqual(@as(u32, 101), try readVersion(io, installed));

    // now up to date: same manifest, running 101
    u.current_build = 101;
    try testing.expectEqual(Phase.up_to_date, u.checkNow());

    // the background path does the same (thread + atomics)
    u.current_build = 100;
    u.check();
    u.join();
    try testing.expectEqual(Phase.available, u.phase.load(.acquire));
}

test "updater: refuses a tampered zip, a wrong bundle, a bad signature; the app stays" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmpPath(io, &tmp, &bb);
    const cwd = Io.Dir.cwd();

    var jb: [2048]u8 = undefined;
    _ = try fakeRelease(io, base, 100, bundle_id, true, &jb);
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    const installed = try std.fmt.bufPrint(&ib, "{s}/rel100/3DAW.app", .{base});
    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cb, "{s}/cache", .{base});

    // a) the zip changed after the manifest was made
    var jb2: [2048]u8 = undefined;
    const good = try fakeRelease(io, base, 101, bundle_id, true, &jb2);
    const pg = try parse(gpa, good);
    defer pg.deinit();
    var zb: [std.fs.max_path_bytes]u8 = undefined;
    const zip = try std.fmt.bufPrint(&zb, "{s}/rel101/3DAW.zip", .{base});
    const orig = try cwd.readFileAlloc(io, zip, gpa, .limited(1 << 24));
    defer gpa.free(orig);
    const bad = try gpa.dupe(u8, orig);
    defer gpa.free(bad);
    bad[bad.len / 2] ^= 0xff;
    try cwd.writeFile(io, .{ .sub_path = zip, .data = bad });
    try testing.expectError(error.ChecksumMismatch, install(gpa, io, pg.value, installed, cache, .{}));
    try testing.expectEqual(@as(u32, 100), try readVersion(io, installed));

    // b) another app's bundle id
    var jb3: [2048]u8 = undefined;
    const other = try fakeRelease(io, base, 102, "com.example.other", true, &jb3);
    const po = try parse(gpa, other);
    defer po.deinit();
    try testing.expectError(error.WrongBundle, install(gpa, io, po.value, installed, cache, .{}));

    // c) unsigned bundle: codesign refuses
    var jb4: [2048]u8 = undefined;
    const unsigned = try fakeRelease(io, base, 103, bundle_id, false, &jb4);
    const pu = try parse(gpa, unsigned);
    defer pu.deinit();
    try testing.expectError(error.CodesignFailed, install(gpa, io, pu.value, installed, cache, .{}));
    try testing.expectEqual(@as(u32, 100), try readVersion(io, installed));

    // d) manifest signed by someone else
    var mb: [std.fs.max_path_bytes]u8 = undefined;
    const manifest = try std.fmt.bufPrint(&mb, "{s}/update.json", .{base});
    try cwd.writeFile(io, .{ .sub_path = manifest, .data = other });
    var u: Updater = .{ .gpa = gpa, .io = io, .app_path = installed, .cache = cache, .url = manifest, .pubkey = "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", .current_build = 100, .macos = "26.0" };
    defer u.deinit();
    try testing.expectEqual(Phase.failed, u.checkNow());
    try testing.expect(std.mem.indexOf(u8, u.err(), "signature") != null);
    // e) dev build: never installs
    u.pubkey = test_public;
    u.app_path = null;
    try testing.expectEqual(Phase.available, u.checkNow());
    try testing.expectEqual(Phase.failed, u.installNow());
    try testing.expectEqual(@as(u32, 100), try readVersion(io, installed));
    // f) no stage or old copy left behind
    try testing.expectEqual(@as(usize, 0), cleanup(io, installed));
}

test "D199 updater: schema 2 thin overlay updates matching deps_hash and keeps unchanged dylibs" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var bb: [std.fs.max_path_bytes]u8 = undefined;
    const base = try tmpPath(io, &tmp, &bb);
    const cwd = Io.Dir.cwd();

    // Installed build 100 with an untouched resource + matching deps.sha256
    var jb: [2048]u8 = undefined;
    _ = try fakeRelease(io, base, 100, bundle_id, false, &jb);
    var ib: [std.fs.max_path_bytes]u8 = undefined;
    const installed = try std.fmt.bufPrint(&ib, "{s}/rel100/3DAW.app", .{base});
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try cwd.createDirPath(io, try std.fmt.bufPrint(&pb, "{s}/Contents/Resources/fonts", .{installed}));
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/Contents/Resources/fonts/unchanged.ttf", .{installed}), .data = "unchanged-asset-bytes" });
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/Contents/Resources/deps.sha256", .{installed}), .data = "deadbeef1234\n" });

    // Thin overlay zip for build 101 containing ONLY Info.plist + updated 3daw (no libfake.dylib!)
    var ob: [std.fs.max_path_bytes]u8 = undefined;
    const odir = try std.fmt.bufPrint(&ob, "{s}/overlay101", .{base});
    try cwd.createDirPath(io, try std.fmt.bufPrint(&pb, "{s}/3DAW.app/Contents/MacOS", .{odir}));
    try cwd.writeFile(io, .{ .sub_path = try std.fmt.bufPrint(&pb, "{s}/3DAW.app/Contents/Info.plist", .{odir}), .data =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<plist version="1.0"><dict>
        \\  <key>CFBundleIdentifier</key><string>org.3daw.dev</string>
        \\  <key>CFBundleExecutable</key><string>3daw</string>
        \\  <key>CFBundlePackageType</key><string>APPL</string>
        \\  <key>CFBundleVersion</key><string>101</string>
        \\</dict></plist>
        \\
    });
    const new_exe = try std.fmt.bufPrint(&pb, "{s}/3DAW.app/Contents/MacOS/3daw", .{odir});
    try cwd.writeFile(io, .{ .sub_path = new_exe, .data = "#!/bin/sh\necho 3daw-101\n" });
    try runOk(gpa, io, &.{ "/bin/chmod", "+x", new_exe }, error.UnpackFailed);
    var ozb: [std.fs.max_path_bytes]u8 = undefined;
    const ozip = try std.fmt.bufPrint(&ozb, "{s}/overlay101.zip", .{base});
    var oapp: [std.fs.max_path_bytes]u8 = undefined;
    try runOk(gpa, io, &.{ "/usr/bin/ditto", "-c", "-k", "--keepParent", try std.fmt.bufPrint(&oapp, "{s}/3DAW.app", .{odir}), ozip }, error.UnpackFailed);

    var ohex: [64]u8 = undefined;
    const osize = try hashFile(io, ozip, &ohex);
    var m: Manifest = .{
        .schema = 2,
        .version = "0.1.101",
        .build = 101,
        .url = "/nonexistent/full.zip", // proves overlay path was taken, not full zip!
        .sha256 = "b" ** 64,
        .size = 999,
        .overlay_url = ozip,
        .overlay_sha256 = &ohex,
        .overlay_size = osize,
        .deps_hash = "deadbeef1234",
    };
    var sig: [128]u8 = undefined;
    try sign(m, test_secret, &sig);
    m.sig = &sig;
    try verify(m, test_public);

    var cb: [std.fs.max_path_bytes]u8 = undefined;
    const cache = try std.fmt.bufPrint(&cb, "{s}/cache", .{base});
    try install(gpa, io, m, installed, cache, .{ .codesign = true });
    try testing.expectEqual(@as(u32, 101), try readVersion(io, installed));
    // Unchanged assets survived from the APFS clone!
    const kept = try cwd.readFileAlloc(io, try std.fmt.bufPrint(&pb, "{s}/Contents/Resources/fonts/unchanged.ttf", .{installed}), gpa, .limited(1024));
    defer gpa.free(kept);
    try testing.expectEqualStrings("unchanged-asset-bytes", kept);
    try testing.expectEqual(@as(usize, 1), cleanup(io, installed));
}
