//! Freesound source (https://freesound.org/apiv2/). Token auth (`Authorization: Token <key>`) is
//! enough for search and previews; original downloads need OAuth2 (`Bearer`). 3DAW ships no key
//! and no secret (A12): the user logs in with OAuth2 authorization code + PKCE (S256) as a public
//! client whose id comes from env `FREESOUND_CLIENT_ID`; for development `FREESOUND_TOKEN` holds
//! a personal API key. Limits: 60 req/min, 2000/day; downloads 30/min, 500/day.
const std = @import("std");
const Io = std.Io;
const source = @import("source.zig");
const licence = @import("licence.zig");
const remote = @import("remote.zig");
const net = @import("net.zig");

pub const api_base = "https://freesound.org/apiv2/";
pub const search_url = api_base ++ "search/";
pub const authorize_url = api_base ++ "oauth2/authorize/";
pub const token_url = api_base ++ "oauth2/access_token/";
pub const fields = "id,name,username,url,license,duration,previews,download,bpm,type";
/// Default loopback redirect (register exactly this as the app's callback URL on Freesound).
pub const default_redirect_port: u16 = 53682;
pub const redirect_path = "/freesound/callback";

pub const Auth = union(enum) {
    /// Personal API key: search + previews.
    api_key: []const u8,
    /// OAuth2 access token: also originals.
    bearer: []const u8,

    /// "FREESOUND_TOKEN" value: "Bearer xyz" → bearer, anything else → API key.
    pub fn fromEnvValue(v: []const u8) Auth {
        const p = "Bearer ";
        if (std.mem.startsWith(u8, v, p)) return .{ .bearer = v[p.len..] };
        return .{ .api_key = v };
    }

    pub fn header(a: Auth, buf: []u8) ![]const u8 {
        return switch (a) {
            .api_key => |k| std.fmt.bufPrint(buf, "Token {s}", .{k}),
            .bearer => |t| std.fmt.bufPrint(buf, "Bearer {s}", .{t}),
        };
    }
};

pub const Freesound = struct {
    remote: remote.Remote,
    auth: Auth,

    pub fn asSource(f: *Freesound) source.Source {
        return source.Source.from(Freesound, f, .freesound);
    }

    pub fn searchUrl(gpa: std.mem.Allocator, query: []const u8, f: source.Filters) ![]u8 {
        var q = try net.Query.init(gpa, search_url);
        errdefer q.deinit();
        try q.add("query", query);
        try q.add("fields", fields);
        try q.addInt("page", @max(f.page, 1));
        try q.addInt("page_size", @min(@max(f.page_size, 1), 150));
        var filt: std.ArrayList(u8) = .empty;
        defer filt.deinit(gpa);
        switch (f.licence) {
            .any => {},
            .commercial => try filt.appendSlice(gpa, "license:(\"Attribution\" OR \"Creative Commons 0\")"),
            .cc0 => try filt.appendSlice(gpa, "license:\"Creative Commons 0\""),
        }
        if (f.min_duration != null or f.max_duration != null) {
            if (filt.items.len != 0) try filt.append(gpa, ' ');
            var b: [96]u8 = undefined;
            const lo = if (f.min_duration) |m| std.fmt.bufPrint(b[0..40], "{d}", .{m}) catch unreachable else "*";
            const hi = if (f.max_duration) |m| std.fmt.bufPrint(b[40..80], "{d}", .{m}) catch unreachable else "*";
            try filt.print(gpa, "duration:[{s} TO {s}]", .{ lo, hi });
        }
        if (filt.items.len != 0) try q.add("filter", filt.items);
        return q.finish();
    }

    pub fn search(f: *Freesound, arena: std.mem.Allocator, query: []const u8, filters: source.Filters) ![]source.Result {
        const url = try searchUrl(arena, query, filters);
        var hb: [512]u8 = undefined;
        const body = try f.remote.getJson(arena, url, try f.auth.header(&hb));
        return parse(arena, body, filters);
    }

    pub fn preview(f: *Freesound, gpa: std.mem.Allocator, r: *const source.Result) !source.PreviewAudio {
        // Preview CDN URLs need no auth.
        return f.remote.preview(gpa, r, r.preview_url, null);
    }

    /// Original file with OAuth (`bearer`), otherwise the HQ MP3 preview.
    pub fn download(f: *Freesound, gpa: std.mem.Allocator, r: *const source.Result, dest: Io.Dir) !source.LocalFile {
        var hb: [512]u8 = undefined;
        switch (f.auth) {
            .bearer => if (r.original_url.len != 0)
                return f.remote.download(gpa, r, r.original_url, try f.auth.header(&hb), .original, dest),
            .api_key => {},
        }
        return f.remote.download(gpa, r, r.preview_url, null, .preview, dest);
    }
};

/// Parse a Freesound `/apiv2/search/` response (requested with `fields`).
pub fn parse(arena: std.mem.Allocator, body: []const u8, f: source.Filters) ![]source.Result {
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{});
    const results = remote.field(v, "results") orelse return error.BadResponse;
    if (results != .array) return error.BadResponse;
    var out: std.ArrayList(source.Result) = .empty;
    for (results.array.items) |r| {
        const lic = remote.str(r, "license");
        const terms = if (std.mem.indexOf(u8, lic, "creativecommons.org") != null) licence.normalise("", "", lic) else licence.normalise(lic, "", "");
        const user = if (remote.str(r, "username").len == 0) "unknown" else remote.str(r, "username");
        const title = if (remote.str(r, "name").len == 0) "untitled" else remote.str(r, "name");
        const landing = remote.str(r, "url");
        var prev: []const u8 = "";
        if (remote.field(r, "previews")) |p| {
            prev = remote.str(p, "preview-hq-mp3");
            if (prev.len == 0) prev = remote.str(p, "preview-lq-mp3");
            if (prev.len == 0) prev = remote.str(p, "preview-hq-ogg");
        }
        var res: source.Result = .{
            .kind = .freesound,
            .id = try remote.idText(arena, r, "id"),
            .title = title,
            .author = user,
            .author_url = try std.fmt.allocPrint(arena, "https://freesound.org/people/{s}/", .{user}),
            .landing_url = landing,
            .preview_url = prev,
            .original_url = remote.str(r, "download"),
            .duration_s = remote.num(r, "duration"),
            .terms = terms,
            .upstream = "freesound",
            .bpm = remote.num(r, "bpm"),
        };
        res.attribution = try licence.attributionLine(arena, title, user, landing, "freesound", "freesound", terms);
        if (res.id.len == 0 or !f.accepts(&res)) continue;
        try out.append(arena, res);
    }
    return out.toOwnedSlice(arena);
}

// ---------------------------------------------------------------- OAuth2 + PKCE (public client)

pub const Pkce = struct {
    /// 43 chars of base64url(32 random bytes) — RFC 7636 code_verifier.
    verifier: [43]u8,
    /// base64url(SHA-256(verifier)), no padding.
    challenge: [43]u8,
    /// CSRF state, base64url(16 random bytes).
    state: [22]u8,

    pub fn generate(io: Io) !Pkce {
        var raw: [32]u8 = undefined;
        try io.randomSecure(&raw);
        var st: [16]u8 = undefined;
        try io.randomSecure(&st);
        var p: Pkce = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&p.verifier, &raw);
        _ = std.base64.url_safe_no_pad.Encoder.encode(&p.state, &st);
        p.challenge = challengeFor(&p.verifier);
        return p;
    }

    pub fn challengeFor(verifier: []const u8) [43]u8 {
        var d: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(verifier, &d, .{});
        var out: [43]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&out, &d);
        return out;
    }
};

pub fn redirectUri(buf: []u8, port: u16) ![]const u8 {
    return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}" ++ redirect_path, .{port});
}

/// URL to open in the user's browser.
pub fn authorizeUrl(gpa: std.mem.Allocator, client_id: []const u8, redirect_uri: []const u8, p: *const Pkce) ![]u8 {
    var q = try net.Query.init(gpa, authorize_url);
    errdefer q.deinit();
    try q.add("client_id", client_id);
    try q.add("response_type", "code");
    try q.add("redirect_uri", redirect_uri);
    try q.add("state", &p.state);
    try q.add("code_challenge", &p.challenge);
    try q.add("code_challenge_method", "S256");
    return q.finish();
}

pub const Token = struct {
    access_token: []const u8 = "",
    refresh_token: []const u8 = "",
    expires_in: i64 = 0,
    scope: []const u8 = "",
    token_type: []const u8 = "Bearer",
};

pub fn parseToken(gpa: std.mem.Allocator, body: []const u8) !std.json.Parsed(Token) {
    const t = try std.json.parseFromSlice(Token, gpa, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
    if (t.value.access_token.len == 0) {
        t.deinit();
        return error.BadToken;
    }
    return t;
}

/// Form body for the code exchange (no client secret: public client + PKCE).
pub fn exchangeBody(gpa: std.mem.Allocator, client_id: []const u8, code: []const u8, verifier: []const u8, redirect_uri: []const u8) ![]u8 {
    return net.formBody(gpa, &.{
        .{ "client_id", client_id },
        .{ "grant_type", "authorization_code" },
        .{ "code", code },
        .{ "code_verifier", verifier },
        .{ "redirect_uri", redirect_uri },
    });
}

pub fn refreshBody(gpa: std.mem.Allocator, client_id: []const u8, refresh_token: []const u8) ![]u8 {
    return net.formBody(gpa, &.{
        .{ "client_id", client_id },
        .{ "grant_type", "refresh_token" },
        .{ "refresh_token", refresh_token },
    });
}

fn postToken(n: *net.Net, gpa: std.mem.Allocator, body: []const u8) !std.json.Parsed(Token) {
    var r = try n.send(gpa, .{ .url = token_url, .method = .POST, .payload = body, .content_type = "application/x-www-form-urlencoded" });
    defer r.deinit(gpa);
    if (@intFromEnum(r.status) / 100 != 2) return error.HttpStatus;
    return parseToken(gpa, r.body);
}

/// Exchange the authorization code for tokens (access 24 h; refresh tokens rotate).
pub fn exchangeCode(n: *net.Net, gpa: std.mem.Allocator, client_id: []const u8, code: []const u8, verifier: []const u8, redirect_uri: []const u8) !std.json.Parsed(Token) {
    const body = try exchangeBody(gpa, client_id, code, verifier, redirect_uri);
    defer gpa.free(body);
    return postToken(n, gpa, body);
}

pub fn refresh(n: *net.Net, gpa: std.mem.Allocator, client_id: []const u8, refresh_token: []const u8) !std.json.Parsed(Token) {
    const body = try refreshBody(gpa, client_id, refresh_token);
    defer gpa.free(body);
    return postToken(n, gpa, body);
}

/// Extract `code` from a redirect target "/freesound/callback?code=..&state=..", checking state.
/// Returns the code (copied into `buf`).
pub fn codeFromTarget(target: []const u8, expected_state: []const u8, buf: []u8) ![]u8 {
    if (!std.mem.startsWith(u8, target, redirect_path)) return error.WrongPath;
    const qi = std.mem.indexOfScalar(u8, target, '?') orelse return error.NoCode;
    var code: ?[]const u8 = null;
    var state: ?[]const u8 = null;
    var err: ?[]const u8 = null;
    var it = std.mem.tokenizeScalar(u8, target[qi + 1 ..], '&');
    while (it.next()) |kv| {
        const eq = std.mem.indexOfScalar(u8, kv, '=') orelse continue;
        const k = kv[0..eq];
        if (std.mem.eql(u8, k, "code")) code = kv[eq + 1 ..];
        if (std.mem.eql(u8, k, "state")) state = kv[eq + 1 ..];
        if (std.mem.eql(u8, k, "error")) err = kv[eq + 1 ..];
    }
    if (err != null) return error.AccessDenied;
    var sb: [128]u8 = undefined;
    const st = try net.decodeComponent(&sb, state orelse return error.StateMismatch);
    if (!std.mem.eql(u8, st, expected_state)) return error.StateMismatch;
    return net.decodeComponent(buf, code orelse return error.NoCode);
}

/// One-shot loopback listener on 127.0.0.1 for the OAuth redirect.
pub const Loopback = struct {
    server: Io.net.Server,
    port: u16,

    /// `port` 0 picks a free port (then register a matching redirect, or use the default).
    pub fn listen(io: Io, port: u16) !Loopback {
        var addr = try Io.net.IpAddress.parse("127.0.0.1", port);
        const s = try addr.listen(io, .{ .reuse_address = true });
        return .{ .server = s, .port = s.socket.address.getPort() };
    }

    pub fn close(l: *Loopback, io: Io) void {
        l.server.deinit(io);
    }

    /// Wait (up to `timeout_ms`) for the browser's redirect; answers with a small page and returns
    /// the authorization code (owned by `gpa`). Requests for other paths (favicon) are ignored.
    pub fn waitForCode(l: *Loopback, io: Io, gpa: std.mem.Allocator, expected_state: []const u8, timeout_ms: u32) ![]u8 {
        const Race = union(enum) { got: anyerror![]u8, timer: Io.Cancelable!void };
        var buf: [2]Race = undefined;
        var sel = Io.Select(Race).init(io, &buf);
        try sel.concurrent(.got, acceptLoop, .{ l, io, gpa, expected_state });
        sel.concurrent(.timer, Io.sleep, .{ io, Io.Duration.fromMilliseconds(timeout_ms), .awake }) catch {
            sel.cancelDiscard();
            return error.ConcurrencyUnavailable;
        };
        const first = try sel.await();
        var out: anyerror![]u8 = error.Timeout;
        switch (first) {
            .got => |r| out = r,
            .timer => {},
        }
        while (sel.cancel()) |late| switch (late) {
            .got => |r| if (r) |c| gpa.free(c) else |_| {},
            .timer => {},
        };
        return out;
    }

    fn acceptLoop(l: *Loopback, io: Io, gpa: std.mem.Allocator, expected_state: []const u8) anyerror![]u8 {
        while (true) {
            const stream = try l.server.accept(io);
            defer stream.close(io);
            var rb: [4096]u8 = undefined;
            var wb: [1024]u8 = undefined;
            var sr = stream.reader(io, &rb);
            var sw = stream.writer(io, &wb);
            var hs = std.http.Server.init(&sr.interface, &sw.interface);
            var req = hs.receiveHead() catch continue;
            var cb: [1024]u8 = undefined;
            const code = codeFromTarget(req.head.target, expected_state, &cb) catch |e| switch (e) {
                error.WrongPath => {
                    req.respond("", .{ .status = .not_found, .keep_alive = false }) catch {};
                    continue;
                },
                else => {
                    req.respond(page_fail, .{ .status = .bad_request, .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }} }) catch {};
                    return e;
                },
            };
            req.respond(page_ok, .{ .keep_alive = false, .extra_headers = &.{.{ .name = "content-type", .value = "text/html; charset=utf-8" }} }) catch {};
            return gpa.dupe(u8, code);
        }
    }

    const page_ok = "<!doctype html><title>3DAW</title><p>Freesound login complete. You can close this tab and return to 3DAW.</p>";
    const page_fail = "<!doctype html><title>3DAW</title><p>Freesound login failed. Return to 3DAW and try again.</p>";
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "freesound fixture parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const rs = try parse(a, @embedFile("testdata/freesound_search.json"), .{});
    try testing.expectEqual(@as(usize, 3), rs.len);
    try testing.expectEqualStrings("100001", rs[0].id);
    try testing.expectEqualStrings("CC0-1.0", rs[0].terms.id);
    try testing.expectEqualStrings("https://cdn.freesound.org/previews/100/100001_1-hq.mp3", rs[0].preview_url);
    try testing.expectEqualStrings("CC-BY-4.0", rs[1].terms.id);
    try testing.expectEqual(@as(f64, 120), rs[1].bpm.?);
    try testing.expectEqualStrings("Sampling+-1.0", rs[2].terms.id);
    try testing.expectEqualStrings("", rs[2].preview_url);
    try testing.expectEqualStrings("https://freesound.org/people/test_user_e/", rs[2].author_url);
    const cc0 = try parse(a, @embedFile("testdata/freesound_search.json"), .{ .licence = .cc0 });
    try testing.expectEqual(@as(usize, 1), cc0.len);
}

test "freesound search url + auth header" {
    const u = try Freesound.searchUrl(testing.allocator, "rain", .{ .licence = .cc0, .max_duration = 2 });
    defer testing.allocator.free(u);
    try testing.expect(std.mem.startsWith(u8, u, search_url ++ "?query=rain&fields="));
    try testing.expect(std.mem.endsWith(u8, u, "&filter=license%3A%22Creative%20Commons%200%22%20duration%3A%5B%2A%20TO%202%5D"));
    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("Token abc", try Auth.fromEnvValue("abc").header(&b));
    try testing.expectEqualStrings("Bearer xyz", try Auth.fromEnvValue("Bearer xyz").header(&b));
}

test "pkce: RFC 7636 appendix B vector + generated shape" {
    const c = Pkce.challengeFor("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk");
    try testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &c);
    const p = try Pkce.generate(testing.io);
    for (p.verifier) |ch| try testing.expect(std.ascii.isAlphanumeric(ch) or ch == '-' or ch == '_');
    const again = Pkce.challengeFor(&p.verifier);
    try testing.expectEqualSlices(u8, &again, &p.challenge);

    var rb: [64]u8 = undefined;
    const ru = try redirectUri(&rb, default_redirect_port);
    const au = try authorizeUrl(testing.allocator, "public-id", ru, &p);
    defer testing.allocator.free(au);
    try testing.expect(std.mem.indexOf(u8, au, "code_challenge_method=S256") != null);
    try testing.expect(std.mem.indexOf(u8, au, "redirect_uri=http%3A%2F%2F127.0.0.1%3A53682%2Ffreesound%2Fcallback") != null);
    try testing.expect(std.mem.indexOf(u8, au, "secret") == null);

    const eb = try exchangeBody(testing.allocator, "public-id", "c0de", &p.verifier, ru);
    defer testing.allocator.free(eb);
    try testing.expect(std.mem.indexOf(u8, eb, "grant_type=authorization_code&code=c0de&code_verifier=") != null);
}

test "token parse + code from redirect target" {
    var t = try parseToken(testing.allocator, @embedFile("testdata/freesound_token.json"));
    defer t.deinit();
    try testing.expectEqualStrings("test-access-token", t.value.access_token);
    try testing.expectEqual(@as(i64, 86400), t.value.expires_in);
    try testing.expectError(error.BadToken, parseToken(testing.allocator, "{\"error\":\"invalid_grant\"}"));

    var b: [64]u8 = undefined;
    try testing.expectEqualStrings("abc", try codeFromTarget(redirect_path ++ "?code=abc&state=S1", "S1", &b));
    try testing.expectError(error.StateMismatch, codeFromTarget(redirect_path ++ "?code=abc&state=S2", "S1", &b));
    try testing.expectError(error.AccessDenied, codeFromTarget(redirect_path ++ "?error=access_denied&state=S1", "S1", &b));
    try testing.expectError(error.WrongPath, codeFromTarget("/favicon.ico", "S1", &b));
}

test "loopback receiver gets the code" {
    const io = testing.io;
    var lb = try Loopback.listen(io, 0);
    defer lb.close(io);
    const Browser = struct {
        fn run(port: u16) anyerror!std.http.Status {
            var n = net.Net.init(testing.allocator, testing.io);
            defer n.deinit();
            var ub: [128]u8 = undefined;
            const url = try std.fmt.bufPrint(&ub, "http://127.0.0.1:{d}" ++ redirect_path ++ "?code=the%2Bcode&state=ST", .{port});
            var r = try n.send(testing.allocator, .{ .url = url, .timeout_ms = 3000 });
            defer r.deinit(testing.allocator);
            return r.status;
        }
    };
    var fut = try io.concurrent(Browser.run, .{lb.port});
    const code = try lb.waitForCode(io, testing.allocator, "ST", 3000);
    defer testing.allocator.free(code);
    try testing.expectEqualStrings("the+code", code);
    try testing.expectEqual(std.http.Status.ok, try fut.await(io));
}
