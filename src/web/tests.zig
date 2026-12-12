//! Native tests for the web build's platform pieces (`zig build test-web`): the in-memory file
//! system runs `src/io` (project save/load, WAV import, .als import) exactly as the browser does.
const std = @import("std");
const core = @import("core");
const io_mod = @import("io");
const MemFs = @import("memfs.zig").MemFs;
const zip = @import("zip.zig");

test {
    _ = @import("memfs.zig");
    _ = zip;
    _ = @import("missing_web.zig");
}

const testing = std.testing;

fn sine(buf: []f32) void {
    for (buf, 0..) |*s, i| s.* = @floatCast(0.5 * @sin(@as(f64, @floatFromInt(i)) * 0.02));
}

test "web: import a WAV, save, load project + media back through MemFs" {
    const gpa = testing.allocator;
    var fs = MemFs.init(gpa);
    defer fs.deinit();
    const io = fs.io();
    const cwd = std.Io.Dir.cwd();
    var pcm: [4800]f32 = undefined;
    sine(&pcm);
    const bytes = try io_mod.wav.write(gpa, &.{&pcm}, 48000, .pcm24);
    defer gpa.free(bytes);
    try fs.put("uploads/kick.wav", bytes);

    var p: core.Project = .{};
    defer p.deinit(gpa);
    var store = io_mod.MediaStore.init(gpa, io);
    defer store.deinit();
    const id = try io_mod.project_file.importWav(gpa, io, cwd, "uploads/kick.wav", cwd, "Song.3daw", &p, &store);
    const t = (try p.apply(gpa, .{ .add_track = .{ .name = core.Name.from("Kick") } })).created;
    _ = try p.apply(gpa, .{ .add_clip = .{ .track = t, .media = id, .start = 0, .length = 960 } });
    try io_mod.project_file.save(gpa, io, cwd, "Song.3daw", &p);
    try testing.expect(fs.get("Song.3daw/project.json") != null);
    try testing.expect(fs.get("Song.3daw/media/0001-kick.wav") != null);

    var q = try io_mod.project_file.load(gpa, io, cwd, "Song.3daw");
    defer q.deinit(gpa);
    var store2 = io_mod.MediaStore.init(gpa, io);
    defer store2.deinit();
    try testing.expectEqual(@as(usize, 0), try io_mod.project_file.loadMedia(gpa, io, cwd, "Song.3daw", &q, &store2));
    try testing.expectEqual(@as(usize, 4800), store2.get(id).?.frames());
    try testing.expectEqualStrings("Kick", q.tracks.items[0].name.slice());

    // the zip a browser download gets, and back
    const z = try zip.write(gpa, &fs, "Song.3daw");
    defer gpa.free(z);
    var fs2 = MemFs.init(gpa);
    defer fs2.deinit();
    const root = try zip.read(gpa, &fs2, z, "opened");
    defer gpa.free(root);
    try testing.expectEqualStrings("opened/Song.3daw", root);
    try testing.expectEqualSlices(u8, fs.get("Song.3daw/media/0001-kick.wav").?, fs2.get("opened/Song.3daw/media/0001-kick.wav").?);
}

const set_xml =
    \\<?xml version="1.0" encoding="UTF-8"?>
    \\<Ableton MajorVersion="5" MinorVersion="12.0_12203" Creator="Web Test">
    \\<LiveSet><Tracks>
    \\<AudioTrack Id="2"><Name><EffectiveName Value="Drums"/></Name><Color Value="17"/>
    \\  <DeviceChain><Mixer><Volume><Manual Value="1"/></Volume><Pan><Manual Value="0"/></Pan></Mixer>
    \\    <MainSequencer><Sample><ArrangerAutomation><Events>
    \\      <AudioClip Id="0" Time="0"><CurrentStart Value="0"/><CurrentEnd Value="1"/>
    \\        <Loop><LoopStart Value="0"/><LoopEnd Value="1"/><StartRelative Value="0"/><LoopOn Value="false"/></Loop>
    \\        <Name Value="kick"/><Color Value="5"/><IsWarped Value="false"/>
    \\        <SampleRef><FileRef><RelativePath Value="Samples/kick.wav"/><Path Value=""/></FileRef>
    \\          <DefaultDuration Value="4800"/><DefaultSampleRate Value="48000"/></SampleRef>
    \\      </AudioClip>
    \\    </Events></ArrangerAutomation></Sample></MainSequencer>
    \\  </DeviceChain></AudioTrack>
    \\</Tracks>
    \\<MainTrack><DeviceChain><Mixer><Tempo><Manual Value="120"/></Tempo><TimeSignature><Manual Value="201"/></TimeSignature></Mixer></DeviceChain></MainTrack>
    \\</LiveSet></Ableton>
;

test "web: .als import with its Samples folder from MemFs" {
    const gpa = testing.allocator;
    var fs = MemFs.init(gpa);
    defer fs.deinit();
    const io = fs.io();
    var pcm: [4800]f32 = undefined;
    sine(&pcm);
    const bytes = try io_mod.wav.write(gpa, &.{&pcm}, 48000, .pcm24);
    defer gpa.free(bytes);
    try fs.put("uploads/Set/Samples/kick.wav", bytes);
    try fs.put("uploads/Set/Song.als", set_xml);
    var r = try io_mod.als.importAls(gpa, io, "/uploads/Set/Song.als", "/Song.3daw");
    defer r.deinit(gpa);
    try testing.expectEqualStrings("Drums", r.project.tracks.items[0].name.slice());
    try testing.expectEqual(@as(usize, 1), r.project.media.items.len);
    var pb: [256]u8 = undefined;
    try testing.expect(fs.get(try std.fmt.bufPrint(&pb, "Song.3daw/{s}", .{r.project.media.items[0].path.slice()})) != null);
}

test "web export (docs/export.md): rendered audio becomes media through MemFs exactly; a stems folder zips" {
    const gpa = testing.allocator;
    var fs = MemFs.init(gpa);
    defer fs.deinit();
    const io = fs.io();
    const cwd = std.Io.Dir.cwd();
    var pcm: [4800]f32 = undefined;
    sine(&pcm);
    // freeze / bounce: a 32-bit float WAV added as media keeps every sample
    const wav = try io_mod.wav.write(gpa, &.{ &pcm, &pcm }, 48000, .f32);
    defer gpa.free(wav);
    var p: core.Project = .{};
    defer p.deinit(gpa);
    var store = io_mod.MediaStore.init(gpa, io);
    defer store.deinit();
    const id = try io_mod.project_file.addMediaWav(gpa, io, cwd, "/Song.3daw", &p, &store, "Bass freeze.wav", wav);
    try testing.expectEqualSlices(f32, &pcm, store.get(id).?.channels[0]);
    try testing.expectEqualStrings("media/0001-Bass freeze.wav", p.findMedia(id).?.path.slice());
    // stems: WAVs in a folder → one zip that unzips to that folder
    try cwd.createDirPath(io, "/Song stems");
    for ([_][]const u8{ "/Song stems/01 Bass.wav", "/Song stems/02 Drums.wav" }) |f| try cwd.writeFile(io, .{ .sub_path = f, .data = wav });
    const z = try zip.write(gpa, &fs, "Song stems");
    defer gpa.free(z);
    var fs2 = MemFs.init(gpa);
    defer fs2.deinit();
    _ = try zip.read(gpa, &fs2, z, "out");
    const back = try cwd.readFileAlloc(fs2.io(), "out/Song stems/02 Drums.wav", gpa, .unlimited);
    defer gpa.free(back);
    try testing.expectEqualSlices(u8, wav, back);
}

test "web: missing media are found by name and by size + hash among the page's files (D120)" {
    const gpa = testing.allocator;
    var fs = MemFs.init(gpa);
    defer fs.deinit();
    const io = fs.io();
    var pcm: [480]f32 = undefined;
    sine(&pcm);
    const kick = try io_mod.wav.write(gpa, &.{&pcm}, 48000, .f32);
    defer gpa.free(kick);
    pcm[3] = 0.25;
    const snare = try io_mod.wav.write(gpa, &.{&pcm}, 48000, .f32);
    defer gpa.free(snare);
    var p: core.Project = .{};
    defer p.deinit(gpa);
    const k = try p.addMedia(gpa, "media/0001-Kick.wav", 48000, 1, 480);
    const sn = try p.addMedia(gpa, "media/0002-Snare.wav", 48000, 1, 480);
    // the snare was fingerprinted by a save, then renamed by the user
    const fp = io_mod.media_search.fingerprintBytes(snare);
    for (p.media.items) |*m| if (m.id == sn) {
        m.bytes = fp.bytes;
        m.hash = fp.hash;
    };
    var store = io_mod.MediaStore.init(gpa, io);
    defer store.deinit();
    try fs.put("uploads/1/Set/Samples/Kick.wav", kick);
    try fs.put("uploads/1/Set/Samples/renamed.wav", snare);
    try fs.put("projects/Song.3daw/media/0001-Kick.wav.unrelated", kick);

    const W = @import("missing_web.zig");
    var st = W.State.init(gpa);
    defer {
        for (st.rows.items) |*r| r.cands.deinit(st.arena.allocator());
        st.rows.deinit(gpa);
        st.offline.deinit(gpa);
        st.arena.deinit();
    }
    try testing.expect(st.afterOpen(&p, &store));
    try testing.expectEqual(@as(usize, 2), st.offline.items.len);
    const seen = st.search(&fs, &p, "", "/projects/Song.3daw");
    try testing.expectEqual(@as(u64, 2), seen);
    const rk = st.findRow(k).?;
    try testing.expectEqual(@as(usize, 1), rk.cands.items.len);
    try testing.expectEqualStrings("uploads/1/Set/Samples/Kick.wav", rk.cands.items[0].path);
    try testing.expectEqual(io_mod.media_search.Match.length, rk.cands.items[0].by); // name + WAV length
    try testing.expect(io_mod.media_search.autoPick(rk.cands.items) != null);
    const rs = st.findRow(sn).?;
    try testing.expectEqual(io_mod.media_search.Match.hash, rs.cands.items[0].by);
    try testing.expectEqualStrings("uploads/1/Set/Samples/renamed.wav", rs.cands.items[0].path);
}

test "web: an .als whose samples are not there opens, its media missing (D120)" {
    const gpa = testing.allocator;
    var fs = MemFs.init(gpa);
    defer fs.deinit();
    const io = fs.io();
    try fs.put("uploads/Set/Song.als", set_xml);
    var r = try io_mod.als.importAls(gpa, io, "/uploads/Set/Song.als", "/projects/Song.3daw");
    defer r.deinit(gpa);
    // as src/web/main.zig openAls: project.json first (this creates the folder)
    try io_mod.project_file.save(gpa, io, std.Io.Dir.cwd(), "/projects/Song.3daw", &r.project);
    var store = io_mod.MediaStore.init(gpa, io);
    defer store.deinit();
    const missing = try io_mod.project_file.loadMedia(gpa, io, std.Io.Dir.cwd(), "/projects/Song.3daw", &r.project, &store);
    try testing.expectEqual(r.project.media.items.len, missing);
}
