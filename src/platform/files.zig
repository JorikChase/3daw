//! File dialogs and "reveal in the file manager" per OS. macOS: `open -R` (the reference; its
//! panels live in src/ui/objc.zig when the app grows them). Linux: the desktop's own dialog via
//! zenity (GNOME) or kdialog (KDE), whichever is installed; `xdg-open` on the folder to reveal.
//! Windows: `explorer /select,` (dialogs: IFileOpenDialog, TODO). Blocking; main thread.
const std = @import("std");
const builtin = @import("builtin");

const S = struct {
    extern "c" fn popen(cmd: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    extern "c" fn pclose(f: *anyopaque) c_int;
    extern "c" fn fread(p: [*]u8, size: usize, n: usize, f: *anyopaque) usize;
    extern "c" fn system(cmd: [*:0]const u8) c_int;
};

pub const Kind = enum { open_file, open_folder, save_file };

/// Shell-quotes `s` into `w` ('…' with embedded quotes escaped).
fn quote(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('\'');
    for (s) |c| if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    try w.writeByte('\'');
}

/// The dialog command for `kind` (title / suggested name quoted in), or null without a helper.
pub fn dialogCommand(buf: []u8, tool: enum { zenity, kdialog }, kind: Kind, title: []const u8, suggested: []const u8) ?[:0]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    switch (tool) {
        .zenity => {
            w.writeAll("zenity --file-selection ") catch return null;
            switch (kind) {
                .open_folder => w.writeAll("--directory ") catch return null,
                .save_file => w.writeAll("--save --confirm-overwrite ") catch return null,
                .open_file => {},
            }
            w.writeAll("--title=") catch return null;
            quote(&w, title) catch return null;
            if (suggested.len > 0) {
                w.writeAll(" --filename=") catch return null;
                quote(&w, suggested) catch return null;
            }
        },
        .kdialog => {
            w.writeAll(switch (kind) {
                .open_file => "kdialog --getopenfilename ",
                .open_folder => "kdialog --getexistingdirectory ",
                .save_file => "kdialog --getsavefilename ",
            }) catch return null;
            quote(&w, if (suggested.len > 0) suggested else ".") catch return null;
            w.writeAll(" --title ") catch return null;
            quote(&w, title) catch return null;
        },
    }
    w.writeAll(" 2>/dev/null") catch return null;
    w.writeByte(0) catch return null;
    const out = w.buffered();
    return out[0 .. out.len - 1 :0];
}

/// Shows a file dialog; the chosen path in `out`, or null (cancelled / no helper installed).
pub fn dialog(kind: Kind, title: []const u8, suggested: []const u8, out: []u8) ?[]const u8 {
    if (builtin.os.tag != .linux) return null;
    var cb: [2048]u8 = undefined;
    inline for (.{ .zenity, .kdialog }) |tool| {
        const probe = if (tool == .zenity) "command -v zenity >/dev/null 2>&1" else "command -v kdialog >/dev/null 2>&1";
        if (S.system(probe) == 0) {
            const cmd = dialogCommand(&cb, tool, kind, title, suggested) orelse return null;
            const f = S.popen(cmd.ptr, "r") orelse return null;
            const n = S.fread(out.ptr, 1, out.len, f);
            if (S.pclose(f) != 0) return null; // cancelled
            const p = std.mem.trimEnd(u8, out[0..n], "\r\n");
            return if (p.len > 0) p else null;
        }
    }
    return null;
}

/// Shows `path` in the platform's file manager (Linux: its folder).
pub fn reveal(path: []const u8) void {
    var cb: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&cb);
    switch (builtin.os.tag) {
        .macos => w.writeAll("/usr/bin/open -R ") catch return,
        .linux => w.writeAll("xdg-open ") catch return,
        .windows => w.writeAll("explorer /select,") catch return,
        else => return,
    }
    const target = if (builtin.os.tag == .linux) (std.fs.path.dirname(path) orelse path) else path;
    if (builtin.os.tag == .windows) w.print("\"{s}\"", .{target}) catch return else quote(&w, target) catch return;
    if (builtin.os.tag != .windows) w.writeAll(" >/dev/null 2>&1 &") catch return;
    w.writeByte(0) catch return;
    const z = w.buffered();
    _ = S.system(z[0 .. z.len - 1 :0].ptr);
}

test "dialog commands quote titles and names" {
    var buf: [512]u8 = undefined;
    const z = dialogCommand(&buf, .zenity, .save_file, "Save it's mix", "Song.wav").?;
    try std.testing.expectEqualStrings("zenity --file-selection --save --confirm-overwrite --title='Save it'\\''s mix' --filename='Song.wav' 2>/dev/null", z);
    const k = dialogCommand(&buf, .kdialog, .open_folder, "Open", "").?;
    try std.testing.expectEqualStrings("kdialog --getexistingdirectory '.' --title 'Open' 2>/dev/null", k);
}
