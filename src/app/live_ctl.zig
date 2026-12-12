//! Live workflow gaps over MCP (docs/live-gaps.md): punch switches, Tap Tempo, Capture MIDI and
//! live MIDI input. The logic lives in appcore (`Core.setPunch`, `tapTempo`, `captureMidi`);
//! this file only answers the tools.
const std = @import("std");
const mcp = @import("mcp");
const App = @import("app.zig").App;

const Stringify = std.json.Stringify;

pub fn handle(app: *App, r: mcp.LiveRequest, s: *Stringify) !void {
    const c = &app.core;
    switch (r) {
        .punch => |p| {
            try c.setPunch(p.in orelse c.punch_in, p.out orelse c.punch_out);
            app.uiStep();
            try s.write(.{ .punch_in = c.punch_in, .punch_out = c.punch_out, .loop = .{ .on = c.loop.on, .start = c.loop.start, .end = c.loop.end } });
        },
        .tap_tempo => |at| {
            const now: i96 = if (at) |ms| @intFromFloat(ms * std.time.ns_per_ms) else c.now();
            const bpm = try c.tapTempo(now);
            app.uiStep();
            try s.write(.{ .bpm = bpm, .taps = c.tapper.n, .tempo = app.project.tempo_bpm });
        },
        .capture_midi => |track| {
            const x = try c.captureMidi(track);
            app.uiStep();
            try s.write(.{ .clip = x.clip, .track = x.track, .notes = x.notes, .tempo = x.tempo, .start = x.start, .length = x.length, .song_tempo = app.project.tempo_bpm });
        },
        .midi_input => |m| {
            var sent: usize = 0;
            if (app.audio_running) {
                for (m.events) |ev| sent += @intFromBool(app.engine.injectMidi(.{ ev.status, ev.data1, ev.data2 }));
            } else {
                // headless: run the engine up to each message's time, then send it
                try app.syncEngine();
                const sr = app.engine.snapshot().sample_rate;
                const t0 = if (m.events.len > 0) m.events[0].at_ms else 0;
                var done: f64 = 0; // samples run since the first message
                var l: [512]f32 = undefined;
                var rr: [512]f32 = undefined;
                const Run = struct {
                    fn to(a: *App, d: *f64, target: f64, ll: *[512]f32, rx: *[512]f32) void {
                        while (d.* + 0.5 < target) {
                            const k: usize = @intFromFloat(@min(512, @max(1, @round(target - d.*))));
                            a.engine.processCycle(&.{}, ll[0..k], rx[0..k]);
                            d.* += @floatFromInt(k);
                        }
                    }
                };
                for (m.events) |ev| {
                    Run.to(app, &done, (ev.at_ms - t0) / 1000 * sr, &l, &rr);
                    sent += @intFromBool(app.engine.injectMidi(.{ ev.status, ev.data1, ev.data2 }));
                }
                const last = if (m.events.len > 0) m.events[m.events.len - 1].at_ms - t0 else 0;
                Run.to(app, &done, (last + @max(m.tail_ms, 0) + 20) / 1000 * sr, &l, &rr);
            }
            app.core.poll();
            try s.write(.{ .sent = sent, .playhead = app.engine.playheadTick(), .buffered = c.cap.msgs.items.len });
        },
        .nudge => |d| {
            try c.transport(.{ .nudge = d });
            app.uiStep();
            try s.write(.{ .nudge = c.nudge, .tempo = app.project.tempo_bpm, .scale = app.engine.tempo_scale });
        },
        .overdub => |on| {
            try c.transport(.{ .overdub = on });
            app.uiStep();
            try s.write(.{ .overdub = c.overdub });
        },
        .link => |l| {
            try @import("link_ctl.zig").mcpRequest(app, l.on, l.start_stop, l.drift_ms, s);
            app.uiStep();
        },
        .session_record => |scene| {
            try @import("appcore").session.sessionRecord(c, scene);
            app.uiStep();
            const Rec = struct { track: u64, scene: u64 };
            var out: [16]Rec = undefined;
            for (c.sess.recs[0..c.sess.n_rec], 0..) |rc, i| out[i] = .{ .track = rc.track, .scene = rc.scene };
            try s.write(.{ .recording = out[0..c.sess.n_rec] });
        },
    }
}
