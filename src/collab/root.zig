//! 3DAW collaboration (M2 WS-M; D14, D15, D37, D38, A5, A9, A11; R6).
//!
//! A `Session` holds the shared Loro project document (in libcollab, Rust) and a materialized
//! `core.Project` view of it. Edits go in as `core.Command`s: each is first applied with
//! `core.Project.apply` to a scratch copy (same validation rules as solo editing), the before/after
//! difference becomes one Loro commit (one undo step for that user), and remote changes come back
//! through `materialize`. Presence and knob drags are ephemeral (never in history); media syncs by
//! BLAKE3 hash over iroh-blobs. See docs/m2/WS-M.md.
//!
//! Threading: call from one thread (the UI/control thread). Networking runs on libcollab's own
//! runtime; nothing here touches the audio thread.
const std = @import("std");
const core = @import("core");
pub const ffi = @import("ffi.zig");
/// R27: the schema moved to core (the op-DAG history uses it); collab keeps this name.
pub const schema = @import("core").schema;

const P = core.project;
const Allocator = std.mem.Allocator;

/// `PeerTooOld`: the host runs a 3DAW from before version handshakes (R32); `Incompatible`: the
/// host's protocol or compatibility epoch does not match ours (see `Session.refusals`).
pub const Error = error{ OpenFailed, BadTicket, ConnectFailed, Rejected, Timeout, Io, Doc, NotShared, OutOfMemory, Corrupt, PeerTooOld, Incompatible } || P.ApplyError;

pub const presence_colours = 8;

/// Stable presence colour for a user id (A5): hash mod 8. `peers()` bumps collisions.
/// Longest prefix of `s` no longer than `max` bytes that does not split a UTF-8 sequence.
pub fn utf8Prefix(s: []const u8, max: usize) usize {
    if (s.len <= max) return s.len;
    var n = max;
    while (n > 0 and (s[n] & 0xc0) == 0x80) n -= 1;
    return n;
}

pub fn colourOf(user_id: []const u8) u8 {
    return @intCast(std.hash.Fnv1a_32.hash(user_id) % presence_colours);
}

pub const Identity = struct {
    /// Stable per user (e.g. account id or a UUID kept in prefs). Names the undo stack and presence.
    user_id: []const u8,
    /// Display name for presence.
    name: []const u8,
    /// Device key (persist `Session.secretKey()` to keep the same iroh endpoint id). null = new.
    secret_key: ?[32]u8 = null,
};

pub const Network = enum(u32) {
    /// Direct addresses only, no relays or lookup: same machine / LAN (tests).
    local = 0,
    /// iroh N0 preset: n0 DNS/pkarr + n0 public relays (A11, development).
    n0 = 1,
    /// No endpoint: in-process tests that sync with `exportUpdates`/`importUpdates`.
    offline = 2,
};

pub const Options = struct {
    network: Network = .n0,
    /// How long `join` waits for the host's state.
    join_timeout_ms: u32 = 15_000,
    /// This app's version and build id, shown to peers (R32 handshake, status line).
    version: []const u8 = "dev",
    build: []const u8 = "",
};

/// A peer the session could not work with because of its version (R32).
pub const Refusal = struct {
    endpoint: [32]u8,
    why: Why,
    /// The peer's app version ("" for a build from before the handshake).
    version: P.Name,
    at_ms: i64,

    pub const Why = enum {
        /// No version handshake: a 3DAW from before it (it must update).
        pre_handshake,
        /// Its protocol / compatibility epoch is older than any we speak (it must update).
        peer_older,
        /// Newer than any we speak (we must update).
        peer_newer,
    };
};

/// A connected peer's version (from the handshake).
pub const PeerVersion = struct {
    endpoint: [32]u8,
    version: P.Name,
    build: P.Name,
    proto_max: u16,
    /// Same document schema as ours (else placeholders may appear on one side).
    same_schema: bool,
};

/// Ephemeral presence of one peer (R6 M5, A5, A9). Not in the document, never undoable.
pub const Presence = struct {
    user_id: P.Name = .{},
    /// iroh endpoint id of the peer's device (for `Session.connInfo`).
    endpoint: [32]u8 = @splat(0),
    name: P.Name = .{},
    colour: u8 = 0,
    /// Arrangement cursor (tick) and the track it is over.
    cursor_tick: core.Tick = 0,
    cursor_track: core.Id = P.none,
    playhead: core.Tick = 0,
    playing: bool = false,
    /// Per-user view state (A9: chain vs node view etc.); opaque to collab.
    view: u8 = 0,
    sel_len: u8 = 0,
    /// Selected entities (clips, MIDI clips, notes, scenes, devices: ids are unique project-wide).
    selection: [max_selection]core.Id = @splat(P.none),
    // ---- v3 (collab polish): what the peer is looking at, for drawing and "follow peer"
    /// Which editor has the peer's focus (`Editor`).
    editor: Editor = .arrangement,
    /// Visible arrangement range in ticks, and the track at the top of the peer's arrangement.
    view_start: core.Tick = 0,
    view_end: core.Tick = 0,
    view_track: core.Id = P.none,
    /// Selected track (header) and the clip open in the peer's piano roll / clip editor.
    sel_track: core.Id = P.none,
    focus_clip: core.Id = P.none,
    /// Arrangement zoom (points per quarter note) so a follower can match it exactly.
    ppq: f32 = 0,

    pub const max_selection = 32;
    pub const Editor = enum(u8) { arrangement, session, mixer, piano, device, other };

    pub fn selected(p: *const Presence) []const core.Id {
        return p.selection[0..p.sel_len];
    }

    pub fn encode(p: *const Presence, buf: *[512]u8) []const u8 {
        var w: usize = 0;
        const put = struct {
            fn f(b: *[512]u8, at: *usize, bytes: []const u8) void {
                @memcpy(b[at.*..][0..bytes.len], bytes);
                at.* += bytes.len;
            }
        }.f;
        buf[0] = 3; // version (2 = no view fields; still decoded)
        w = 1;
        put(buf, &w, &p.endpoint);
        put(buf, &w, &[_]u8{p.user_id.len});
        put(buf, &w, p.user_id.slice());
        put(buf, &w, &[_]u8{p.name.len});
        put(buf, &w, p.name.slice());
        put(buf, &w, &[_]u8{ p.colour, @intFromBool(p.playing), p.view, p.sel_len });
        inline for (.{ p.cursor_tick, @as(i64, @bitCast(p.cursor_track)), p.playhead }) |v| {
            var b: [8]u8 = undefined;
            std.mem.writeInt(i64, &b, v, .little);
            put(buf, &w, &b);
        }
        for (p.selected()) |id| {
            var b: [8]u8 = undefined;
            std.mem.writeInt(u64, &b, id, .little);
            put(buf, &w, &b);
        }
        put(buf, &w, &[_]u8{@intFromEnum(p.editor)});
        inline for (.{ p.view_start, p.view_end, @as(i64, @bitCast(p.view_track)), @as(i64, @bitCast(p.sel_track)), @as(i64, @bitCast(p.focus_clip)) }) |v| {
            var b: [8]u8 = undefined;
            std.mem.writeInt(i64, &b, v, .little);
            put(buf, &w, &b);
        }
        var fb: [4]u8 = undefined;
        std.mem.writeInt(u32, &fb, @bitCast(p.ppq), .little);
        put(buf, &w, &fb);
        return buf[0..w];
    }

    pub fn decode(bytes: []const u8) ?Presence {
        var r: schema.Reader = .{ .b = bytes };
        return decodeR(&r) catch null;
    }

    fn decodeR(r: *schema.Reader) !Presence {
        // append-only (R32): a newer version keeps these fields first; its tail is ignored
        const ver = try r.byte();
        if (ver < 2) return error.Corrupt;
        var p: Presence = .{};
        p.endpoint = (try r.take(32))[0..32].*;
        p.user_id = P.Name.from(try r.take(try r.byte()));
        p.name = P.Name.from(try r.take(try r.byte()));
        p.colour = try r.byte();
        p.playing = try r.byte() != 0;
        p.view = try r.byte();
        p.sel_len = @min(try r.byte(), max_selection);
        p.cursor_tick = try r.int(i64);
        p.cursor_track = @bitCast(try r.int(i64));
        p.playhead = try r.int(i64);
        for (0..p.sel_len) |i| p.selection[i] = try r.int(u64);
        if (ver >= 3) {
            p.editor = std.enums.fromInt(Editor, try r.byte()) orelse .other;
            p.view_start = try r.int(i64);
            p.view_end = try r.int(i64);
            p.view_track = @bitCast(try r.int(i64));
            p.sel_track = @bitCast(try r.int(i64));
            p.focus_clip = @bitCast(try r.int(i64));
            p.ppq = @bitCast(try r.int(u32));
            if (!std.math.isFinite(p.ppq) or p.ppq < 0) p.ppq = 0;
        }
        return p;
    }
};

/// What the local user is doing, for `setPresence`.
pub const PresenceUpdate = struct {
    cursor_tick: core.Tick = 0,
    cursor_track: core.Id = P.none,
    playhead: core.Tick = 0,
    playing: bool = false,
    view: u8 = 0,
    selection: []const core.Id = &.{},
    editor: Presence.Editor = .arrangement,
    view_start: core.Tick = 0,
    view_end: core.Tick = 0,
    view_track: core.Id = P.none,
    sel_track: core.Id = P.none,
    focus_clip: core.Id = P.none,
    ppq: f32 = 0,
};

/// One chat message (stored in the document: reaches peers that were offline, saved with the
/// project, never undoable).
pub const ChatMsg = struct { id: core.Id, user_id: []const u8, name: []const u8, ts_ms: i64, text: []const u8 };
pub const Notes = struct { text: []const u8, by: []const u8, ts_ms: i64 };
/// Chat + notes, owned by `arena`.
pub const Extra = struct {
    arena: std.heap.ArenaAllocator,
    chat: []ChatMsg,
    notes: Notes,
    pub fn deinit(x: *Extra) void {
        x.arena.deinit();
    }
};

pub const max_chat_len = 4000;
pub const max_notes_len = 16_000;

/// Link to the host as a guest sees it (polish §4). A host reports `.none`.
pub const Link = struct {
    state: enum { none, up, reconnecting, offline } = .none,
    reconnects: u64 = 0,
    /// This peer's own changes no connected peer has confirmed yet (the offline queue).
    pending: u64 = 0,
};

/// A knob/fader drag in progress by another user (R6 P1). `ops` is overlay-able onto a Project.
pub const Drag = struct { user_id: []const u8, ops: []const u8 };

pub const Blob = struct { hash: [32]u8, path: P.Name, size: u64 };
/// `via_host`: a guest's view of another guest (star topology: no direct link, every byte goes
/// through the host, so the host link's path applies and the end-to-end RTT is not measured).
pub const ConnInfo = struct { path: enum { direct, relay, via_host, unknown }, rtt_ms: f64 = 0 };

pub const MediaState = enum { local, fetching, failed, missing };
/// `done` counts bytes already verified locally, so a resumed transfer starts where it stopped.
/// `retry_ms`: a failed or missing blob is fetched again in this many ms (0 = not scheduled).
pub const MediaStatus = struct { state: MediaState, done: u64 = 0, total: u64 = 0, retry_ms: u32 = 0 };

/// Media retry backoff: 1 s, 2 s, 4 s … 30 s while peers are connected.
const retry_min_ns: i64 = std.time.ns_per_s;
const retry_max_ns: i64 = 30 * std.time.ns_per_s;
const Retry = struct { at_ns: i64, wait_ns: i64 };

pub const Session = struct {
    gpa: Allocator,
    h: *ffi.Handle,
    dir: []u8,
    me: Identity,
    colour: u8,
    /// Materialized view of the document and the doc version it reflects.
    cur: P.Project = .{},
    cur_version: i64 = -1,
    /// Media hashes, plugin-state blobs and hidden duplicate automation lanes from the last rebuild.
    side: schema.Side = .{},
    /// New entity ids: (peer tag << 32) | counter, so peers never collide (core ids are u64).
    id_base: u64,
    counter: u64 = 1,
    users: std.StringHashMapUnmanaged(void) = .empty,
    auth: ?struct { project: [16]u8, secret: [32]u8 } = null,
    last_drag_ns: i64 = 0,
    presence: Presence = .{},
    presence_ns: i64 = 0,
    last_eph: i64 = 0,
    /// Joined someone else's session (a guest): peers we have no link to are reached via the host.
    joined: bool = false,
    /// Next fetch attempt per blob hash that failed or found no peer.
    retries: std.AutoHashMapUnmanaged([32]u8, Retry) = .empty,
    last_media_ns: i64 = 0,
    /// Open undo groups per user (`beginGroup` nests).
    group_depth: u32 = 0,
    /// R32: this build's document keys (to keep the ones it does not know).
    known: schema.Known,

    /// Open a session for the project in `project_dir`, loading `project_dir/project.loro` if
    /// present. Use `seed` to put an existing solo Project into a fresh document, then `share`.
    pub fn create(gpa: Allocator, project_dir: []const u8, identity: Identity) Error!*Session {
        return createWith(gpa, project_dir, identity, .{});
    }

    pub fn createWith(gpa: Allocator, project_dir: []const u8, identity: Identity, opts: Options) Error!*Session {
        const s = try open(gpa, project_dir, identity, opts);
        errdefer s.close();
        const path = try s.pathZ("project.loro");
        defer gpa.free(path);
        if (ffi.c3d_load(s.h, path) < 0) return error.Doc;
        return s;
    }

    /// Join a shared project from a `shareTicket()` string. Blocks until the host's state has
    /// arrived (or `opts.join_timeout_ms`). A wrong join secret returns `error.Rejected`.
    pub fn join(gpa: Allocator, project_dir: []const u8, identity: Identity, ticket: []const u8) Error!*Session {
        return joinWith(gpa, project_dir, identity, ticket, .{});
    }

    pub fn joinWith(gpa: Allocator, project_dir: []const u8, identity: Identity, ticket: []const u8, opts: Options) Error!*Session {
        const s = try open(gpa, project_dir, identity, opts);
        errdefer s.close();
        const t = try gpa.dupeZ(u8, ticket);
        defer gpa.free(t);
        const r = ffi.c3d_join(s.h, t, opts.join_timeout_ms);
        return switch (r) {
            0 => blk: {
                s.joined = true;
                break :blk s;
            },
            ffi.E_TICKET => error.BadTicket,
            ffi.E_REJECTED => error.Rejected,
            ffi.E_TIMEOUT => error.Timeout,
            ffi.E_PEER_OLD => error.PeerTooOld,
            ffi.E_INCOMPATIBLE => error.Incompatible,
            else => error.ConnectFailed,
        };
    }

    fn open(gpa: Allocator, project_dir: []const u8, identity: Identity, opts: Options) Error!*Session {
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        const dir = try gpa.dupe(u8, project_dir);
        errdefer gpa.free(dir);
        const user = try gpa.dupe(u8, identity.user_id);
        errdefer gpa.free(user);
        const name = try gpa.dupe(u8, identity.name);
        errdefer gpa.free(name);
        const blob_dir = try std.fmt.allocPrintSentinel(gpa, "{s}/.collab/blobs", .{project_dir}, 0);
        defer gpa.free(blob_dir);
        const key: ?[*]const u8 = if (identity.secret_key) |*k| k else null;
        const h = ffi.c3d_open(@intFromEnum(opts.network), key, blob_dir) orelse return error.OpenFailed;
        errdefer ffi.c3d_close(h);
        const tag: u64 = (ffi.c3d_peer_id(h) & 0x7fff_ffff) | 1;
        var known = try schema.Known.init(gpa);
        errdefer known.deinit();
        s.* = .{
            .known = known,
            .gpa = gpa,
            .h = h,
            .dir = dir,
            .me = .{ .user_id = user, .name = name, .secret_key = identity.secret_key },
            .colour = colourOf(user),
            .id_base = tag << 32,
        };
        s.presence.user_id = P.Name.from(user);
        s.presence.name = P.Name.from(name);
        s.presence.colour = s.colour;
        _ = ffi.c3d_endpoint_bytes(h, &s.presence.endpoint);
        const rules = try schema.rules(gpa);
        defer gpa.free(rules);
        if (ffi.c3d_set_rules(h, rules.ptr, rules.len) != 0) return error.Doc;
        var vb: [80]u8 = undefined;
        var bb: [144]u8 = undefined;
        const vz = std.fmt.bufPrintZ(&vb, "{s}", .{opts.version[0..@min(opts.version.len, 64)]}) catch unreachable;
        const bz = std.fmt.bufPrintZ(&bb, "{s}", .{opts.build[0..@min(opts.build.len, 128)]}) catch unreachable;
        _ = ffi.c3d_set_caps(h, vz, bz);
        return s;
    }

    pub fn close(s: *Session) void {
        const gpa = s.gpa;
        ffi.c3d_close(s.h);
        s.known.deinit();
        s.cur.deinit(gpa);
        s.side.deinit(gpa);
        var it = s.users.keyIterator();
        while (it.next()) |k| gpa.free(k.*);
        s.users.deinit(gpa);
        s.retries.deinit(gpa);
        gpa.free(s.dir);
        gpa.free(s.me.user_id);
        gpa.free(s.me.name);
        gpa.destroy(s);
    }

    fn pathZ(s: *Session, rel: []const u8) ![:0]u8 {
        return std.fmt.allocPrintSentinel(s.gpa, "{s}/{s}", .{ s.dir, rel }, 0);
    }

    // ------------------------------------------------------------ document

    /// Put a solo project into the (empty) document: media are hashed into the blob store,
    /// existing ids are kept. Not undoable (origin `sys:seed`).
    pub fn seed(s: *Session, p: *const P.Project) Error!void {
        var o: schema.Ops = .{ .gpa = s.gpa };
        defer o.deinit();
        try schema.projectFields(s.gpa, p, &o);
        for (p.media.items) |*m| {
            var hash: [32]u8 = undefined;
            var size: u64 = 0;
            const path = try s.pathZ(m.path.slice());
            defer s.gpa.free(path);
            var keybuf: [64]u8 = undefined;
            const key = if (ffi.c3d_blob_add(s.h, path, &hash, &size) == 0)
                std.fmt.bufPrint(&keybuf, "{x}", .{&hash}) catch unreachable
            else
                std.fmt.bufPrint(&keybuf, "id{d}", .{m.id}) catch unreachable;
            try schema.mediaOps(s.gpa, m, key, size, &o);
        }
        const empty: P.Project = .{};
        try schema.diff(s.gpa, &empty, p, &o);
        try s.commit(&o, "sys:seed");
        s.counter = @max(s.counter, 1);
    }

    /// Register media (not a Command, like `core.Project.addMedia`): hashes `project_dir/path`
    /// with BLAKE3, adds it to the blob store and the document. The id is derived from the hash so
    /// peers never collide.
    pub fn addMedia(s: *Session, path: []const u8, sample_rate: f64, channels: u8, frames: u64) Error!core.MediaId {
        const abs = try s.pathZ(path);
        defer s.gpa.free(abs);
        var hash: [32]u8 = undefined;
        var size: u64 = 0;
        if (ffi.c3d_blob_add(s.h, abs, &hash, &size) != 0) return error.Io;
        const id: core.MediaId = std.mem.readInt(u32, hash[0..4], .little) | 0x8000_0000;
        const m: P.Media = .{ .id = id, .path = P.Name.from(path), .sample_rate = sample_rate, .channels = channels, .frames = frames };
        var keybuf: [64]u8 = undefined;
        var o: schema.Ops = .{ .gpa = s.gpa };
        defer o.deinit();
        try schema.mediaOps(s.gpa, &m, std.fmt.bufPrint(&keybuf, "{x}", .{&hash}) catch unreachable, size, &o);
        try s.commit(&o, "sys:media");
        return id;
    }

    fn commit(s: *Session, o: *const schema.Ops, origin: [:0]const u8) Error!void {
        if (o.n == 0) return;
        if (ffi.c3d_apply(s.h, o.buf.items.ptr, o.buf.items.len, origin) != 0) return error.Doc;
    }

    fn originFor(s: *Session, user: []const u8, buf: []u8) Error![:0]const u8 {
        if (!s.users.contains(user)) {
            const z = try s.gpa.dupeZ(u8, user);
            defer s.gpa.free(z);
            _ = ffi.c3d_undo_user(s.h, z);
            try s.users.put(s.gpa, try s.gpa.dupe(u8, user), {});
        }
        return std.fmt.bufPrintSentinel(buf, "u:{s}\x1f", .{user}, 0) catch error.OutOfMemory;
    }

    /// Bring `cur` up to date with the document. Returns true if it was rebuilt.
    pub fn refresh(s: *Session) Error!bool {
        const v = ffi.c3d_version(s.h);
        if (v == s.cur_version) return false;
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_dump(s.h, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        var d = try schema.Dump.parse(s.gpa, ptr[0..len]);
        defer d.deinit();
        var side: schema.Side = .{ .known = &s.known };
        errdefer side.deinit(s.gpa);
        const p = try schema.materialize(s.gpa, &d, &side);
        s.cur.deinit(s.gpa);
        s.cur = p;
        s.cur.revision = @intCast(v);
        s.side.deinit(s.gpa);
        s.side = side;
        s.cur_version = v;
        return true;
    }

    /// Apply a command as `user` (an undoable step on that user's stack). Validation is exactly
    /// `core.Project.apply` on a scratch copy; on error nothing is written.
    pub fn apply(s: *Session, cmd: core.Command, user: []const u8) Error!P.Applied {
        var obuf: [80]u8 = undefined;
        return s.applyOrigin(cmd, try s.originFor(user, &obuf));
    }

    /// Apply a command that is nobody's undo step (origin `sys:<what>`, e.g. D146: a tempo
    /// taken from the Link session). Validated as `apply`.
    pub fn applySys(s: *Session, cmd: core.Command, comptime what: []const u8) Error!P.Applied {
        return s.applyOrigin(cmd, "sys:" ++ what);
    }

    fn applyOrigin(s: *Session, cmd: core.Command, origin: [:0]const u8) Error!P.Applied {
        _ = try s.refresh();
        var next = try s.cur.clone(s.gpa);
        defer next.deinit(s.gpa);
        next.next_id = s.id_base | s.counter;
        const r = try next.apply(s.gpa, cmd);
        s.counter = next.next_id - s.id_base;
        var o: schema.Ops = .{ .gpa = s.gpa };
        defer o.deinit();
        try schema.diff(s.gpa, &s.cur, &next, &o);
        // A lane hidden behind a concurrent duplicate (same parameter) would reappear once its
        // winner is removed; remove it with the winner, in the same undo step.
        for (s.side.hidden_lanes.items) |h| {
            if (s.cur.findAutoLane(h.winner) == null or next.findAutoLane(h.winner) != null) continue;
            var nb: [40]u8 = undefined;
            try o.set(std.fmt.bufPrint(&nb, "auto_lane:{d}", .{h.id}) catch unreachable, "del", .{ .boolean = true });
        }
        const v0 = ffi.c3d_version(s.h);
        try s.commit(&o, origin);
        // adopt the scratch copy when nothing else landed in between (saves a rebuild)
        const v1 = ffi.c3d_version(s.h);
        if (o.n > 0 and v1 == v0 + 1 and s.cur_version == v0) {
            std.mem.swap(P.Project, &s.cur, &next);
            s.cur.revision = @intCast(v1);
            s.cur_version = v1;
        }
        return r;
    }

    /// Rebuild `p` (allocated with the session's allocator) from the document if it changed since
    /// `p.revision`. `p.revision` becomes the document revision; `p.next_id` this peer's next id.
    /// Returns true if `p` was replaced.
    pub fn materialize(s: *Session, p: *P.Project) Error!bool {
        _ = try s.refresh();
        if (p.revision == s.cur.revision and p.revision != 0) return false;
        const c = try s.cur.clone(s.gpa);
        p.deinit(s.gpa);
        p.* = c;
        p.next_id = s.id_base | s.counter;
        return true;
    }

    /// Document revision (bumps on every local or remote change).
    pub fn revision(s: *Session) u64 {
        return @intCast(ffi.c3d_version(s.h));
    }

    /// Undo `user`'s last step, never another user's (R6 U1). Returns false if nothing to undo.
    pub fn undo(s: *Session, user: []const u8) Error!bool {
        return s.undoRedo(user, false);
    }

    pub fn redo(s: *Session, user: []const u8) Error!bool {
        return s.undoRedo(user, true);
    }

    fn undoRedo(s: *Session, user: []const u8, is_redo: bool) Error!bool {
        var obuf: [80]u8 = undefined;
        _ = try s.originFor(user, &obuf);
        const z = try s.gpa.dupeZ(u8, user);
        defer s.gpa.free(z);
        const r = if (is_redo) ffi.c3d_redo(s.h, z) else ffi.c3d_undo(s.h, z);
        if (r < 0) return error.Doc;
        return r == 1;
    }

    pub fn canUndo(s: *Session, user: []const u8) bool {
        const z = s.gpa.dupeZ(u8, user) catch return false;
        defer s.gpa.free(z);
        return ffi.c3d_undo_state(s.h, z) & 1 != 0;
    }

    pub fn canRedo(s: *Session, user: []const u8) bool {
        const z = s.gpa.dupeZ(u8, user) catch return false;
        defer s.gpa.free(z);
        return ffi.c3d_undo_state(s.h, z) & 2 != 0;
    }

    /// Save the document with full history to `project_dir/project.loro` (R6 M8).
    pub fn save(s: *Session) Error!void {
        const path = try s.pathZ("project.loro");
        defer s.gpa.free(path);
        if (ffi.c3d_save(s.h, path) < 0) return error.Io;
    }

    /// All updates as bytes (offline sync, tests). Free with `gpa`.
    pub fn exportUpdates(s: *Session) Error![]u8 {
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_export(s.h, 1, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        return s.gpa.dupe(u8, ptr[0..len]);
    }

    pub fn importUpdates(s: *Session, bytes: []const u8) Error!void {
        if (ffi.c3d_import(s.h, bytes.ptr, bytes.len) != 0) return error.Doc;
    }

    // ------------------------------------------------------------ knob drags (R6 P1–P3)

    /// A knob/fader is being dragged: validated like `apply`, streamed to peers as ephemeral state
    /// (≤ 60 Hz), never in history. The caller's engine applies the value locally itself.
    pub fn drag(s: *Session, cmd: core.Command, user: []const u8) Error!void {
        const now = ffi.c3d_now_ns();
        if (now - s.last_drag_ns < 16_000_000) return;
        s.last_drag_ns = now;
        _ = try s.refresh();
        var next = try s.cur.clone(s.gpa);
        defer next.deinit(s.gpa);
        _ = try next.apply(s.gpa, cmd);
        var o: schema.Ops = .{ .gpa = s.gpa };
        defer o.deinit();
        try schema.diff(s.gpa, &s.cur, &next, &o);
        const key = try std.fmt.allocPrintSentinel(s.gpa, "drag/{s}", .{user}, 0);
        defer s.gpa.free(key);
        _ = ffi.c3d_eph_set(s.h, key, o.buf.items.ptr, o.buf.items.len);
    }

    /// Release: exactly one committed LWW write with the final value (P2), drag key removed.
    pub fn release(s: *Session, cmd: core.Command, user: []const u8) Error!P.Applied {
        const key = try std.fmt.allocPrintSentinel(s.gpa, "drag/{s}", .{user}, 0);
        defer s.gpa.free(key);
        _ = ffi.c3d_eph_set(s.h, key, null, 0);
        s.last_drag_ns = 0;
        return s.apply(cmd, user);
    }

    /// Other users' drags in progress. Free with `freeDrags`.
    pub fn drags(s: *Session, gpa: Allocator) Error![]Drag {
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_eph_dump(s.h, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        var out: std.ArrayList(Drag) = .empty;
        errdefer freeDrags(gpa, out.items);
        var r: schema.Reader = .{ .b = ptr[0..len] };
        const n = try r.int(u32);
        for (0..n) |_| {
            const k = try r.str();
            const v = try r.str();
            if (!std.mem.startsWith(u8, k, "drag/")) continue;
            const u = k["drag/".len..];
            if (std.mem.eql(u8, u, s.me.user_id) or s.users.contains(u)) continue;
            const ud = try gpa.dupe(u8, u);
            errdefer gpa.free(ud);
            try out.append(gpa, .{ .user_id = ud, .ops = try gpa.dupe(u8, v) });
        }
        return out.toOwnedSlice(gpa);
    }

    pub fn freeDrags(gpa: Allocator, ds: []Drag) void {
        for (ds) |d| {
            gpa.free(d.user_id);
            gpa.free(d.ops);
        }
        gpa.free(ds);
    }

    /// Overlay other users' live drags onto `p` so everyone hears them (P1). Call after
    /// `materialize`; the next `materialize` drops the overlay.
    pub fn overlayDrags(s: *Session, p: *P.Project) Error!void {
        const ds = try s.drags(s.gpa);
        defer freeDrags(s.gpa, ds);
        for (ds) |d| try schema.overlay(s.gpa, p, d.ops);
    }

    // ------------------------------------------------------------ presence (A5, R6 M5)

    /// Publish the local user's cursor, selection and playhead. Throttled to 30 Hz; also call it
    /// (or `poll`) at least every 10 s so peers do not time out (30 s).
    pub fn setPresence(s: *Session, u: PresenceUpdate) void {
        s.presence.cursor_tick = u.cursor_tick;
        s.presence.cursor_track = u.cursor_track;
        s.presence.playhead = u.playhead;
        s.presence.playing = u.playing;
        s.presence.view = u.view;
        s.presence.editor = u.editor;
        s.presence.view_start = u.view_start;
        s.presence.view_end = u.view_end;
        s.presence.view_track = u.view_track;
        s.presence.sel_track = u.sel_track;
        s.presence.focus_clip = u.focus_clip;
        s.presence.ppq = u.ppq;
        const n = @min(u.selection.len, Presence.max_selection);
        @memcpy(s.presence.selection[0..n], u.selection[0..n]);
        s.presence.sel_len = @intCast(n);
        const now = ffi.c3d_now_ns();
        if (now - s.presence_ns < 33_000_000) return;
        s.publishPresence(now);
    }

    /// Publish the current presence now, bypassing the 30 Hz throttle.
    pub fn flushPresence(s: *Session) void {
        s.publishPresence(ffi.c3d_now_ns());
    }

    fn publishPresence(s: *Session, now: i64) void {
        s.presence_ns = now;
        var buf: [512]u8 = undefined;
        var kb: [80]u8 = undefined;
        const key = std.fmt.bufPrintSentinel(&kb, "presence/{s}", .{s.me.user_id}, 0) catch return;
        const b = s.presence.encode(&buf);
        _ = ffi.c3d_eph_set(s.h, key, b.ptr, b.len);
    }

    /// All peers' presence (self included), sorted by user id, with colour collisions bumped to
    /// the next free colour in that order (same result on every peer). Caller frees.
    pub fn peers(s: *Session, gpa: Allocator) Error![]Presence {
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_eph_dump(s.h, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        var out: std.ArrayList(Presence) = .empty;
        errdefer out.deinit(gpa);
        var r: schema.Reader = .{ .b = ptr[0..len] };
        const n = try r.int(u32);
        for (0..n) |_| {
            const k = try r.str();
            const v = try r.str();
            if (!std.mem.startsWith(u8, k, "presence/")) continue;
            if (Presence.decode(v)) |p| try out.append(gpa, p);
        }
        var used: [presence_colours]bool = @splat(false);
        for (out.items) |*p| {
            var c = colourOf(p.user_id.slice());
            var tries: u8 = 0;
            while (used[c] and tries < presence_colours) : (tries += 1) c = (c + 1) % presence_colours;
            used[c] = true;
            p.colour = c;
        }
        return out.toOwnedSlice(gpa);
    }

    /// Per-frame housekeeping: keeps presence alive, starts fetches for missing media.
    /// Returns true when the document or presence changed since the last call.
    pub fn poll(s: *Session) Error!bool {
        const now = ffi.c3d_now_ns();
        if (now - s.presence_ns > 10 * std.time.ns_per_s) s.publishPresence(now);
        const changed = try s.refresh();
        // also retry on a timer: a peer that had the media may only now be (re)connected
        if (changed or now - s.last_media_ns > 250 * std.time.ns_per_ms) {
            s.last_media_ns = now;
            s.syncMedia();
        }
        const ev = ffi.c3d_eph_version(s.h);
        defer s.last_eph = ev;
        return changed or ev != s.last_eph;
    }

    // ------------------------------------------------------------ sharing (R6 T2)

    /// Host: create (once) the project key + join secret and return the share ticket
    /// `3daw1.<iroh ticket>.<project key>.<join secret>`. Caller frees.
    pub fn shareTicket(s: *Session, gpa: Allocator) Error![]u8 {
        if (s.auth == null) {
            var a: @TypeOf(s.auth.?) = undefined;
            ffi.c3d_random(&a.project, 16);
            ffi.c3d_random(&a.secret, 32);
            s.auth = a;
            _ = ffi.c3d_set_auth(s.h, &a.project, &a.secret);
        }
        const n = ffi.c3d_share_ticket(s.h, null, 0);
        if (n < 0) return error.NotShared;
        const buf = try gpa.alloc(u8, @intCast(n + 1));
        defer gpa.free(buf);
        _ = ffi.c3d_share_ticket(s.h, buf.ptr, buf.len);
        return gpa.dupe(u8, buf[0..@intCast(n)]);
    }

    /// Revoke old links: new secret for future joins (connected peers stay).
    pub fn rotateSecret(s: *Session) void {
        if (s.auth) |*a| {
            ffi.c3d_random(&a.secret, 32);
            _ = ffi.c3d_set_auth(s.h, &a.project, &a.secret);
        }
    }

    pub fn peerCount(s: *Session) usize {
        return @intCast(@max(ffi.c3d_peer_count(s.h), 0));
    }

    pub fn secretKey(s: *Session) ?[32]u8 {
        var k: [32]u8 = undefined;
        return if (ffi.c3d_secret_key(s.h, &k) == 0) k else null;
    }

    // ------------------------------------------------------------ media (R6 M6, S1–S2)

    fn mediaInfo(s: *Session, id: core.MediaId) ?schema.MediaInfo {
        for (s.side.media.items) |m| if (m.id == id) return m;
        return null;
    }

    /// Start background fetches for every referenced media blob this peer lacks; the file is
    /// written to `project_dir/<media path>` when verified.
    pub fn syncMedia(s: *Session) void {
        for (s.cur.media.items) |m| {
            const info = s.mediaInfo(m.id) orelse continue;
            const h = info.hash orelse continue;
            if (!s.fetchDue(&h)) continue;
            const dest = s.pathZ(m.path.slice()) catch continue;
            defer s.gpa.free(dest);
            _ = ffi.c3d_blob_fetch(s.h, &h, info.size, dest);
        }
        // plugin state blobs referenced by `plugin.state_path` = "plugins/<key hex>.bin"
        for (s.cur.tracks.items) |t| for (t.devices.items) |d| {
            if (d.kind != .plugin) continue;
            const info = s.blobInfo(d.plugin.state_path.slice()) orelse continue;
            if (!s.fetchDue(&info.hash)) continue;
            const dest = s.pathZ(d.plugin.state_path.slice()) catch continue;
            defer s.gpa.free(dest);
            _ = ffi.c3d_blob_fetch(s.h, &info.hash, info.size, dest);
        };
    }

    /// Should a fetch of `h` start now? False when we have it, it is running, or a retry after a
    /// failure is not due yet. A failure (no peer, link dropped mid-transfer) schedules the next
    /// try with backoff; the transfer resumes from the bytes already verified (iroh-blobs asks
    /// only for the missing ranges).
    fn fetchDue(s: *Session, h: *const [32]u8) bool {
        if (ffi.c3d_blob_has(s.h, h) == 1) {
            _ = s.retries.remove(h.*);
            return false;
        }
        var st: [2]u64 = .{ 0, 0 };
        const state = ffi.c3d_blob_status(s.h, h, &st);
        if (state == 1 or state == 2) return false;
        const now = ffi.c3d_now_ns();
        const gop = s.retries.getOrPut(s.gpa, h.*) catch return false;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .at_ns = now, .wait_ns = retry_min_ns };
            return s.peerCount() > 0 or state == 0;
        }
        if (state == 0 and gop.value_ptr.at_ns == now) return true;
        if (now < gop.value_ptr.at_ns) return false;
        if (s.peerCount() == 0) return false; // nobody to fetch from; try once a link is up
        gop.value_ptr.at_ns = now + gop.value_ptr.wait_ns;
        gop.value_ptr.wait_ns = @min(gop.value_ptr.wait_ns * 2, retry_max_ns);
        return true;
    }

    fn retryIn(s: *Session, h: *const [32]u8) u32 {
        const r = s.retries.get(h.*) orelse return 0;
        const d = r.at_ns - ffi.c3d_now_ns();
        return if (d <= 0) 0 else @intCast(@min(@divTrunc(d, std.time.ns_per_ms), std.math.maxInt(u32)));
    }

    /// Bytes of `hash` already stored locally (a partial transfer resumes from here).
    pub fn blobLocalBytes(s: *Session, h: *const [32]u8) u64 {
        var o: [2]u64 = .{ 0, 0 };
        return if (ffi.c3d_blob_local(s.h, h, &o) == 0) o[0] else 0;
    }

    /// Store `bytes` (a plugin's saved state, R5) as a content-addressed blob: written to
    /// `project_dir/plugins/<hash prefix>.bin`, added to the blob store, registered in the document
    /// (not undoable). Use the returned path in `set_plugin_state`; peers fetch it by hash.
    pub fn addBlob(s: *Session, bytes: []const u8) Error!Blob {
        var hash: [32]u8 = undefined;
        ffi.c3d_blake3(bytes.ptr, bytes.len, &hash);
        var pb: [48]u8 = undefined;
        const rel = std.fmt.bufPrint(&pb, "plugins/{x}.bin", .{hash[0..16]}) catch unreachable;
        const abs = try s.pathZ(rel);
        defer s.gpa.free(abs);
        if (ffi.c3d_write_file(abs, bytes.ptr, bytes.len) != 0) return error.Io;
        var h2: [32]u8 = undefined;
        var size: u64 = 0;
        if (ffi.c3d_blob_add(s.h, abs, &h2, &size) != 0 or !std.mem.eql(u8, &hash, &h2)) return error.Io;
        var o: schema.Ops = .{ .gpa = s.gpa };
        defer o.deinit();
        try schema.blobOps(s.gpa, &hash, size, &o);
        try s.commit(&o, "sys:blob");
        return .{ .hash = hash, .path = P.Name.from(rel), .size = size };
    }

    fn blobInfo(s: *Session, path: []const u8) ?schema.BlobInfo {
        if (!std.mem.startsWith(u8, path, "plugins/") or !std.mem.endsWith(u8, path, ".bin")) return null;
        const hex = path["plugins/".len .. path.len - ".bin".len];
        var key: [16]u8 = undefined;
        if (hex.len != 32) return null;
        _ = std.fmt.hexToBytes(&key, hex) catch return null;
        for (s.side.blobs.items) |b| if (std.mem.eql(u8, &b.key, &key)) return b;
        return null;
    }

    /// Sync state of a blob path from `addBlob` (e.g. a device's `plugin.state_path`).
    pub fn blobStatus(s: *Session, path: []const u8) MediaStatus {
        const info = s.blobInfo(path) orelse return .{ .state = .missing };
        var st: [2]u64 = .{ 0, 0 };
        return switch (ffi.c3d_blob_status(s.h, &info.hash, &st)) {
            1 => .{ .state = .fetching, .done = st[0], .total = st[1] },
            2 => .{ .state = .local, .done = st[1], .total = st[1] },
            -1 => .{ .state = .failed, .done = st[0], .total = st[1] },
            else => if (ffi.c3d_blob_has(s.h, &info.hash) == 1) .{ .state = .local, .done = info.size, .total = info.size } else .{ .state = .missing, .total = info.size },
        };
    }

    /// How we reach a peer (its `Presence.endpoint`): direct or via relay, and the selected path's
    /// round-trip time from iroh's path stats. A guest sees the other guests as `.via_host` (star
    /// topology: guests reach each other through the host); `.unknown` otherwise.
    pub fn connInfo(s: *Session, peer: [32]u8) ConnInfo {
        var rtt: f64 = 0;
        return switch (ffi.c3d_conn_info(s.h, &peer, &rtt)) {
            1 => .{ .path = .direct, .rtt_ms = rtt },
            2 => .{ .path = .relay, .rtt_ms = rtt },
            // a guest with a live host link reaches the other guests through it
            else => if (s.joined and s.peerCount() > 0 and !std.mem.allEqual(u8, &peer, 0)) .{ .path = .via_host } else .{ .path = .unknown },
        };
    }

    /// Remote updates rejected by validation so far (bad values, unknown keys, dangling ids).
    pub fn rejectedCount(s: *Session) u64 {
        return @intCast(@max(ffi.c3d_rejected(s.h, null, 0), 0));
    }

    pub fn mediaStatus(s: *Session, id: core.MediaId) MediaStatus {
        const info = s.mediaInfo(id) orelse return .{ .state = .missing };
        const h = info.hash orelse return .{ .state = .missing };
        var st: [2]u64 = .{ 0, 0 };
        return switch (ffi.c3d_blob_status(s.h, &h, &st)) {
            1 => .{ .state = .fetching, .done = st[0], .total = st[1] },
            2 => .{ .state = .local, .done = st[1], .total = st[1] },
            -1 => .{ .state = .failed, .done = s.blobLocalBytes(&h), .total = st[1], .retry_ms = s.retryIn(&h) },
            else => if (ffi.c3d_blob_has(s.h, &h) == 1) .{ .state = .local, .done = info.size, .total = info.size } else .{ .state = .missing, .done = s.blobLocalBytes(&h), .total = info.size, .retry_ms = s.retryIn(&h) },
        };
    }

    // ------------------------------------------------------------ collab polish

    /// Start one undo step for `user` that spans several `apply` calls (a multi-object edit,
    /// R6 U2). Nests; the step closes at the matching `endGroup`.
    pub fn beginGroup(s: *Session, user: []const u8) Error!void {
        var obuf: [80]u8 = undefined;
        _ = try s.originFor(user, &obuf);
        s.group_depth += 1;
        if (s.group_depth > 1) return;
        const z = try s.gpa.dupeZ(u8, user);
        defer s.gpa.free(z);
        if (ffi.c3d_undo_group(s.h, z, 1) != 0) return error.Doc;
    }

    pub fn endGroup(s: *Session, user: []const u8) void {
        if (s.group_depth == 0) return;
        s.group_depth -= 1;
        if (s.group_depth > 0) return;
        const z = s.gpa.dupeZ(u8, user) catch return;
        defer s.gpa.free(z);
        _ = ffi.c3d_undo_group(s.h, z, 0);
    }

    /// Work offline (close links, stop dialling) or reconnect. Edits keep going into the
    /// document and sync on reconnect.
    pub fn setOffline(s: *Session, on: bool) void {
        _ = ffi.c3d_set_offline(s.h, @intFromBool(on));
    }

    pub fn link(s: *Session) Link {
        var rc: u64 = 0;
        const st = ffi.c3d_link_state(s.h, &rc);
        return .{
            .state = switch (st) {
                ffi.LINK_UP => .up,
                ffi.LINK_RECONNECTING => .reconnecting,
                ffi.LINK_OFFLINE => .offline,
                else => .none,
            },
            .reconnects = rc,
            .pending = @intCast(@max(ffi.c3d_pending_ops(s.h), 0)),
        };
    }

    /// Post a chat message as the local user (stored in the document, not undoable).
    // ------------------------------------------------------------ versions (R32)

    /// Peers refused for their version (oldest first). Caller frees.
    pub fn refusals(s: *Session, gpa: Allocator) Error![]Refusal {
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_refusals(s.h, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        var r: schema.Reader = .{ .b = ptr[0..len] };
        const n = try r.int(u32);
        const out = try gpa.alloc(Refusal, n);
        errdefer gpa.free(out);
        for (out) |*x| {
            x.endpoint = (try r.take(32))[0..32].*;
            const k = try r.byte();
            x.why = switch (k) {
                ffi.R_PRE_HANDSHAKE => .pre_handshake,
                ffi.R_PEER_OLDER => .peer_older,
                else => .peer_newer,
            };
            x.version = P.Name.from(try r.str());
            x.at_ms = try r.int(i64);
        }
        return out;
    }

    /// Versions of the peers we are linked to directly. Caller frees.
    pub fn peerVersions(s: *Session, gpa: Allocator) Error![]PeerVersion {
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_peer_caps(s.h, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        var r: schema.Reader = .{ .b = ptr[0..len] };
        const n = try r.int(u32);
        const out = try gpa.alloc(PeerVersion, n);
        errdefer gpa.free(out);
        for (out) |*x| {
            x.endpoint = (try r.take(32))[0..32].*;
            _ = try r.int(u16);
            x.proto_max = try r.int(u16);
            _ = try r.int(u16);
            x.same_schema = try r.byte() != 0;
            x.version = P.Name.from(try r.str());
            x.build = P.Name.from(try r.str());
            const nc = try r.int(u32);
            for (0..nc) |_| _ = try r.str();
        }
        return out;
    }

    /// Write our schema declaration into the document now (done automatically when a link opens;
    /// in-process tests that sync with `exportUpdates` call it).
    pub fn declareSchema(s: *Session) void {
        _ = ffi.c3d_declare(s.h);
    }

    /// 32-byte id of this build's document schema.
    pub fn schemaId(s: *Session) [32]u8 {
        var out: [32]u8 = undefined;
        _ = ffi.c3d_schema_id(s.h, &out);
        return out;
    }

    /// Tests: widen this session's own rules with a declaration blob (`schema.FutureRules`),
    /// simulating a newer build's schema.
    pub fn extendRules(s: *Session, blob: []const u8) Error!void {
        if (ffi.c3d_extend_rules(s.h, blob.ptr, blob.len) != 0) return error.Doc;
    }

    /// Tests: apply raw document ops (`schema.Ops`) as a newer build would write them.
    pub fn applyRaw(s: *Session, o: *const schema.Ops) Error!void {
        try s.commit(o, "sys:raw");
    }

    /// One raw document value, known to this build or not. Caller frees `.str` / `.bytes` with
    /// `freeRaw`. Null: no such key.
    pub fn rawGet(s: *Session, gpa: Allocator, map: []const u8, key: []const u8) Error!?schema.Value {
        const mz = try gpa.dupeZ(u8, map);
        defer gpa.free(mz);
        const kz = try gpa.dupeZ(u8, key);
        defer gpa.free(kz);
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        const n = ffi.c3d_raw_get(s.h, mz, kz, &ptr, &len);
        if (n < 0) return error.Doc;
        if (n == 0) return null;
        defer ffi.c3d_free(ptr, len);
        var r: schema.Reader = .{ .b = ptr[0..len] };
        return switch (try r.value()) {
            .str => |x| .{ .str = try gpa.dupe(u8, x) },
            .bytes => |x| .{ .bytes = try gpa.dupe(u8, x) },
            else => |v| v,
        };
    }

    pub fn freeRaw(gpa: Allocator, v: ?schema.Value) void {
        const x = v orelse return;
        switch (x) {
            .str => |b| gpa.free(b),
            .bytes => |b| gpa.free(b),
            else => {},
        }
    }

    /// Ids in a movable list (raw, whatever this build knows). Caller frees with `freeList`.
    pub fn rawList(s: *Session, gpa: Allocator, name: []const u8) Error![][]u8 {
        const nz = try gpa.dupeZ(u8, name);
        defer gpa.free(nz);
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_raw_list(s.h, nz, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        var r: schema.Reader = .{ .b = ptr[0..len] };
        const n = try r.int(u32);
        const out = try gpa.alloc([]u8, n);
        var done: usize = 0;
        errdefer {
            for (out[0..done]) |x| gpa.free(x);
            gpa.free(out);
        }
        for (out) |*x| {
            x.* = try gpa.dupe(u8, try r.str());
            done += 1;
        }
        return out;
    }

    pub fn freeList(gpa: Allocator, l: [][]u8) void {
        for (l) |x| gpa.free(x);
        gpa.free(l);
    }

    pub fn postChat(s: *Session, text: []const u8) Error!core.Id {
        const t = std.mem.trim(u8, text, " \t\r\n");
        if (t.len == 0) return error.BadValue;
        const clipped = t[0..utf8Prefix(t, max_chat_len)];
        const id = s.id_base | s.counter;
        s.counter += 1;
        var nb: [40]u8 = undefined;
        const name = std.fmt.bufPrint(&nb, "chat:{d}", .{id}) catch unreachable;
        var ib: [24]u8 = undefined;
        var o: schema.Ops = .{ .gpa = s.gpa };
        defer o.deinit();
        try o.set(name, "user", .{ .str = s.me.user_id[0..@min(s.me.user_id.len, 64)] });
        try o.set(name, "name", .{ .str = s.me.name[0..utf8Prefix(s.me.name, 64)] });
        try o.set(name, "ts", .{ .int = @divTrunc(ffi.c3d_now_ns(), std.time.ns_per_ms) });
        try o.set(name, "text", .{ .str = clipped });
        try o.set("idx:chat", std.fmt.bufPrint(&ib, "{d}", .{id}) catch unreachable, .{ .boolean = true });
        try s.commit(&o, "sys:chat");
        return id;
    }

    /// Replace the shared project notes (last writer wins as a whole; not undoable).
    pub fn setNotes(s: *Session, text: []const u8) Error!void {
        var o: schema.Ops = .{ .gpa = s.gpa };
        defer o.deinit();
        try o.set("notes", "text", .{ .str = text[0..utf8Prefix(text, max_notes_len)] });
        try o.set("notes", "by", .{ .str = s.me.name[0..utf8Prefix(s.me.name, 64)] });
        try o.set("notes", "ts", .{ .int = @divTrunc(ffi.c3d_now_ns(), std.time.ns_per_ms) });
        try s.commit(&o, "sys:notes");
    }

    /// Chat (oldest first, by time then id) and notes. Free with `Extra.deinit`.
    pub fn extra(s: *Session, gpa: Allocator) Error!Extra {
        var ptr: [*]u8 = undefined;
        var len: usize = 0;
        if (ffi.c3d_dump_extra(s.h, &ptr, &len) < 0) return error.Doc;
        defer ffi.c3d_free(ptr, len);
        var x: Extra = .{ .arena = .init(gpa), .chat = &.{}, .notes = .{ .text = "", .by = "", .ts_ms = 0 } };
        errdefer x.deinit();
        const a = x.arena.allocator();
        var msgs: std.ArrayList(ChatMsg) = .empty;
        var r: schema.Reader = .{ .b = ptr[0..len] };
        while (!r.done()) {
            if (try r.byte() != 'M') return error.Corrupt;
            const name = try r.str();
            const n = try r.int(u32);
            var m: ChatMsg = .{ .id = 0, .user_id = "", .name = "", .ts_ms = 0, .text = "" };
            var nt: Notes = .{ .text = "", .by = "", .ts_ms = 0 };
            var del = false;
            for (0..n) |_| {
                const k = try r.str();
                const v = try r.value();
                const sv: []const u8 = if (v == .str) try a.dupe(u8, v.str) else "";
                const iv: i64 = if (v == .int) v.int else 0;
                if (std.mem.eql(u8, k, "del")) del = v == .boolean and v.boolean;
                if (std.mem.eql(u8, k, "user")) m.user_id = sv;
                if (std.mem.eql(u8, k, "name")) m.name = sv;
                if (std.mem.eql(u8, k, "text")) {
                    m.text = sv;
                    nt.text = sv;
                }
                if (std.mem.eql(u8, k, "ts")) {
                    m.ts_ms = iv;
                    nt.ts_ms = iv;
                }
                if (std.mem.eql(u8, k, "by")) nt.by = sv;
            }
            if (std.mem.eql(u8, name, "notes")) {
                x.notes = nt;
            } else if (std.mem.startsWith(u8, name, "chat:")) {
                m.id = std.fmt.parseInt(u64, name["chat:".len..], 10) catch continue;
                if (!del and m.text.len > 0) try msgs.append(a, m);
            }
        }
        std.mem.sort(ChatMsg, msgs.items, {}, struct {
            fn lt(_: void, p: ChatMsg, q: ChatMsg) bool {
                return if (p.ts_ms != q.ts_ms) p.ts_ms < q.ts_ms else p.id < q.id;
            }
        }.lt);
        x.chat = msgs.items;
        return x;
    }
};

/// Clips in session slot (track index, scene id). Core keeps one clip per slot, but two peers
/// filling the same empty slot at once leave two: `core.session.slotClip` (the first in the
/// track's lists) plays, the other waits hidden until moved. The UI marks such slots (polish §3).
pub fn slotOccupants(p: *const P.Project, ti: usize, scene: core.Id) usize {
    if (ti >= p.tracks.items.len or scene == P.none) return 0;
    const t = &p.tracks.items[ti];
    var n: usize = 0;
    for (t.clips.items) |c| n += @intFromBool(c.lane == scene);
    for (t.midi_clips.items) |c| n += @intFromBool(c.lane == scene);
    return n;
}

/// Test helpers (random commands, temp dirs, canonical compare) shared with tools/peer.zig.
pub const testkit = @import("tests.zig");
/// R32: a simulated newer build (tests, tools/compat_peer.zig).
pub const compat_kit = @import("compat_kit.zig");

test {
    _ = schema;
    _ = testkit;
    _ = @import("tests_polish.zig");
    _ = @import("tests_compat.zig");
}
