//! Pure-Zig acoustic piano synthesizer (physical/modal string modeling).
//! - Inharmonic string partials f_n = n * f0 * sqrt(1 + B * n^2)
//! - Dual-string detuning (2 strings per unison) for warm beating
//! - Velocity-dependent harmonic brightness, hammer strike transient
//! - Two-stage decay (prompt sound + aftersound), damper release on noteOff
//! - Sustain pedal support, per-note stereo pan, stereo Schroeder-style reverb
//! - ScorePlayer for sample-accurate cross-block offline/WASAPI rendering
//! - LiveSynth: realtime WASAPI instrument for playing the virtual keyboard
//! Zero C files, zero libc.
const std = @import("std");
const model = @import("model.zig");

pub const OUT_RATE: u32 = 48000;
pub const MAX_TRACK_SLOTS: usize = 32;
const MAX_VOICES: usize = 64;
const PARTIALS: usize = 14;

pub fn midiToFreq(pitch: u8) f32 {
    const p: f64 = @floatFromInt(pitch);
    return @floatCast(440.0 * std.math.pow(f64, 2.0, (p - 69.0) / 12.0));
}

pub fn noteName(buf: []u8, pitch: u8) []const u8 {
    const names = [_][]const u8{ "C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B" };
    const pc: usize = pitch % 12;
    const octave: i32 = @as(i32, @intCast(pitch / 12)) - 1;
    return std.fmt.bufPrint(buf, "{s}{d}", .{ names[pc], octave }) catch "?";
}

/// Modal piano voice with exact-pitch phase accumulators (zero pitch drift)
/// and physically shaped harmonic rolloff: H1 fundamental is always dominant,
/// upper partials decay progressively faster, giving a warm, pure, in-tune piano tone.
const MAX_P: usize = 24;

// Phase-table sine lookup: exact period (2*pi), 2048 entries with linear
// interpolation. Replaces ~48 transcendental sin() calls per voice per sample
// with cheap table reads, making offline render / realtime playback tractable
// without changing the tonal character (max error < 1e-5).
const SIN_BITS: u5 = 11;
const SIN_SIZE: usize = @as(usize, 1) << SIN_BITS;
const SIN_MASK: u64 = SIN_SIZE - 1;
const SIN_SCALE: f64 = @as(f64, @floatFromInt(SIN_SIZE)) / (2.0 * std.math.pi);
const SIN_TABLE: [SIN_SIZE + 1]f32 = blk: {
    @setEvalBranchQuota(10000);
    var t: [SIN_SIZE + 1]f32 = undefined;
    for (0..SIN_SIZE + 1) |i| {
        t[i] = @floatCast(@sin(@as(f64, @floatFromInt(i)) * 2.0 * std.math.pi / @as(f64, SIN_SIZE)));
    }
    break :blk t;
};

inline fn fastSin(phase: f64) f32 {
    const p = phase * SIN_SCALE;
    const i: usize = (@as(u64, @intFromFloat(@floor(p))) & SIN_MASK);
    const frac: f32 = @floatCast(p - @floor(p));
    return SIN_TABLE[i] + (SIN_TABLE[i + 1] - SIN_TABLE[i]) * frac;
}

const ModalPartial = struct {
    phase: f64 = 0.0,
    step_rad: f64 = 0.0,
    amp: f32 = 0.0,
    decay_per_sample: f32 = 0.999,
    env: f32 = 1.0, // envelope of this partial (1.0 at t=0, decays exponentially)
};

const Voice = struct {
    active: bool = false,
    releasing: bool = false,
    being_stolen: bool = false,
    stolen_fade: f32 = 1.0,
    age: u64 = 0,
    pitch: u8 = 60,
    track_slot: u8 = 0,
    velocity: f32 = 0.8,

    partials: [MAX_P]ModalPartial = @splat(.{}),
    num_p: usize = 0,

    p2_phase: [MAX_P]f64 = @splat(0.0),
    p2_step: [MAX_P]f64 = @splat(0.0),

    attack_env: f32 = 0.0, // fast attack ramp 0 -> 1 over ~4-10ms
    attack_step: f32 = 0.01,
    release_level: f32 = 1.0,
    damper_mult: f32 = 0.999,

    // Soundboard warmth filter
    body_lp1: f32 = 0,
    body_lp2: f32 = 0,
    hp_x: f32 = 0,
    hp_y: f32 = 0,

    // Felt hammer initial attack transient (very short, ~4ms low-passed noise for keybed thump)
    hammer_env: f32 = 0,
    hammer_step: f32 = 0.99,
    hammer_lp: f32 = 0,
    seed: u32 = 12345,

    pan_l: f32 = 0.707,
    pan_r: f32 = 0.707,
    t_sec: f32 = 0,

    fn start(self: *Voice, pitch: u8, vel_in: f32, pan: f32, sr: f32, now: u64) void {
        self.* = .{};
        self.active = true;
        self.pitch = pitch;
        self.age = now;
        self.velocity = std.math.clamp(vel_in, 0.03, 1.0);

        const p_norm: f32 = (@as(f32, @floatFromInt(pitch)) - 60.0) / 36.0;
        const eff_pan = std.math.clamp(p_norm * 0.55 + pan, -0.85, 0.85);
        const theta = (eff_pan + 1.0) * 0.25 * std.math.pi;
        self.pan_l = @cos(theta);
        self.pan_r = @sin(theta);

        const f0: f64 = @as(f64, midiToFreq(pitch));
        const pf: f64 = @floatFromInt(pitch);

        // Real piano string inharmonicity B (~0.00005 in bass, ~0.0008 in treble)
        const B = 0.00004 + 0.00000014 * (pf - 30.0) * (pf - 30.0);
        const b_coef = std.math.clamp(B, 0.00004, 0.0018);

        // ---- Harmonic profile measured from the real recording, interpolated by register ----
        // Anchor profiles for H1..H12 (measured early sustain 15..90ms and 140..420ms):
        // Tenor (C4/E4): H2~0.85, H3~0.35, H4~0.30 (wooden body peak), H5~0.10, H6~0.07...
        // Mid   (A4-D5): H2~0.24, H3~0.12, H4~0.04, H5~0.02...
        // High  (E5+):   H2~0.14 (drops to ~0.06 above C6), H3~0.04...
        const h_anchors = [_][12]f32{
            // idx 0: pitch 40 (bass): rich low harmonics, H3/H4 prominent
            .{ 1.0, 1.35, 1.05, 0.68, 0.45, 0.32, 0.22, 0.14, 0.09, 0.06, 0.04, 0.025 },
            // idx 1: pitch 50 (D3): H2 strong, H3 moderate
            .{ 1.0, 1.10, 0.72, 0.42, 0.28, 0.18, 0.11, 0.07, 0.04, 0.025, 0.015, 0.01 },
            // idx 2: pitch 58 (A#3): transition
            .{ 1.0, 0.82, 0.42, 0.34, 0.14, 0.09, 0.055, 0.03, 0.018, 0.01, 0.006, 0.004 },
            // idx 3: pitch 62 (D4): measured tenor-like
            .{ 1.0, 0.55, 0.28, 0.25, 0.08, 0.05, 0.03, 0.018, 0.01, 0.006, 0.004, 0.002 },
            // idx 4: pitch 67 (G4): drop toward mid profile
            .{ 1.0, 0.30, 0.15, 0.09, 0.04, 0.025, 0.014, 0.008, 0.005, 0.003, 0.002, 0.001 },
            // idx 5: pitch 72 (C5): measured mid
            .{ 1.0, 0.25, 0.12, 0.045, 0.025, 0.015, 0.008, 0.004, 0.002, 0.001, 0.001, 0.001 },
            // idx 6: pitch 76 (E5): measured high-mid
            .{ 1.0, 0.16, 0.05, 0.025, 0.012, 0.006, 0.003, 0.002, 0.001, 0.001, 0.0, 0.0 },
            // idx 7: pitch 83 (B5): measured high
            .{ 1.0, 0.13, 0.035, 0.016, 0.007, 0.003, 0.001, 0.0, 0.0, 0.0, 0.0, 0.0 },
            // idx 8: pitch 88 (E6): very pure high piano string
            .{ 1.0, 0.085, 0.020, 0.008, 0.003, 0.001, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 },
        };
        const anchor_pitches = [_]f64{ 40, 50, 58, 62, 67, 72, 76, 83, 88 };

        // Velocity scaling: harder hits bring out more upper harmonics (especially H2..H5),
        // softer hits sound purer (closer to fundamental).
        const vel_factor = 0.55 + 0.95 * self.velocity; // 0.55..1.50
        // Extra damping of H2+ at very low velocities (mellow tone)
        const high_vel_bonus = std.math.pow(f64, @as(f64, self.velocity), 1.5);

        self.num_p = 0;
        for (0..MAX_P) |i| {
            const n: f64 = @floatFromInt(i + 1);
            const fn_hz = n * f0 * @sqrt(1.0 + b_coef * n * n);
            if (fn_hz > @as(f64, sr) * 0.42 or fn_hz > 9500.0) break;

            // Interpolate profile amplitude for harmonic (i+1 <= 12 from table; beyond 12 extrapolate 1/n^3)
            var base_amp: f32 = 0;
            if (i < 12) {
                if (pf <= anchor_pitches[0]) {
                    base_amp = h_anchors[0][i];
                } else if (pf >= anchor_pitches[anchor_pitches.len - 1]) {
                    base_amp = h_anchors[anchor_pitches.len - 1][i];
                } else {
                    var seg: usize = 0;
                    while (seg + 1 < anchor_pitches.len and anchor_pitches[seg + 1] <= pf) : (seg += 1) {}
                    const t = (pf - anchor_pitches[seg]) / (anchor_pitches[seg + 1] - anchor_pitches[seg]);
                    base_amp = h_anchors[seg][i] * @as(f32, @floatCast(1.0 - t)) + h_anchors[seg + 1][i] * @as(f32, @floatCast(t));
                }
            } else {
                base_amp = 0.004 / @as(f32, @floatCast((n - 10.0) * (n - 10.0)));
            }

            // Apply velocity-dependent harmonic emphasis (fundamental stays 1.0)
            const amp = if (i == 0) @as(f32, 1.0) else base_amp * @as(f32, @floatCast(std.math.clamp(vel_factor * (0.7 + 0.5 * high_vel_bonus), 0.35, 1.6)));

            // ---- Per-partial decay time constants (measured piano decay + natural H1 sustain) ----
            // Fundamental decay: treble short (~0.6s tau), tenor/mid long (~2.2-3.5s tau), bass long (~4s)
            const tau1: f64 = blk: {
                if (pf >= 84) break :blk 0.45 + 0.25 * @max(0.0, 1.0 - (pf - 84.0) / 8.0); // B5~0.55s, C6~0.45s
                if (pf >= 76) break :blk 0.6 + (84.0 - pf) * 0.08; // E5~1.24s
                if (pf >= 67) break :blk 1.3 + (76.0 - pf) * 0.18; // C5~2.02s, G4~2.9s
                if (pf >= 55) break :blk 2.9 + (67.0 - pf) * 0.09; // C4~3.53s
                break :blk 4.0;
            };
            // Upper harmonics decay MUCH faster than fundamental (in real piano strings high partials radiate away fast)
            const n_damp = 1.0 + 0.45 * (n - 1.0) * (1.0 + (pf - 60.0) * 0.008);
            const tau_n = @max(0.04, tau1 / @max(0.4, n_damp));
            const dec: f32 = @floatCast(@exp(-1.0 / (tau_n * @as(f64, sr))));

            self.partials[i] = .{
                .phase = @as(f64, @floatFromInt((i * 17 % 19))) * 0.17, // slight initial phase spread (natural multi-string phase)
                .step_rad = 2.0 * std.math.pi * fn_hz / @as(f64, sr),
                .amp = amp,
                .decay_per_sample = dec,
                .env = 1.0,
            };
            // Unison 2nd string: tiny detuning ~1.2 cents for warm acoustic shimmer (not chorus-y)
            const det_cents: f64 = 1.1;
            const f2 = fn_hz * std.math.pow(f64, 2.0, det_cents / 1200.0);
            self.p2_phase[i] = @as(f64, @floatFromInt((i * 11 % 13))) * 0.29;
            self.p2_step[i] = 2.0 * std.math.pi * f2 / @as(f64, sr);
            self.num_p += 1;
        }

        // Fast piano hammer attack: fundamental reaches 90% in ~6-10ms (4ms time constant)
        self.attack_env = 0.0;
        self.attack_step = @as(f32, @floatCast(1.0 - @exp(-1.0 / (0.0038 * @as(f64, sr)))));
        self.release_level = 1.0;
        // Damper felt cut-off: ~0.28s release time constant
        self.damper_mult = @floatCast(@exp(-1.0 / (0.36 * @as(f64, sr))));

        // Felt hammer contact sound: ~3ms low-pass noise burst (makes it sound struck, not bowed/synthesized)
        self.hammer_env = 1.0;
        self.hammer_step = @floatCast(@exp(-1.0 / (0.0035 * @as(f64, sr))));
        self.hammer_lp = 0.0;
    }

    fn noteOff(self: *Voice, _: f32) void {
        if (!self.active or self.releasing) return;
        self.releasing = true;
    }

    /// Advance envelope/phase state without rendering (used when seeking into the middle of a sustained note).
    fn advanceSilent(self: *Voice, frames: u64, sr: f32) void {
        if (!self.active or frames == 0) return;
        const nf: f64 = @floatFromInt(frames);
        for (self.partials[0..self.num_p], 0..) |*pt, i| {
            pt.env = @floatCast(@as(f64, pt.env) * std.math.pow(f64, pt.decay_per_sample, nf));
            pt.phase = @mod(pt.phase + pt.step_rad * nf, 6.283185307179586);
            self.p2_phase[i] = @mod(self.p2_phase[i] + self.p2_step[i] * nf, 6.283185307179586);
        }
        const rem_att = std.math.pow(f64, 1.0 - @as(f64, self.attack_step), nf);
        self.attack_env = @floatCast(1.0 - (1.0 - @as(f64, self.attack_env)) * rem_att);
        self.hammer_env = 0;
        self.t_sec += @as(f32, @floatCast(nf)) / sr;
    }

    inline fn sample(self: *Voice, _: f32) [2]f32 {
        if (!self.active) return .{ 0, 0 };

        // Advance attack ramp (0 -> 1 smoothly)
        self.attack_env += self.attack_step * (1.0 - self.attack_env);
        if (self.attack_env > 0.9999) self.attack_env = 1.0;

        var s: f32 = 0;
        for (self.partials[0..self.num_p], 0..) |*pt, i| {
            const s1 = fastSin(pt.phase) * (pt.env * pt.amp);
            const s2 = fastSin(self.p2_phase[i]) * (pt.env * pt.amp * 0.40);
            s += s1 + s2;

            pt.phase += pt.step_rad;
            if (pt.phase > 6.283185307179586) pt.phase -= 6.283185307179586;
            self.p2_phase[i] += self.p2_step[i];
            if (self.p2_phase[i] > 6.283185307179586) self.p2_phase[i] -= 6.283185307179586;
            pt.env *= pt.decay_per_sample;
        }

        // Felt hammer strike transient (high-cut filtered so it sounds like felt on wood, not a click)
        if (self.hammer_env > 0.01) {
            self.seed = self.seed *% 1664525 +% 1013904223;
            const rnd = (@as(f32, @floatFromInt(self.seed >> 8)) / 16777216.0) * 2.0 - 1.0;
            self.hammer_lp += 0.38 * (rnd - self.hammer_lp);
            s += self.hammer_lp * self.hammer_env * 0.035 * self.velocity;
            self.hammer_env *= self.hammer_step;
        }

        // Multiply by attack envelope
        s *= self.attack_env;

        if (self.releasing) {
            self.release_level *= self.damper_mult;
        }

        // Soundboard resonance: warm body around 200-800Hz (gentle shelving, not muffling)
        self.body_lp1 += 0.16 * (s - self.body_lp1);
        self.body_lp2 += 0.16 * (self.body_lp1 - self.body_lp2);
        const warm = s * 0.78 + self.body_lp2 * 0.30;

        // DC/sub-bass removal
        const y_hp = 0.999 * (self.hp_y + warm - self.hp_x);
        self.hp_x = warm;
        self.hp_y = y_hp;

        self.t_sec += 1.0 / 48000.0;
        if ((self.releasing and self.release_level < 0.0005) or self.t_sec > 25.0) {
            self.active = false;
            return .{ 0, 0 };
        }

        const g = self.release_level * self.velocity * 0.19 * self.stolen_fade;
        if (self.being_stolen) {
            self.stolen_fade -= 1.0 / 144.0;
            if (self.stolen_fade <= 0) {
                self.active = false;
                return .{ 0, 0 };
            }
        }
        return .{ y_hp * g * self.pan_l, y_hp * g * self.pan_r };
    }
};
// Stereo Schroeder/Freeverb-style reverb for concert hall piano ambience
const Comb = struct {
    buf: []f32,
    idx: usize = 0,
    feedback: f32 = 0.84,
    damp: f32 = 0.32,
    store: f32 = 0,
    fn init(alloc: std.mem.Allocator, size: usize, fb: f32) !Comb {
        const b = try alloc.alloc(f32, size);
        @memset(b, 0);
        return .{ .buf = b, .feedback = fb };
    }
    fn deinit(self: *Comb, alloc: std.mem.Allocator) void {
        alloc.free(self.buf);
        self.buf = &.{};
    }
    inline fn process(self: *Comb, x: f32) f32 {
        const out = self.buf[self.idx];
        self.store = out * (1.0 - self.damp) + self.store * self.damp;
        self.buf[self.idx] = x + self.store * self.feedback;
        self.idx += 1;
        if (self.idx >= self.buf.len) self.idx = 0;
        return out;
    }
    fn clear(self: *Comb) void {
        @memset(self.buf, 0);
        self.store = 0;
        self.idx = 0;
    }
};

const Allpass = struct {
    buf: []f32,
    idx: usize = 0,
    fn init(alloc: std.mem.Allocator, size: usize) !Allpass {
        const b = try alloc.alloc(f32, size);
        @memset(b, 0);
        return .{ .buf = b };
    }
    fn deinit(self: *Allpass, alloc: std.mem.Allocator) void {
        alloc.free(self.buf);
        self.buf = &.{};
    }
    inline fn process(self: *Allpass, x: f32) f32 {
        const b = self.buf[self.idx];
        const out = -x + b;
        self.buf[self.idx] = x + b * 0.5;
        self.idx += 1;
        if (self.idx >= self.buf.len) self.idx = 0;
        return out;
    }
    fn clear(self: *Allpass) void {
        @memset(self.buf, 0);
        self.idx = 0;
    }
};

const Reverb = struct {
    combs_l: [4]Comb = undefined,
    combs_r: [4]Comb = undefined,
    ap_l: [2]Allpass = undefined,
    ap_r: [2]Allpass = undefined,
    initialized: bool = false,

    pub fn init(alloc: std.mem.Allocator, sr: f32) !Reverb {
        var r = Reverb{};
        const sizes_l = [_]usize{ 1557, 1617, 1491, 1422 };
        const sizes_r = [_]usize{ 1579, 1649, 1513, 1451 };
        for (0..4) |i| {
            const sl: usize = @intFromFloat(@as(f32, @floatFromInt(sizes_l[i])) * sr / 44100.0);
            const sr_n: usize = @intFromFloat(@as(f32, @floatFromInt(sizes_r[i])) * sr / 44100.0);
            r.combs_l[i] = try Comb.init(alloc, sl, 0.86);
            r.combs_r[i] = try Comb.init(alloc, sr_n, 0.86);
        }
        const ap_sizes = [_]usize{ 225, 556 };
        for (0..2) |i| {
            const n: usize = @intFromFloat(@as(f32, @floatFromInt(ap_sizes[i])) * sr / 44100.0);
            r.ap_l[i] = try Allpass.init(alloc, n);
            r.ap_r[i] = try Allpass.init(alloc, n + 23);
        }
        r.initialized = true;
        return r;
    }

    pub fn deinit(self: *Reverb, alloc: std.mem.Allocator) void {
        if (!self.initialized) return;
        for (0..4) |i| {
            self.combs_l[i].deinit(alloc);
            self.combs_r[i].deinit(alloc);
        }
        for (0..2) |i| {
            self.ap_l[i].deinit(alloc);
            self.ap_r[i].deinit(alloc);
        }
        self.initialized = false;
    }

    pub fn clear(self: *Reverb) void {
        for (0..4) |i| {
            self.combs_l[i].clear();
            self.combs_r[i].clear();
        }
        for (0..2) |i| {
            self.ap_l[i].clear();
            self.ap_r[i].clear();
        }
    }

    inline fn process(self: *Reverb, xl: f32, xr: f32) [2]f32 {
        const x = (xl + xr) * 0.5 * 0.22;
        var yl: f32 = 0;
        var yr: f32 = 0;
        for (0..4) |i| {
            yl += self.combs_l[i].process(x);
            yr += self.combs_r[i].process(x);
        }
        yl = self.ap_l[1].process(self.ap_l[0].process(yl));
        yr = self.ap_r[1].process(self.ap_r[0].process(yr));
        return .{ yl, yr };
    }
};

pub const Engine = struct {
    alloc: std.mem.Allocator,
    sample_rate: f32 = OUT_RATE,
    voices: [MAX_VOICES]Voice = @splat(.{}),
    voice_counter: u64 = 0,
    sustain: bool = false,
    reverbs: [MAX_TRACK_SLOTS]Reverb = undefined,
    reverb_active: [MAX_TRACK_SLOTS]bool = @splat(false),
    reverb_mix: f32 = 0.16,
    sustain_released: [128]bool = @splat(false),
    track_gains: [MAX_TRACK_SLOTS]std.atomic.Value(f32) = undefined,
    track_fade_current: [MAX_TRACK_SLOTS]f32 = @splat(1.0),

    pub fn init(alloc: std.mem.Allocator, sample_rate: u32) !Engine {
        var e = Engine{
            .alloc = alloc,
            .sample_rate = @floatFromInt(sample_rate),
        };
        for (&e.reverbs) |*rv| rv.* = try Reverb.init(alloc, @floatFromInt(sample_rate));
        for (&e.track_gains) |*tg| tg.* = std.atomic.Value(f32).init(1.0);
        return e;
    }

    pub fn deinit(self: *Engine) void {
        for (&self.reverbs) |*rv| rv.deinit(self.alloc);
    }

    pub fn reset(self: *Engine) void {
        for (&self.voices) |*v| v.* = .{};
        self.sustain = false;
        for (&self.reverbs) |*rv| rv.clear();
        self.reverb_active = @splat(false);
    }

    fn findSlot(self: *Engine, pitch: u8, track_slot: u8) usize {
        // Prefer retriggering an existing same-pitch voice ON THE SAME TRACK (never steal across tracks)
        for (&self.voices, 0..) |*v, i| {
            if (v.active and v.pitch == pitch and v.track_slot == track_slot and !v.releasing and !v.being_stolen) return i;
        }
        for (&self.voices, 0..) |*v, i| {
            if (!v.active) return i;
        }
        // Steal oldest releasing voice first, otherwise oldest overall
        var best: usize = 0;
        var best_age: u64 = std.math.maxInt(u64);
        for (&self.voices, 0..) |*v, i| {
            if (v.being_stolen) continue;
            if (v.releasing and v.age < best_age) {
                best_age = v.age;
                best = i;
            }
        }
        if (best_age != std.math.maxInt(u64)) return best;
        best_age = std.math.maxInt(u64);
        for (&self.voices, 0..) |*v, i| {
            if (!v.being_stolen and v.age < best_age) {
                best_age = v.age;
                best = i;
            }
        }
        return best;
    }

    pub fn noteOnTrack(self: *Engine, track_slot: u8, pitch: u8, velocity: u8, extra_pan: f32) void {
        if (pitch > 127 or track_slot >= MAX_TRACK_SLOTS) return;
        self.sustain_released[pitch] = false;
        const idx = self.findSlot(pitch, track_slot);
        const vel = std.math.clamp(@as(f32, @floatFromInt(velocity)) / 127.0, 0.05, 1.0);
        self.voice_counter +%= 1;
        self.voices[idx].start(pitch, vel, extra_pan, self.sample_rate, self.voice_counter);
        self.voices[idx].track_slot = track_slot;
        self.reverb_active[track_slot] = true;
    }

    pub fn noteOn(self: *Engine, pitch: u8, velocity: u8, extra_pan: f32) void {
        self.noteOnTrack(0, pitch, velocity, extra_pan);
    }

    pub fn noteOffTrack(self: *Engine, track_slot: u8, pitch: u8) void {
        if (self.sustain) {
            self.sustain_released[pitch] = true;
            return;
        }
        for (&self.voices) |*v| {
            if (v.active and v.pitch == pitch and v.track_slot == track_slot and !v.being_stolen) {
                v.noteOff(self.sample_rate);
            }
        }
    }

    pub fn noteOff(self: *Engine, pitch: u8) void {
        if (self.sustain) {
            self.sustain_released[pitch] = true;
            return;
        }
        for (&self.voices) |*v| {
            if (v.active and v.pitch == pitch and !v.being_stolen) {
                v.noteOff(self.sample_rate);
            }
        }
    }

    pub fn setSustain(self: *Engine, on: bool) void {
        const was = self.sustain;
        self.sustain = on;
        if (was and !on) {
            for (&self.voices) |*v| {
                if (v.active and self.sustain_released[v.pitch]) {
                    v.noteOff(self.sample_rate);
                }
            }
            self.sustain_released = @splat(false);
        }
    }

    pub fn allNotesOff(self: *Engine) void {
        self.sustain = false;
        self.sustain_released = @splat(false);
        for (&self.voices) |*v| {
            if (v.active) v.noteOff(self.sample_rate);
        }
    }

    pub fn renderAdd(self: *Engine, out: []f32) void {
        const frames = out.len / 2;
        const wet = self.reverb_mix;
        const dry = 1.0 - wet * 0.5;

        // Snapshot target gains once per block, and immediately clear reverb of any muted track
        // so no lingering reverb tail can ever mask another track (or the reference audio).
        var targets: [MAX_TRACK_SLOTS]f32 = undefined;
        for (0..MAX_TRACK_SLOTS) |ts| {
            const target = self.track_gains[ts].load(.seq_cst);
            targets[ts] = target;
            if (target <= 0.0005) {
                self.reverbs[ts].clear();
                self.reverb_active[ts] = false;
            }
        }

        for (0..frames) |i| {
            // Smooth per-track gain fades (~5ms time constant) so mute/unmute never clicks
            var t_gains: [MAX_TRACK_SLOTS]f32 = undefined;
            for (0..MAX_TRACK_SLOTS) |ts| {
                const cur = self.track_fade_current[ts];
                const next = if (@abs(targets[ts] - cur) < 0.0001) targets[ts] else cur + (targets[ts] - cur) * 0.0018;
                self.track_fade_current[ts] = next;
                t_gains[ts] = next;
            }
            // Sum voices per track into that track's own reverb channel
            var ch_l: [MAX_TRACK_SLOTS]f32 = @splat(0);
            var ch_r: [MAX_TRACK_SLOTS]f32 = @splat(0);
            for (&self.voices) |*v| {
                if (!v.active) continue;
                const ts = v.track_slot;
                const tg = t_gains[ts];
                if (tg < 0.0001) continue;
                const s = v.sample(self.sample_rate);
                ch_l[ts] += s[0] * tg;
                ch_r[ts] += s[1] * tg;
            }
            var ol: f32 = 0;
            var or_: f32 = 0;
            for (0..MAX_TRACK_SLOTS) |ts| {
                const l = ch_l[ts];
                const r = ch_r[ts];
                if (targets[ts] <= 0.0005) continue;
                if (l != 0 or r != 0) self.reverb_active[ts] = true;
                var wl: f32 = 0;
                var wr: f32 = 0;
                if (self.reverb_active[ts]) {
                    const rv = self.reverbs[ts].process(l, r);
                    wl = rv[0];
                    wr = rv[1];
                    // Deactivate once tail has decayed and nothing is feeding it
                    if (l == 0 and r == 0 and @abs(wl) < 0.000001 and @abs(wr) < 0.000001) {
                        self.reverb_active[ts] = false;
                        self.reverbs[ts].clear();
                    }
                }
                ol += l * dry + wl * wet;
                or_ += r * dry + wr * wet;
            }
            out[i * 2] += ol;
            out[i * 2 + 1] += or_;
        }
    }
};

// Patch noteOff in Engine to respect sustain pedal via sustain_released:
// (We use noteOffPedalAware in ScorePlayer/LiveSynth for note releases.)

const ScheduledEvent = struct {
    frame: u64, // absolute frame index at 48kHz
    kind: enum(u8) { note_off = 0, note_on = 1 },
    pitch: u8,
    velocity: u8 = 100,
    pan: f32 = 0,
    track_idx: u8 = 0,
};

/// Sample-accurate piano score player that keeps synthesis & reverb tails
/// continuous across arbitrary render blocks. Used by both offline WAV export
/// and WASAPI playback.
pub const ScorePlayer = struct {
    alloc: std.mem.Allocator,
    engine: Engine,
    events: std.ArrayListUnmanaged(ScheduledEvent) = .empty,
    next_idx: usize = 0,
    cursor_frame: u64 = 0,
    valid_position: bool = false,
    active_pedal: bool = false,

    pub fn init(alloc: std.mem.Allocator) !ScorePlayer {
        return .{ .alloc = alloc, .engine = try Engine.init(alloc, OUT_RATE) };
    }

    pub fn deinit(self: *ScorePlayer) void {
        self.events.deinit(self.alloc);
        self.engine.deinit();
    }

    fn cmpEvent(_: void, a: ScheduledEvent, b: ScheduledEvent) bool {
        if (a.frame != b.frame) return a.frame < b.frame;
        // At the same sample: sustain-off first, then note_off, then note_on
        return @intFromEnum(a.kind) < @intFromEnum(b.kind);
    }

    pub fn buildFromProject(self: *ScorePlayer, proj: *const model.Project) !void {
        self.events.clearRetainingCapacity();
        const spb = proj.secondsPerBeat();
        // Include ALL piano tracks; mute/solo/volume are applied LIVE per block via track_gains.
        for (proj.tracks.items, 0..) |t, ti| {
            if (t.kind != .piano) continue;
            const slot: u8 = @intCast(@min(ti, MAX_TRACK_SLOTS - 1));
            const pan = std.math.clamp(t.pan, -0.8, 0.8);
            for (t.clips.items) |cl| {
                const clip_end_beats = cl.length;
                for (cl.notes.items) |n| {
                    if (n.muted or n.length <= 0) continue;
                    const rel_start = n.start;
                    const rel_end = @min(n.start + n.length, clip_end_beats);
                    if (rel_start >= clip_end_beats) continue;
                    const abs_start_sec = (cl.start + rel_start) * spb;
                    const abs_end_sec = (cl.start + rel_end) * spb;
                    const f_on: u64 = @intFromFloat(@round(abs_start_sec * OUT_RATE));
                    const f_off: u64 = @intFromFloat(@round(abs_end_sec * OUT_RATE));
                    try self.events.append(self.alloc, .{ .frame = f_on, .kind = .note_on, .pitch = n.pitch, .velocity = n.velocity, .pan = pan, .track_idx = slot });
                    if (f_off > f_on) {
                        try self.events.append(self.alloc, .{ .frame = f_off, .kind = .note_off, .pitch = n.pitch, .track_idx = slot });
                    }
                }
            }
        }
        std.sort.heap(ScheduledEvent, self.events.items, {}, cmpEvent);
        for (&self.engine.track_fade_current) |*fc| fc.* = 1.0;
        self.valid_position = false;
    }

    /// Rebuild the event list after a live project edit while keeping the playhead
    /// position, sustained voices and per-track mute/unmute fades continuous.
    pub fn refreshFromProject(self: *ScorePlayer, proj: *const model.Project) !void {
        const saved_frame = self.cursor_frame;
        const saved_valid = self.valid_position;
        var fades: [MAX_TRACK_SLOTS]f32 = undefined;
        for (0..MAX_TRACK_SLOTS) |i| fades[i] = self.engine.track_fade_current[i];
        try self.buildFromProject(proj);
        for (0..MAX_TRACK_SLOTS) |i| self.engine.track_fade_current[i] = fades[i];
        if (saved_valid) {
            self.seekToFrame(saved_frame);
        }
    }

    /// Seek to an absolute sample frame while preserving notes that started before `target_frame`
    /// and are still sounding (note_off after target_frame). Their envelopes are advanced to the
    /// exact elapsed sustain level so seeking into a melody never drops sustained notes.
    fn seekToFrame(self: *ScorePlayer, target_frame: u64) void {
        self.engine.reset();
        self.engine.sustain = false;
        self.cursor_frame = target_frame;
        // If all events are before target_frame, stay at the end instead of replaying them
        self.next_idx = self.events.items.len;

        // Track the latest unclosed note_on for each (track_slot, pitch)
        var open_on: [MAX_TRACK_SLOTS * 128]usize = @splat(std.math.maxInt(usize));
        for (self.events.items, 0..) |ev, idx| {
            if (ev.frame >= target_frame) {
                self.next_idx = idx;
                break;
            }
            const key: usize = @as(usize, ev.track_idx) * 128 + ev.pitch;
            if (ev.kind == .note_on) {
                open_on[key] = idx;
            } else {
                open_on[key] = std.math.maxInt(usize);
            }
        }
        // Any note_on still open after scanning all events before target_frame has its note_off >= target_frame
        for (0..MAX_TRACK_SLOTS * 128) |key| {
            const on_idx = open_on[key];
            if (on_idx == std.math.maxInt(usize)) continue;
            const on_ev = self.events.items[on_idx];
            self.engine.noteOnTrack(on_ev.track_idx, on_ev.pitch, on_ev.velocity, on_ev.pan);
            for (&self.engine.voices) |*v| {
                if (v.active and v.age == self.engine.voice_counter and v.track_slot == on_ev.track_idx and v.pitch == on_ev.pitch) {
                    v.advanceSilent(target_frame - on_ev.frame, self.engine.sample_rate);
                    break;
                }
            }
        }
        self.valid_position = true;
    }

    pub fn renderBlockAbs(self: *ScorePlayer, start_sec: f64, out: []f32) void {
        const total_frames: usize = out.len / 2;
        const block_start_frame: u64 = @intFromFloat(@max(0, @round(start_sec * OUT_RATE)));

        if (!self.valid_position or block_start_frame != self.cursor_frame) {
            // Seek / discontinuity: reset and recover notes currently sustained at the target position
            self.seekToFrame(block_start_frame);
        }

        var rendered: usize = 0;
        while (rendered < total_frames) {
            const cur_abs = block_start_frame + rendered;
            // Dispatch all events scheduled at or before cur_abs
            while (self.next_idx < self.events.items.len and self.events.items[self.next_idx].frame <= cur_abs) : (self.next_idx += 1) {
                const ev = self.events.items[self.next_idx];
                switch (ev.kind) {
                    .note_on => self.engine.noteOnTrack(ev.track_idx, ev.pitch, ev.velocity, ev.pan),
                    .note_off => self.engine.noteOffTrack(ev.track_idx, ev.pitch),
                }
            }
            // Determine how many frames until next event
            var span: usize = total_frames - rendered;
            if (self.next_idx < self.events.items.len) {
                const nf = self.events.items[self.next_idx].frame;
                if (nf > cur_abs) {
                    const delta: usize = @intCast(@min(@as(u64, span), nf - cur_abs));
                    span = delta;
                }
            }
            if (span == 0) continue;
            self.engine.renderAdd(out[rendered * 2 .. (rendered + span) * 2]);
            rendered += span;
        }
        self.cursor_frame = block_start_frame + total_frames;
    }
};

/// Live instrument for virtual keyboard / computer keyboard / MIDI audition.
/// Thread-safe via Win32 SRWLOCK: UI thread pushes note events, audio thread renders.
pub const LiveSynth = struct {
    alloc: std.mem.Allocator,
    engine: Engine,
    lock: usize = 0, // SRWLOCK
    thread_handle: ?*anyopaque = null,
    stop_flag: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(false),
    preview_seconds: f32 = 0, // auto-release demo notes if desired

    extern "kernel32" fn AcquireSRWLockExclusive(lock: *usize) callconv(.winapi) void;
    extern "kernel32" fn ReleaseSRWLockExclusive(lock: *usize) callconv(.winapi) void;
    extern "kernel32" fn CreateThread(attrs: ?*anyopaque, stack: usize, start: *const fn (?*anyopaque) callconv(.winapi) u32, param: ?*anyopaque, flags: u32, tid: ?*u32) ?*anyopaque;
    extern "kernel32" fn WaitForSingleObjectEx(h: ?*anyopaque, ms: u32, alertable: i32) u32;
    
    extern "user32" fn MessageBeep(kind: u32) i32;

    pub fn init(alloc: std.mem.Allocator) !LiveSynth {
        return .{ .alloc = alloc, .engine = try Engine.init(alloc, OUT_RATE) };
    }

    pub fn deinit(self: *LiveSynth) void {
        self.stopAudio();
        self.engine.deinit();
    }

    pub fn noteOn(self: *LiveSynth, pitch: u8, velocity: u8) void {
        if (pitch > 127) return;
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        if (self.engine.sustain_released[pitch]) self.engine.sustain_released[pitch] = false;
        self.engine.noteOn(pitch, velocity, 0);
    }

    pub fn noteOff(self: *LiveSynth, pitch: u8) void {
        if (pitch > 127) return;
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        self.engine.noteOff(pitch);
    }

    pub fn setSustain(self: *LiveSynth, on: bool) void {
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        self.engine.setSustain(on);
    }

    pub fn panic(self: *LiveSynth) void {
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        self.engine.allNotesOff();
    }

    /// Render `frames` stereo frames into out (additive).
    pub fn renderAdd(self: *LiveSynth, out: []f32) void {
        AcquireSRWLockExclusive(&self.lock);
        defer ReleaseSRWLockExclusive(&self.lock);
        self.engine.renderAdd(out);
    }

    pub fn startAudio(self: *LiveSynth) !void {
        if (self.running.load(.seq_cst)) return;
        self.stop_flag.store(false, .seq_cst);
        self.running.store(true, .seq_cst);
        const h = CreateThread(null, 0, liveThreadMain, self, 0, null) orelse {
            self.running.store(false, .seq_cst);
            return error.ThreadFailed;
        };
        self.thread_handle = h;
    }

    pub fn stopAudio(self: *LiveSynth) void {
        if (self.thread_handle) |h| {
            self.stop_flag.store(true, .seq_cst);
            _ = WaitForSingleObjectEx(h, 2000, 0);
            _ = CloseHandle(h);
            self.thread_handle = null;
        }
        self.running.store(false, .seq_cst);
        self.panic();
    }

    fn liveThreadMain(param: ?*anyopaque) callconv(.winapi) u32 {
        const self: *LiveSynth = @ptrCast(@alignCast(param.?));
        runLiveWasapi(self) catch {};
        self.running.store(false, .seq_cst);
        return 0;
    }
};

const GUID = extern struct { d1: u32, d2: u16, d3: u16, d4: [8]u8 };
fn guid(d1: u32, d2: u16, d3: u16, d4: [8]u8) GUID {
    return .{ .d1 = d1, .d2 = d2, .d3 = d3, .d4 = d4 };
}
const CLSID_MMDeviceEnumerator = guid(0xbcde0395, 0xe52f, 0x467c, .{ 0x8e, 0x3d, 0xc4, 0x57, 0x92, 0x91, 0x69, 0x2e });
const IID_IMMDeviceEnumerator = guid(0xa95664d2, 0x9614, 0x4f35, .{ 0xa7, 0x46, 0xde, 0x8d, 0xb6, 0x36, 0x17, 0xe6 });
const IID_IAudioClient = guid(0x1cb9ad4c, 0xdbfa, 0x4c32, .{ 0xb1, 0x78, 0xc2, 0xf5, 0x68, 0xa7, 0x03, 0xb2 });
const IID_IAudioRenderClient = guid(0xf294acfc, 0x3146, 0x4483, .{ 0xa7, 0xbf, 0xad, 0xdc, 0xa7, 0xc2, 0x60, 0xe2 });

const WAVEFORMATEX = extern struct {
    wFormatTag: u16,
    nChannels: u16,
    nSamplesPerSec: u32,
    nAvgBytesPerSec: u32,
    nBlockAlign: u16,
    wBitsPerSample: u16,
    cbSize: u16,
};

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, coinit: u32) callconv(.winapi) i32;
extern "ole32" fn CoCreateInstance(clsid: *const GUID, outer: ?*anyopaque, clsctx: u32, iid: *const GUID, out: *?*anyopaque) callconv(.winapi) i32;
extern "kernel32" fn CreateEventW(sa: ?*anyopaque, manual: i32, initial: i32, name: ?[*:0]const u16) ?*anyopaque;
extern "kernel32" fn CloseHandle(h: ?*anyopaque) i32;
extern "kernel32" fn WaitForSingleObject(h: ?*anyopaque, ms: u32) u32;

fn fnPtr(comptime T: type, addr: usize) T {
    return @ptrFromInt(addr);
}
fn fnAddr(obj: *anyopaque, slot: usize) usize {
    const vtbl: *const [*]const usize = @ptrCast(@alignCast(obj));
    return vtbl.*[slot];
}
fn vcall(obj: *anyopaque, slot: usize, args: anytype) i32 {
    const a = args;
    if (comptime a.len == 0) {
        const f = fnPtr(*const fn (*anyopaque) callconv(.winapi) i32, fnAddr(obj, slot));
        return f(obj);
    } else if (comptime a.len == 1) {
        const f = fnPtr(*const fn (*anyopaque, @TypeOf(a[0])) callconv(.winapi) i32, fnAddr(obj, slot));
        return f(obj, a[0]);
    } else if (comptime a.len == 2) {
        const f = fnPtr(*const fn (*anyopaque, @TypeOf(a[0]), @TypeOf(a[1])) callconv(.winapi) i32, fnAddr(obj, slot));
        return f(obj, a[0], a[1]);
    } else if (comptime a.len == 3) {
        const f = fnPtr(*const fn (*anyopaque, @TypeOf(a[0]), @TypeOf(a[1]), @TypeOf(a[2])) callconv(.winapi) i32, fnAddr(obj, slot));
        return f(obj, a[0], a[1], a[2]);
    } else if (comptime a.len == 4) {
        const f = fnPtr(*const fn (*anyopaque, @TypeOf(a[0]), @TypeOf(a[1]), @TypeOf(a[2]), @TypeOf(a[3])) callconv(.winapi) i32, fnAddr(obj, slot));
        return f(obj, a[0], a[1], a[2], a[3]);
    } else {
        const f = fnPtr(*const fn (*anyopaque, @TypeOf(a[0]), @TypeOf(a[1]), @TypeOf(a[2]), @TypeOf(a[3]), @TypeOf(a[4]), @TypeOf(a[5])) callconv(.winapi) i32, fnAddr(obj, slot));
        return f(obj, a[0], a[1], a[2], a[3], a[4], a[5]);
    }
}
fn releaseCom(obj: ?*anyopaque) void {
    if (obj) |o| {
        const vtbl: *const [*]const usize = @ptrCast(@alignCast(o));
        const f: *const fn (*anyopaque) callconv(.winapi) u32 = fnPtr(*const fn (*anyopaque) callconv(.winapi) u32, vtbl.*[2]);
        _ = f(o);
    }
}

fn runLiveWasapi(self: *LiveSynth) !void {
    _ = CoInitializeEx(null, 0x2);
    var enum_p: ?*anyopaque = null;
    if (CoCreateInstance(&CLSID_MMDeviceEnumerator, null, 0x17, &IID_IMMDeviceEnumerator, &enum_p) < 0 or enum_p == null) return error.NoDeviceEnum;
    defer releaseCom(enum_p);
    var dev_p: ?*anyopaque = null;
    if (vcall(enum_p.?, 4, .{ @as(u32, 0), @as(u32, 1), &dev_p }) < 0 or dev_p == null) return error.NoDevice;
    defer releaseCom(dev_p);
    var ac_p: ?*anyopaque = null;
    if (vcall(dev_p.?, 3, .{ &IID_IAudioClient, @as(u32, 0x17), @as(?*anyopaque, null), &ac_p }) < 0 or ac_p == null) return error.ActivateFailed;
    defer releaseCom(ac_p);
    const ac = ac_p.?;

    var wfx = WAVEFORMATEX{ .wFormatTag = 3, .nChannels = 2, .nSamplesPerSec = OUT_RATE, .nAvgBytesPerSec = OUT_RATE * 8, .nBlockAlign = 8, .wBitsPerSample = 32, .cbSize = 0 };
    if (vcall(ac, 3, .{ @as(u32, 0), @as(u32, 0x00040000), @as(i64, 2_000_000), @as(i64, 0), &wfx, @as(?*const GUID, null) }) < 0) return error.WasapiInitFailed;
    const ev = CreateEventW(null, 0, 0, null) orelse return error.EventFailed;
    defer _ = CloseHandle(ev);
    _ = vcall(ac, 13, .{ev});

    var rc_p: ?*anyopaque = null;
    if (vcall(ac, 14, .{ &IID_IAudioRenderClient, &rc_p }) < 0 or rc_p == null) return error.RenderClientFailed;
    defer releaseCom(rc_p);
    const rc = rc_p.?;

    var buf_size: u32 = 0;
    _ = vcall(ac, 4, .{&buf_size});
    if (buf_size == 0) buf_size = 4800;

    const chunk: u32 = buf_size;
    const scratch = try self.alloc.alloc(f32, chunk * 2);
    defer self.alloc.free(scratch);

    // Prefill half buffer
    {
        var ptr: [*]u8 = undefined;
        _ = vcall(rc, 3, .{ chunk / 2, &ptr });
        @memset(@as([*]f32, @ptrCast(@alignCast(ptr)))[0 .. (chunk / 2) * 2], 0);
        _ = vcall(rc, 4, .{ chunk / 2, @as(u32, 0) });
    }
    _ = vcall(ac, 10, .{});
    defer _ = vcall(ac, 11, .{});

    while (!self.stop_flag.load(.seq_cst)) {
        const w = WaitForSingleObject(ev, 200);
        if (w != 0) continue;
        var pad: u32 = 0;
        _ = vcall(ac, 6, .{&pad});
        const avail = buf_size -| pad;
        if (avail == 0 or avail > chunk) continue;
        @memset(scratch[0 .. avail * 2], 0);
        self.renderAdd(scratch[0 .. avail * 2]);
        var out_ptr: [*]u8 = undefined;
        if (vcall(rc, 3, .{ avail, &out_ptr }) < 0) break;
        const dst: [*]f32 = @ptrCast(@alignCast(out_ptr));
        @memcpy(dst[0 .. avail * 2], scratch[0 .. avail * 2]);
        _ = vcall(rc, 4, .{ avail, @as(u32, 0) });
    }
}

/// Fill a piano clip with a pleasant C-major canon-inspired arpeggio + melody.
pub fn fillDemoProgression(proj: *model.Project, clip: *model.Clip) void {
    clip.notes.clearRetainingCapacity();
    const alloc = proj.alloc();
    // 4-bar chord progression: C - G/B - Am - Fmaj7 (2 bars each = 8 bars total, 32 beats)
    const chords = [_][4]u8{
        .{ 48, 60, 64, 67 }, // C: C3 E4 G4
        .{ 43, 59, 62, 67 }, // G/B: G2 B3 D4 G4
        .{ 45, 60, 64, 69 }, // Am: A2 C4 E4 A4
        .{ 41, 57, 60, 65 }, // Fmaj7: F2 A3 C4 F4
    };
    const melody = [_][8]u8{
        .{ 76, 79, 84, 79, 76, 72, 74, 76 }, // E5 G5 C6 G5 E5 C5 D5 E5
        .{ 74, 79, 83, 79, 74, 71, 74, 76 }, // D5 G5 B5 ...
        .{ 76, 72, 69, 72, 76, 81, 79, 76 }, // E5 C5 A4 ...
        .{ 72, 69, 65, 69, 72, 77, 76, 72 }, // C5 A4 F4 ...
    };
    var beat: f64 = 0;
    for (chords, 0..) |ch, ci| {
        // Left hand bass + broken chords (8 eighth notes per 2-beat group, 4 groups = 8 beats per chord)
        const bass: f64 = 0;
        clip.notes.append(alloc, .{ .pitch = ch[0], .start = beat + bass, .length = 1.5, .velocity = 72 }) catch {};
        clip.notes.append(alloc, .{ .pitch = ch[0] + 7, .start = beat + bass + 1.0, .length = 1.0, .velocity = 64 }) catch {};
        // Right hand arpeggio eighth notes
        const arp = [_]u8{ ch[1], ch[2], ch[3], ch[2], ch[1], ch[2], ch[3], ch[2] };
        for (0..8) |step| {
            const t = beat + @as(f64, @floatFromInt(step)) * 0.5;
            clip.notes.append(alloc, .{ .pitch = arp[step], .start = t, .length = 0.9, .velocity = @intCast(78 + (step % 3) * 6) }) catch {};
        }
        // Melody quarter/eighth notes on top
        for (0..8) |mi| {
            const t = beat + @as(f64, @floatFromInt(mi)) * 1.0;
            if (t >= beat + 8.0) break;
            clip.notes.append(alloc, .{ .pitch = melody[ci][mi], .start = t, .length = 0.95, .velocity = @intCast(96 + (mi % 2) * 10) }) catch {};
        }
        beat += 8.0;
    }
    // Final cadence chord
    const last_notes = [_]u8{ 36, 48, 60, 64, 67, 72 };
    for (last_notes) |p| {
        clip.notes.append(alloc, .{ .pitch = p, .start = 32, .length = 4.0, .velocity = 92 }) catch {};
    }
    clip.length = 36;
}

test "piano synthesizer produces audible, finite, decaying sound" {
    const alloc = std.testing.allocator;
    var eng = try Engine.init(alloc, OUT_RATE);
    defer eng.deinit();
    eng.noteOn(60, 110, 0);
    const n = OUT_RATE;
    const buf = try alloc.alloc(f32, n * 2);
    defer alloc.free(buf);
    @memset(buf, 0);
    eng.renderAdd(buf[0 .. OUT_RATE / 2 * 2]);
    var peak: f32 = 0;
    for (buf[0 .. OUT_RATE / 2 * 2]) |v| {
        try std.testing.expect(!std.math.isNan(v) and !std.math.isInf(v));
        if (@abs(v) > peak) peak = @abs(v);
    }
    try std.testing.expect(peak > 0.02);

    eng.noteOff(60);
    // Advance ~4 seconds after release -> damper should bring sound near silence
    for (0..4) |_| {
        @memset(buf, 0);
        eng.renderAdd(buf);
    }
    var tail_peak: f32 = 0;
    for (buf) |v| if (@abs(v) > tail_peak) {
        tail_peak = @abs(v);
    };
    try std.testing.expect(tail_peak < peak * 0.15);
}
















