//! Automatic loop tempo (BPM) & bar-count detector on import.
//!
//! Standalone DSP module (`@import("std")` only) for estimating tempo in BPM and exact
//! power-of-two bar counts (`1, 2, 4, 8, 16` bars in 4/4) from mono or stereo PCM buffers.
//!
//! Algorithm:
//! 1. 3-band (low/mid/high) high-frequency-weighted log-energy onset strength envelope
//!    computed on a 10 ms hop (20 ms Hann window) with half-wave rectified flux and local
//!    adaptive median thresholding.
//! 2. Multi-harmonic comb autocorrelation over `min_bpm..max_bpm` with a Gaussian musical
//!    tempo prior centered at 120 BPM and explicit half-time / double-time disambiguation.
//! 3. Exact bar-length quantization: if the clip duration implies a power-of-two bar count
//!    (`1, 2, 4, 8, 16`) whose implied BPM agrees with a strong autocorrelation peak (or
//!    octave harmonic) within tolerance, locks cleanly to the exact loop BPM.
const std = @import("std");

pub const Result = struct {
    /// Detected tempo in beats per minute.
    bpm: f64 = 120.0,
    /// Confidence in `0.0 .. 1.0` (low for silence or non-rhythmic material).
    confidence: f32 = 0.0,
    /// Exact loop bar count (`1, 2, 4, 8, 16`) when clip length fits within tolerance, else `null`.
    bars: ?u16 = null,
};

pub const Options = struct {
    min_bpm: f64 = 60.0,
    max_bpm: f64 = 200.0,
    prior_center_bpm: f64 = 120.0,
    prior_sigma_octaves: f64 = 0.80,
    beats_per_bar: f64 = 4.0,
    /// Relative tolerance for locking exact bar-count BPM to an autocorrelation peak (±2%).
    loop_lock_tolerance: f64 = 0.02,
    /// Relative tolerance for exact bar-count length fit (±1.5%).
    exact_bar_tolerance: f64 = 0.015,
    /// Maximum audio duration analyzed for autocorrelation (seconds) to bound runtime.
    max_analyze_sec: f64 = 60.0,
};

const bar_candidates = [_]u16{ 1, 2, 4, 8, 16 };

/// Estimate tempo (BPM), confidence, and optional loop bar count using default options.
pub fn detect(gpa: std.mem.Allocator, l: []const f32, r: ?[]const f32, sr: f64) !Result {
    return detectWithOptions(gpa, l, r, sr, .{});
}

/// Estimate tempo (BPM), confidence, and optional loop bar count with custom options.
pub fn detectWithOptions(
    gpa: std.mem.Allocator,
    l: []const f32,
    r: ?[]const f32,
    sr: f64,
    opts: Options,
) !Result {
    if (sr <= 0.0 or !std.math.isFinite(sr)) return .{};
    const n_total: usize = if (r) |rb| @min(l.len, rb.len) else l.len;
    if (n_total == 0) return .{};

    const dur_sec = @as(f64, @floatFromInt(n_total)) / sr;
    const hop_samples: usize = @max(1, @as(usize, @intFromFloat(@round(sr * 0.010))));
    const win_samples: usize = hop_samples * 2;
    if (n_total < win_samples * 4) return .{};

    const max_samples: usize = @min(n_total, @as(usize, @intFromFloat(@max(1.0, sr * opts.max_analyze_sec))));
    const n_frames: usize = (max_samples - win_samples) / hop_samples + 1;
    if (n_frames < 16) return .{};

    const fps: f64 = sr / @as(f64, @floatFromInt(hop_samples));

    // ---- Step 1: 3-band high-frequency-weighted log-energy onset strength envelope (10 ms hop)
    // Two 1-pole low-pass filters split mono mix into low (<250 Hz), mid (250..2200 Hz), high (>2200 Hz).
    const a_low = 1.0 - @exp(-2.0 * std.math.pi * 250.0 / sr);
    const a_mid = 1.0 - @exp(-2.0 * std.math.pi * 2200.0 / sr);

    var e_low = try gpa.alloc(f64, n_frames);
    defer gpa.free(e_low);
    var e_mid = try gpa.alloc(f64, n_frames);
    defer gpa.free(e_mid);
    var e_high = try gpa.alloc(f64, n_frames);
    defer gpa.free(e_high);
    @memset(e_low, 0.0);
    @memset(e_mid, 0.0);
    @memset(e_high, 0.0);

    // Precompute Hann window for the 20 ms analysis frame.
    var hann = try gpa.alloc(f64, win_samples);
    defer gpa.free(hann);
    const win_den: f64 = @floatFromInt(@max(1, win_samples - 1));
    var hann_sum: f64 = 0.0;
    for (0..win_samples) |k| {
        const w = 0.5 * (1.0 - @cos(2.0 * std.math.pi * @as(f64, @floatFromInt(k)) / win_den));
        hann[k] = w;
        hann_sum += w;
    }
    const inv_hann_sum = if (hann_sum > 0.0) 1.0 / hann_sum else 1.0;

    // Filter the analyzed audio into 3 bands once in a single streaming pass while accumulating
    // overlapping frame energies (each sample belongs to at most 2 overlapping 2*hop windows).
    var lp1: f64 = 0.0;
    var lp2: f64 = 0.0;
    var total_sq: f64 = 0.0;
    var peak_abs: f64 = 0.0;

    for (0..max_samples) |i| {
        const xl: f64 = @floatCast(l[i]);
        const raw: f64 = if (r) |rb| 0.5 * (xl + @as(f64, @floatCast(rb[i]))) else xl;
        const x: f64 = if (std.math.isFinite(raw)) raw else 0.0;
        total_sq += x * x;
        peak_abs = @max(peak_abs, @abs(x));

        lp1 += a_low * (x - lp1);
        lp2 += a_mid * (x - lp2);
        const low = lp1;
        const mid = lp2 - lp1;
        const high = x - lp2;

        const sl = low * low;
        const sm = mid * mid;
        const sh = high * high;

        // Frame f covers [f * hop_samples, f * hop_samples + win_samples).
        // With win_samples == 2 * hop_samples, at most two frames cover index i.
        const f_hi = i / hop_samples;
        if (f_hi < n_frames) {
            const k = i - f_hi * hop_samples;
            const w = hann[k];
            e_low[f_hi] += w * sl;
            e_mid[f_hi] += w * sm;
            e_high[f_hi] += w * sh;
        }
        if (f_hi > 0) {
            const f_lo = f_hi - 1;
            if (f_lo < n_frames) {
                const k = i - f_lo * hop_samples;
                if (k < win_samples) {
                    const w = hann[k];
                    e_low[f_lo] += w * sl;
                    e_mid[f_lo] += w * sm;
                    e_high[f_lo] += w * sh;
                }
            }
        }
    }

    // Silence / near-silence guard (-80 dBFS RMS and -70 dBFS peak).
    const rms = @sqrt(total_sq / @as(f64, @floatFromInt(max_samples)));
    if (rms < 1e-4 or peak_abs < 3e-4) {
        return .{ .bpm = opts.prior_center_bpm, .confidence = 0.0, .bars = null };
    }

    // Normalize energies by overall RMS^2 so log compression is level-invariant across quiet & loud clips.
    const norm_scale = 100.0 / @max(rms * rms, 1e-12);
    var flux = try gpa.alloc(f64, n_frames);
    defer gpa.free(flux);
    flux[0] = 0.0;

    var prev_ll: f64 = @log(1.0 + norm_scale * e_low[0] * inv_hann_sum);
    var prev_lm: f64 = @log(1.0 + norm_scale * e_mid[0] * inv_hann_sum);
    var prev_lh: f64 = @log(1.0 + norm_scale * e_high[0] * inv_hann_sum);

    var flux_sum: f64 = 0.0;
    for (1..n_frames) |t| {
        const ll = @log(1.0 + norm_scale * e_low[t] * inv_hann_sum);
        const lm = @log(1.0 + norm_scale * e_mid[t] * inv_hann_sum);
        const lh = @log(1.0 + norm_scale * e_high[t] * inv_hann_sum);

        // High-frequency-weighted half-wave rectified log-energy flux.
        const dl = @max(0.0, ll - prev_ll);
        const dm = @max(0.0, lm - prev_lm);
        const dh = @max(0.0, lh - prev_lh);
        const f = 0.85 * dl + 1.0 * dm + 1.35 * dh;
        flux[t] = f;
        flux_sum += f;

        prev_ll = ll;
        prev_lm = lm;
        prev_lh = lh;
    }

    const flux_mean = flux_sum / @as(f64, @floatFromInt(n_frames));
    if (flux_mean < 1e-5) {
        return .{ .bpm = opts.prior_center_bpm, .confidence = 0.0, .bars = null };
    }

    // Adaptive median threshold (15-frame / 150 ms window) to isolate crisp rhythmic onsets.
    var odf = try gpa.alloc(f64, n_frames);
    defer gpa.free(odf);
    const med_half: usize = 7;
    var odf_sq_sum: f64 = 0.0;
    for (0..n_frames) |t| {
        var win_buf: [2 * med_half + 1]f64 = undefined;
        const lo = if (t >= med_half) t - med_half else 0;
        const hi = @min(n_frames, t + med_half + 1);
        const len = hi - lo;
        @memcpy(win_buf[0..len], flux[lo..hi]);
        insertionSortF64(win_buf[0..len]);
        const med = win_buf[len / 2];
        const v = @max(0.0, flux[t] - med - 0.03 * flux_mean);
        odf[t] = v;
        odf_sq_sum += v * v;
    }

    if (odf_sq_sum < 1e-10) {
        return .{ .bpm = opts.prior_center_bpm, .confidence = 0.0, .bars = null };
    }

    // ---- Step 2: Normalized autocorrelation of the onset envelope
    const min_lag_f = 60.0 * fps / opts.max_bpm;
    const max_beat_lag_f = 60.0 * fps / opts.min_bpm;
    // Compute lags up to 8x the longest beat lag (bounded by 85% of frame count) for multi-harmonic comb scoring.
    const max_lag_limit = @min((n_frames * 85) / 100, @as(usize, @intFromFloat(@ceil(max_beat_lag_f * 8.0))) + 4);
    const min_lag: usize = @max(1, @as(usize, @intFromFloat(@floor(min_lag_f))) -| 2);
    if (max_lag_limit <= min_lag + 2) {
        return .{ .bpm = opts.prior_center_bpm, .confidence = 0.0, .bars = null };
    }

    // Prefix sum of squares for exact O(1) cosine-similarity denominator at every lag.
    var prefix_sq = try gpa.alloc(f64, n_frames + 1);
    defer gpa.free(prefix_sq);
    prefix_sq[0] = 0.0;
    for (0..n_frames) |t| {
        prefix_sq[t + 1] = prefix_sq[t] + odf[t] * odf[t];
    }

    // Store unbiased cosine-normalized autocorrelation (in 0..1) and lightly overlap-weighted version.
    var ac_cos = try gpa.alloc(f64, max_lag_limit + 1);
    defer gpa.free(ac_cos);
    @memset(ac_cos, 0.0);
    ac_cos[0] = 1.0;

    for (1..max_lag_limit + 1) |lag| {
        const count = n_frames - lag;
        if (count < 4) break;
        var dot: f64 = 0.0;
        for (0..count) |t| {
            dot += odf[t] * odf[t + lag];
        }
        const e_a = prefix_sq[count];
        const e_b = prefix_sq[n_frames] - prefix_sq[lag];
        const denom = @sqrt(e_a * e_b);
        ac_cos[lag] = if (denom > 1e-12) dot / denom else 0.0;
    }

    // Compute median background autocorrelation across the single-beat lag range for confidence calibration.
    const bg_lo = @max(1, @as(usize, @intFromFloat(@floor(min_lag_f))));
    const bg_hi = @min(max_lag_limit, @as(usize, @intFromFloat(@ceil(max_beat_lag_f))));
    const bg_median = computeSliceMedian(gpa, ac_cos[bg_lo .. bg_hi + 1]) catch 0.0;

    // Fine grid search across [min_bpm, max_bpm] at 0.1 BPM steps using multi-harmonic comb autocorrelation
    // multiplied by the Gaussian musical tempo prior centered around 120 BPM.
    const step_bpm: f64 = 0.1;
    const n_steps: usize = @intFromFloat(@floor((opts.max_bpm - opts.min_bpm) / step_bpm) + 1.0);

    var best_bpm: f64 = opts.prior_center_bpm;
    var best_score: f64 = -1.0;
    var best_raw_comb: f64 = 0.0;

    for (0..n_steps) |si| {
        const bpm = opts.min_bpm + @as(f64, @floatFromInt(si)) * step_bpm;
        const comb = combScore(ac_cos, fps, bpm, n_frames);
        const prior = tempoPrior(bpm, opts.prior_center_bpm, opts.prior_sigma_octaves);
        const score = comb * prior;
        if (score > best_score) {
            best_score = score;
            best_bpm = bpm;
            best_raw_comb = comb;
        }
    }

    // Refine peak to ~0.01 BPM resolution with local golden/grid refinement around best_bpm.
    best_bpm = refineBpm(ac_cos, fps, n_frames, best_bpm, opts);
    best_raw_comb = combScore(ac_cos, fps, best_bpm, n_frames);

    // ---- Half-time / Double-time disambiguation
    // Compare fundamental autocorrelation at lag(bpm) vs lag(2*bpm) and lag(0.5*bpm).
    best_bpm = disambiguateOctave(ac_cos, fps, n_frames, best_bpm, opts);
    best_bpm = refineBpm(ac_cos, fps, n_frames, best_bpm, opts);
    best_raw_comb = combScore(ac_cos, fps, best_bpm, n_frames);

    // Calibrate confidence in 0..1 from both raw periodicity strength and peak prominence over background.
    const lag_best = 60.0 * fps / best_bpm;
    const ac_fund = interpAc(ac_cos, lag_best);
    const ac_2beat = interpAc(ac_cos, 2.0 * lag_best);
    const peak_strength = @max(best_raw_comb, 0.5 * (ac_fund + ac_2beat));
    const prominence = @max(0.0, peak_strength - bg_median);
    var confidence_f64 = std.math.clamp(0.55 * peak_strength + 0.65 * prominence, 0.0, 1.0);
    // Penalize if periodicity barely exceeds background noise.
    if (peak_strength < bg_median * 1.45 + 0.04) {
        confidence_f64 *= 0.25;
    }

    // ---- Step 3: Exact bar-length quantization (1, 2, 4, 8, 16 bars in 4/4)
    var final_bpm = best_bpm;
    var detected_bars: ?u16 = null;

    if (confidence_f64 >= 0.20) {
        // Pass A: Direct match — check if any power-of-two bar count gives an implied BPM
        // within loop_lock_tolerance (±2%) of our detected BPM (and prefer exact fit <= 1.5%).
        var best_bar_err: f64 = std.math.inf(f64);
        var matched_bars: ?u16 = null;
        var matched_bpm: f64 = final_bpm;

        for (bar_candidates) |bars| {
            const implied_bpm = @as(f64, @floatFromInt(bars)) * opts.beats_per_bar * 60.0 / dur_sec;
            if (implied_bpm < opts.min_bpm or implied_bpm > opts.max_bpm) continue;
            const rel_err = @abs(implied_bpm - best_bpm) / best_bpm;
            if (rel_err <= opts.loop_lock_tolerance and rel_err < best_bar_err) {
                // Verify implied BPM sits on a genuinely strong autocorrelation peak.
                const implied_comb = combScore(ac_cos, fps, implied_bpm, n_frames);
                if (implied_comb >= best_raw_comb * 0.72) {
                    best_bar_err = rel_err;
                    matched_bars = bars;
                    matched_bpm = implied_bpm;
                }
            }
        }

        // Pass B: Harmonic fallback — if no direct match, check 2x or 0.5x octave harmonic
        // if the implied BPM is strongly supported by the autocorrelation envelope.
        if (matched_bars == null) {
            for (bar_candidates) |bars| {
                const implied_bpm = @as(f64, @floatFromInt(bars)) * opts.beats_per_bar * 60.0 / dur_sec;
                if (implied_bpm < opts.min_bpm or implied_bpm > opts.max_bpm) continue;
                const err_2x = @abs(implied_bpm - best_bpm * 2.0) / (best_bpm * 2.0);
                const err_half = @abs(implied_bpm - best_bpm * 0.5) / (best_bpm * 0.5);
                const rel_err = @min(err_2x, err_half);
                if (rel_err <= opts.exact_bar_tolerance and rel_err < best_bar_err) {
                    const implied_ac = interpAc(ac_cos, 60.0 * fps / implied_bpm);
                    const base_ac = interpAc(ac_cos, 60.0 * fps / best_bpm);
                    if (implied_ac >= base_ac * 0.80) {
                        best_bar_err = rel_err;
                        matched_bars = bars;
                        matched_bpm = implied_bpm;
                    }
                }
            }
        }

        if (matched_bars) |bars| {
            // Confirm bar-count exact length fit within tolerance.
            final_bpm = matched_bpm;
            detected_bars = bars;
            confidence_f64 = std.math.clamp(confidence_f64 + 0.08 * (1.0 - best_bar_err / opts.loop_lock_tolerance), 0.0, 1.0);
        }
    }

    return .{
        .bpm = final_bpm,
        .confidence = @floatCast(confidence_f64),
        .bars = detected_bars,
    };
}

fn tempoPrior(bpm: f64, center_bpm: f64, sigma_octaves: f64) f64 {
    const oct = @log2(bpm / center_bpm);
    return @exp(-0.5 * (oct / sigma_octaves) * (oct / sigma_octaves));
}

/// Linearly interpolated autocorrelation lookup (returns 0 outside computed range).
fn interpAc(ac: []const f64, lag_f: f64) f64 {
    if (lag_f < 1.0) return 0.0;
    const idx_f = @floor(lag_f);
    const idx: usize = @intFromFloat(idx_f);
    if (idx + 1 >= ac.len) return 0.0;
    const frac = lag_f - idx_f;
    return ac[idx] * (1.0 - frac) + ac[idx + 1] * frac;
}

/// Multi-harmonic comb autocorrelation score for a candidate BPM.
/// Combines beat multiples 1, 2, 3, 4, 6, 8 (where within valid lag range) so high BPMs
/// achieve sub-0.1 BPM precision even on a 10 ms onset envelope.
fn combScore(ac: []const f64, fps: f64, bpm: f64, n_frames: usize) f64 {
    const lag1 = 60.0 * fps / bpm;
    const mults = [_]f64{ 1.0, 2.0, 3.0, 4.0, 6.0, 8.0 };
    const weights = [_]f64{ 1.0, 0.90, 0.55, 0.85, 0.40, 0.55 };

    var num: f64 = 0.0;
    var den: f64 = 0.0;
    const max_valid = @as(f64, @floatFromInt(ac.len - 2));
    const n_f = @as(f64, @floatFromInt(n_frames));

    for (mults, weights) |m, w| {
        const lag = lag1 * m;
        if (lag > max_valid or lag > n_f * 0.82) continue;
        // Slight overlap weighting ensures well-supported shorter lags beat sparse tail lags.
        const overlap = @max(0.15, (n_f - lag) / n_f);
        const eff_w = w * @sqrt(overlap);
        num += eff_w * interpAc(ac, lag);
        den += eff_w;
    }
    return if (den > 0.0) num / den else 0.0;
}

fn refineBpm(ac: []const f64, fps: f64, n_frames: usize, center: f64, opts: Options) f64 {
    var best_bpm = center;
    var best_val = combScore(ac, fps, center, n_frames);
    // Fine local scan (±0.35 BPM in 0.01 BPM increments).
    const lo = @max(opts.min_bpm, center - 0.35);
    const hi = @min(opts.max_bpm, center + 0.35);
    var b = lo;
    while (b <= hi + 1e-9) : (b += 0.01) {
        const v = combScore(ac, fps, b, n_frames);
        if (v > best_val) {
            best_val = v;
            best_bpm = b;
        }
    }
    return best_bpm;
}

fn disambiguateOctave(ac: []const f64, fps: f64, n_frames: usize, bpm: f64, opts: Options) f64 {
    const lag_curr = 60.0 * fps / bpm;
    const ac_curr = interpAc(ac, lag_curr);
    const comb_curr = combScore(ac, fps, bpm, n_frames);

    // Case 1: Check double-time candidate (2 * bpm).
    // If every single beat at 2*bpm has strong autocorrelation (even with alternating kick/snare
    // timbre), then `bpm` was half-time (e.g. 87 BPM detected for a 174 BPM track).
    const dbl = bpm * 2.0;
    if (dbl <= opts.max_bpm) {
        const ac_dbl = interpAc(ac, 60.0 * fps / dbl);
        const comb_dbl = combScore(ac, fps, dbl, n_frames);
        if (ac_dbl >= ac_curr * 0.62 and comb_dbl >= comb_curr * 0.78) {
            return dbl;
        }
    }

    // Case 2: Check half-time candidate (0.5 * bpm).
    // If lag(bpm) is significantly weaker than lag(0.5*bpm), then `bpm` locked onto an 8th-note
    // subdivision rather than the main beat pulse (e.g. 180 BPM on a 90 BPM loop with hats).
    const half = bpm * 0.5;
    if (half >= opts.min_bpm) {
        const ac_half = interpAc(ac, 60.0 * fps / half);
        const comb_half = combScore(ac, fps, half, n_frames);
        const prior_curr = tempoPrior(bpm, opts.prior_center_bpm, opts.prior_sigma_octaves);
        const prior_half = tempoPrior(half, opts.prior_center_bpm, opts.prior_sigma_octaves);
        if (ac_curr < ac_half * 0.68 and comb_half * prior_half > comb_curr * prior_curr * 0.85) {
            return half;
        }
    }

    return bpm;
}

fn insertionSortF64(slice: []f64) void {
    for (1..slice.len) |i| {
        const key = slice[i];
        var j = i;
        while (j > 0 and slice[j - 1] > key) : (j -= 1) {
            slice[j] = slice[j - 1];
        }
        slice[j] = key;
    }
}

fn computeSliceMedian(gpa: std.mem.Allocator, slice: []const f64) !f64 {
    if (slice.len == 0) return 0.0;
    const tmp = try gpa.dupe(f64, slice);
    defer gpa.free(tmp);
    std.mem.sort(f64, tmp, {}, std.sort.asc(f64));
    return tmp[tmp.len / 2];
}

// ============================================================================
// Unit Tests
// ============================================================================

const testing = std.testing;

/// Synthesizes a realistic drum/click pattern at `bpm` for `dur_sec` seconds with optional `lead_in_sec`.
/// Kick on beats 1 & 3, snare-like burst on beats 2 & 4, and subtle off-beat hi-hat ticks.
fn synthDrumLoop(
    gpa: std.mem.Allocator,
    sr: f64,
    bpm: f64,
    dur_sec: f64,
    lead_in_sec: f64,
    include_hats: bool,
) ![]f32 {
    const n: usize = @intFromFloat(@round(dur_sec * sr));
    const buf = try gpa.alloc(f32, n);
    @memset(buf, 0.0);

    const beat_sec = 60.0 / bpm;
    var prng = std.Random.DefaultPrng.init(0x3DA0_BEEF);
    const rng = prng.random();

    var beat_idx: usize = 0;
    while (true) : (beat_idx += 1) {
        const t0 = lead_in_sec + @as(f64, @floatFromInt(beat_idx)) * beat_sec;
        if (t0 >= dur_sec) break;
        const start: usize = @intFromFloat(@round(t0 * sr));
        const step = beat_idx % 4;

        // Kick on 0, 2; Snare on 1, 3 (both have clear transients on every beat).
        const hit_len: usize = @min(n -| start, @as(usize, @intFromFloat(0.08 * sr)));
        for (0..hit_len) |k| {
            const tk = @as(f64, @floatFromInt(k)) / sr;
            if (step == 0 or step == 2) {
                // Pitch-dropping sine kick + crisp beater click
                const env = @exp(-tk / 0.030);
                const click_env = @exp(-tk / 0.0025);
                const phase = 2.0 * std.math.pi * (55.0 * tk + 110.0 * 0.015 * (1.0 - @exp(-tk / 0.015)));
                const v = 0.85 * env * @sin(phase) + 0.35 * click_env * @sin(2.0 * std.math.pi * 2400.0 * tk);
                buf[start + k] += @floatCast(v);
            } else {
                // Snare body + filtered noise crack
                const body_env = @exp(-tk / 0.022);
                const noise_env = @exp(-tk / 0.035);
                const noise = rng.float(f64) * 2.0 - 1.0;
                const v = 0.45 * body_env * @sin(2.0 * std.math.pi * 195.0 * tk) + 0.50 * noise_env * noise;
                buf[start + k] += @floatCast(v);
            }
        }

        // Optional softer 8th-note hi-hat tick between beats
        if (include_hats) {
            const th = t0 + 0.5 * beat_sec;
            if (th < dur_sec) {
                const h_start: usize = @intFromFloat(@round(th * sr));
                const h_len: usize = @min(n -| h_start, @as(usize, @intFromFloat(0.02 * sr)));
                var prev_n: f64 = 0.0;
                for (0..h_len) |k| {
                    const tk = @as(f64, @floatFromInt(k)) / sr;
                    const raw_n = rng.float(f64) * 2.0 - 1.0;
                    const hp = raw_n - prev_n; // high-pass character
                    prev_n = raw_n;
                    const v = 0.12 * @exp(-tk / 0.008) * hp;
                    buf[h_start + k] += @floatCast(v);
                }
            }
        }
    }
    return buf;
}

test "tempo_detect: exact 4-bar loops at 90, 120, 128, 140, 174 BPM" {
    const gpa = testing.allocator;
    const sr: f64 = 48000.0;
    const tempos = [_]f64{ 90.0, 120.0, 128.0, 140.0, 174.0 };

    for (tempos) |expected_bpm| {
        const dur_sec = 4.0 * 4.0 * 60.0 / expected_bpm; // exact 4 bars in 4/4
        const buf = try synthDrumLoop(gpa, sr, expected_bpm, dur_sec, 0.0, true);
        defer gpa.free(buf);

        const res = try detect(gpa, buf, buf, sr);
        try testing.expectApproxEqAbs(expected_bpm, res.bpm, 0.5);
        try testing.expect(res.confidence >= 0.55);
        try testing.expectEqual(@as(?u16, 4), res.bars);
    }
}

test "tempo_detect: arbitrary un-trimmed audio at 90, 120, 128, 140, 174 BPM" {
    const gpa = testing.allocator;
    const sr: f64 = 44100.0;
    const cases = [_]struct { bpm: f64, dur: f64, lead: f64 }{
        .{ .bpm = 90.0, .dur = 11.73, .lead = 0.17 },
        .{ .bpm = 120.0, .dur = 9.37, .lead = 0.23 },
        .{ .bpm = 128.0, .dur = 8.91, .lead = 0.11 },
        .{ .bpm = 140.0, .dur = 8.19, .lead = 0.31 },
        .{ .bpm = 174.0, .dur = 6.83, .lead = 0.09 },
    };

    for (cases) |tc| {
        const buf = try synthDrumLoop(gpa, sr, tc.bpm, tc.dur, tc.lead, false);
        defer gpa.free(buf);

        const res = try detect(gpa, buf, null, sr);
        try testing.expectApproxEqAbs(tc.bpm, res.bpm, 0.5);
        try testing.expect(res.confidence >= 0.55);
        try testing.expectEqual(@as(?u16, null), res.bars);
    }
}

test "tempo_detect: exact 2-bar and 8-bar loop bar-count detection" {
    const gpa = testing.allocator;
    const sr: f64 = 48000.0;

    // 2-bar loop at 128 BPM
    {
        const dur = 2.0 * 4.0 * 60.0 / 128.0;
        const buf = try synthDrumLoop(gpa, sr, 128.0, dur, 0.0, true);
        defer gpa.free(buf);
        const res = try detect(gpa, buf, buf, sr);
        try testing.expectApproxEqAbs(@as(f64, 128.0), res.bpm, 0.5);
        try testing.expectEqual(@as(?u16, 2), res.bars);
    }

    // 8-bar loop at 140 BPM
    {
        const dur = 8.0 * 4.0 * 60.0 / 140.0;
        const buf = try synthDrumLoop(gpa, sr, 140.0, dur, 0.0, true);
        defer gpa.free(buf);
        const res = try detect(gpa, buf, buf, sr);
        try testing.expectApproxEqAbs(@as(f64, 140.0), res.bpm, 0.5);
        try testing.expectEqual(@as(?u16, 8), res.bars);
    }
}

test "tempo_detect: silence returns low confidence gracefully" {
    const gpa = testing.allocator;
    const buf = try gpa.alloc(f32, 48000 * 4);
    defer gpa.free(buf);
    @memset(buf, 0.0);

    const res = try detect(gpa, buf, buf, 48000.0);
    try testing.expect(res.confidence < 0.05);
    try testing.expectEqual(@as(?u16, null), res.bars);
}

test "tempo_detect: empty and very short buffers do not panic" {
    const gpa = testing.allocator;
    const empty: []const f32 = &.{};
    const r0 = try detect(gpa, empty, null, 48000.0);
    try testing.expectEqual(@as(f32, 0.0), r0.confidence);

    const tiny = [_]f32{ 0.1, -0.1, 0.05 };
    const r1 = try detect(gpa, &tiny, &tiny, 48000.0);
    try testing.expectEqual(@as(f32, 0.0), r1.confidence);
}
