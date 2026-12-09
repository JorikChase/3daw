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
