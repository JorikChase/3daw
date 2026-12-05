const build_options = @import("build_options");
pub const backend = build_options.backend;

pub const c = @cImport({
    @cInclude("webgpu/webgpu.h");
    if (build_options.backend == .wgpu) @cInclude("webgpu/wgpu.h");
    @cInclude("stb_truetype.h");
    @cInclude("stdio.h");
    @cInclude("stdlib.h");
    @cInclude("time.h");
    @cInclude("crt_externs.h");
    @cInclude("unistd.h");
    @cInclude("dirent.h");
});

/// Monotonic nanoseconds (mach uptime, unaffected by sleep adjustments).
pub fn nowNs() u64 {
    return c.clock_gettime_nsec_np(c.CLOCK_UPTIME_RAW);
}

pub fn readFile(alloc: @import("std").mem.Allocator, path: [*:0]const u8) ![]u8 {
    const f = c.fopen(path, "rb") orelse return error.FileNotFound;
    defer _ = c.fclose(f);
    _ = c.fseek(f, 0, c.SEEK_END);
    const n: usize = @intCast(c.ftell(f));
    _ = c.fseek(f, 0, c.SEEK_SET);
    const buf = try alloc.alloc(u8, n);
    if (c.fread(buf.ptr, 1, n, f) != n) return error.ReadFailed;
    return buf;
}

pub fn writeFile(path: [*:0]const u8, data: []const u8) !void {
    const f = c.fopen(path, "wb") orelse return error.OpenFailed;
    defer _ = c.fclose(f);
    if (c.fwrite(data.ptr, 1, data.len, f) != data.len) return error.WriteFailed;
}
