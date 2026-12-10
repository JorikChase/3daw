//! Remove what identifies the user before anything leaves the machine (ticket Share, D98/A56):
//! the home folder path, the user name (also inside other paths and plain text), per-user temp
//! folders, and Windows/Linux home folders. Pure: the caller passes HOME and USER.
const std = @import("std");

pub const Who = struct {
    /// e.g. "/Users/jorik" (no trailing slash); empty = unknown
    home: []const u8 = "",
    /// e.g. "jorik"; empty = unknown. Names shorter than 3 characters are not replaced in plain
    /// text (too many false hits), only inside paths.
    user: []const u8 = "",
};

/// `text` with every private part replaced, allocated in `a`.
pub fn scrub(a: std.mem.Allocator, text: []const u8, who: Who) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < text.len) {
        const rest = text[i..];
        // the exact home folder first (covers names with spaces)
        if (who.home.len > 1 and std.mem.startsWith(u8, rest, who.home) and boundaryAfter(rest, who.home.len)) {
            try out.append(a, '~');
            i += who.home.len;
            continue;
        }
        if (homePrefix(rest)) |p| {
            // /Users/<name>, /home/<name>, C:\Users\<name>, /var/folders/xx/yyyy/T
            try out.appendSlice(a, p.replacement);
            i += p.len;
            continue;
        }
        if (who.user.len >= 3 and startsWithIgnoreCase(rest, who.user) and wordBoundary(text, i, who.user.len)) {
            try out.appendSlice(a, "<user>");
            i += who.user.len;
            continue;
        }
        try out.append(a, text[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

const Hit = struct { len: usize, replacement: []const u8 };

fn nameEnd(s: []const u8, start: usize, sep: u8) usize {
    var j = start;
    while (j < s.len and s[j] != sep and s[j] != '"' and s[j] != '\'' and s[j] != '<' and s[j] != '>' and s[j] != '\n' and s[j] != ' ' and s[j] != '\t' and s[j] != ':') j += 1;
    return j;
}

fn homePrefix(s: []const u8) ?Hit {
    if (std.mem.startsWith(u8, s, "/Users/") and !std.mem.startsWith(u8, s, "/Users/Shared")) {
        const e = nameEnd(s, 7, '/');
        if (e > 7) return .{ .len = e, .replacement = "/Users/~" };
    }
    if (std.mem.startsWith(u8, s, "/home/")) {
        const e = nameEnd(s, 6, '/');
        if (e > 6) return .{ .len = e, .replacement = "/home/~" };
    }
    if (s.len > 9 and std.ascii.isAlphabetic(s[0]) and std.mem.startsWith(u8, s[1..], ":\\Users\\")) {
        const e = nameEnd(s, 9, '\\');
        if (e > 9) return .{ .len = e, .replacement = "C:\\Users\\~" };
    }
    inline for (.{ "/private/var/folders/", "/var/folders/" }) |pre| {
        if (std.mem.startsWith(u8, s, pre)) {
            // /var/folders/<2>/<hash>/<T|C|0>  -> the per-user temp root
            var j: usize = pre.len;
            var parts: u8 = 0;
            while (j < s.len and parts < 3) : (j += 1) {
                if (s[j] == '/') parts += 1;
                if (s[j] == ' ' or s[j] == '\n' or s[j] == '"') break;
            }
            return .{ .len = j, .replacement = "/var/folders/~/" };
        }
    }
    return null;
}

fn boundaryAfter(s: []const u8, n: usize) bool {
    return n >= s.len or s[n] == '/' or s[n] == ' ' or s[n] == '"' or s[n] == '\n' or s[n] == ':' or s[n] == '\'';
}

fn isWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

fn wordBoundary(text: []const u8, i: usize, n: usize) bool {
    const before_ok = i == 0 or !isWordChar(text[i - 1]);
    const after_ok = i + n >= text.len or !isWordChar(text[i + n]);
    return before_ok and after_ok;
}

fn startsWithIgnoreCase(s: []const u8, prefix: []const u8) bool {
    return s.len >= prefix.len and std.ascii.eqlIgnoreCase(s[0..prefix.len], prefix);
}

/// True when `text` still contains something `scrub` would replace (used by tests and the A/B).
pub fn leaks(text: []const u8, who: Who) bool {
    if (who.home.len > 1 and std.mem.indexOf(u8, text, who.home) != null) return true;
    if (who.user.len >= 3) {
        var i: usize = 0;
        while (i + who.user.len <= text.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(text[i .. i + who.user.len], who.user) and wordBoundary(text, i, who.user.len)) return true;
        }
    }
    return false;
}

test "home, user, temp folders" {
    const a = std.testing.allocator;
    const who = Who{ .home = "/Users/Jorik Chase", .user = "jorik" };
    const cases = [_][2][]const u8{
        .{ "opened /Users/Jorik Chase/Music/set.3daw", "opened ~/Music/set.3daw" },
        .{ "/Users/other/Desktop/x.wav", "/Users/~/Desktop/x.wav" },
        .{ "/home/jorik/.config", "/home/~/.config" },
        .{ "C:\\Users\\Jorik\\Documents", "C:\\Users\\~\\Documents" },
        .{ "tmp /var/folders/xb/fpcx563bm/T/3daw/s.3daw", "tmp /var/folders/~/3daw/s.3daw" },
        .{ "user=jorik host=Jorik-MacBook", "user=<user> host=Jorik-MacBook" },
        .{ "jorik's session", "<user>'s session" },
        .{ "/Users/Shared/Samples", "/Users/Shared/Samples" },
        .{ "no private data here", "no private data here" },
    };
    for (cases) |c| {
        const got = try scrub(a, c[0], who);
        defer a.free(got);
        try std.testing.expectEqualStrings(c[1], got);
    }
}

test "leaks finds what scrub removes" {
    const a = std.testing.allocator;
    const who = Who{ .home = "/Users/jorik", .user = "jorik" };
    const raw = "log: /Users/jorik/Library/Logs/3DAW/x.log by jorik";
    try std.testing.expect(leaks(raw, who));
    const s = try scrub(a, raw, who);
    defer a.free(s);
    try std.testing.expect(!leaks(s, who));
}
