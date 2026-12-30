//! Pure-Zig Ogg Vorbis (Vorbis I) decoder.
//! Implements Ogg page/lacing demuxing, Vorbis I identification/comment/setup headers,
//! Huffman codebooks (VQ lookup types 1 & 2), floor type 1, residue types 0/1/2,
//! channel coupling, inverse MDCT and overlap-add with granule-position trimming.
//! 100% Zig. Zero C files, zero libc.
//! Algorithm reference: Xiph.Org Vorbis I specification and libvorbis,
//! and Sean Barrett's public-domain/MIT stb_vorbis decoder design.
const std = @import("std");

pub const VorbisError = error{
    InvalidOgg,
    MissingCapturePattern,
    InvalidStreamVersion,
    InvalidGranule,
    UnexpectedEof,
    InvalidHeader,
    UnsupportedFeature,
    InvalidSetup,
    InvalidStream,
    OutOfMemory,
};

const FAST_HUFFMAN_LENGTH: u32 = 10;
const FAST_HUFFMAN_TABLE_SIZE: usize = 1 << FAST_HUFFMAN_LENGTH;
const FAST_HUFFMAN_TABLE_MASK: u32 = FAST_HUFFMAN_TABLE_SIZE - 1;
const NO_CODE: u8 = 255;
const EOP: i32 = -1;
const INVALID_BITS: i32 = -1;
const MAX_CHANNELS: usize = 16;

const PAGEFLAG_CONTINUED: u8 = 1;
const PAGEFLAG_FIRST: u8 = 2;
const PAGEFLAG_LAST: u8 = 4;

pub const Decoded = struct {
    samples: []f32, // interleaved f32
    frames: usize,
    sample_rate: u32,
    channels: u32,
};

fn ilog(n: i32) u5 {
    if (n <= 0) return 0;
    return @intCast(32 - @clz(@as(u32, @intCast(n))));
}

fn float32Unpack(x: u32) f32 {
    const mantissa: f64 = @floatFromInt(x & 0x1fffff);
    const sign = (x & 0x80000000) != 0;
    const exp: i32 = @intCast((x & 0x7fe00000) >> 21);
    const e = exp - 788;
    const scale: f64 = @bitCast(@as(u64, @intCast(e + 1023)) << 52);
    const val = (if (sign) -mantissa else mantissa) * scale;
    return @floatCast(val);
}

fn lookup1Values(entries: usize, dim: usize) ?usize {
    if (dim == 0 or entries == 0) return null;
    if (dim >= 31) return 1;
    const entriesd: f64 = @floatFromInt(entries);
    const dimd: f64 = @floatFromInt(dim);
    var r: i64 = @intFromFloat(@floor(@exp(@log(entriesd) / dimd)));
    if (r < 1) r = 1;
    if (@floor(std.math.pow(f64, @floatFromInt(r + 1), dimd)) <= entriesd) r += 1;
    if (std.math.pow(f64, @floatFromInt(r + 1), dimd) <= entriesd) return null;
    if (@floor(std.math.pow(f64, @floatFromInt(r), dimd)) > entriesd) return null;
    return @intCast(r);
}

fn bitReverse(n: u32) u32 {
    return @bitReverse(n);
}

fn shellSortU32(items: []u32) void {
    var gap: usize = items.len / 2;
    while (gap > 0) : (gap /= 2) {
        var i: usize = gap;
        while (i < items.len) : (i += 1) {
            const tmp = items[i];
            var j = i;
            while (j >= gap and items[j - gap] > tmp) : (j -= gap) {
                items[j] = items[j - gap];
            }
            items[j] = tmp;
        }
    }
}

const Codebook = struct {
    dimensions: usize = 0,
    entries: usize = 0,
    codeword_lengths: []u8 = &.{},
    minimum_value: f32 = 0,
    delta_value: f32 = 0,
    value_bits: u8 = 0,
    lookup_type: u8 = 0,
    sequence_p: bool = false,
    sparse: bool = false,
    lookup_values: usize = 0,
    multiplicands: []f32 = &.{},
    codewords: []u32 = &.{},
    fast_huffman: [FAST_HUFFMAN_TABLE_SIZE]i32 = @splat(-1),
    sorted_codewords: []u32 = &.{}, // length sorted_entries + 1 (sentinel at end)
    sorted_values: []i32 = &.{}, // index 0 is -1, entries stored at [1..]
    sorted_entries: usize = 0,
};

const Floor1 = struct {
    partitions: usize = 0,
    partition_class_list: [32]u8 = @splat(0),
    class_dimensions: [16]u8 = @splat(0),
    class_subclasses: [16]u8 = @splat(0),
    class_masterbooks: [16]u8 = @splat(0),
    subclass_books: [16][8]i16 = @splat(@splat(0)),
    x_list: [250]u16 = @splat(0),
    sorted_order: [250]u8 = @splat(0),
    neighbors: [250][2]u8 = @splat(@splat(0)),
    multiplier: u8 = 1,
    rangebits: u8 = 0,
    values: usize = 0,
};

const Residue = struct {
    begin: u32 = 0,
    end: u32 = 0,
    part_size: u32 = 1,
    classifications: u8 = 1,
    classbook: u8 = 0,
    residue_books: [64][8]i16 = @splat(@splat(-1)),
    classdata: []u8 = &.{}, // entries * classwords
};

const MappingChannel = struct {
    magnitude: u8 = 0,
    angle: u8 = 0,
    mux: u8 = 0,
};

const Mapping = struct {
    channels: []MappingChannel = &.{},
    coupling_steps: usize = 0,
    submaps: u8 = 1,
    submap_floor: [16]u8 = @splat(0),
    submap_residue: [16]u8 = @splat(0),
};

const Mode = struct {
    blockflag: bool = false,
    windowtype: u16 = 0,
    transformtype: u16 = 0,
    mapping: u8 = 0,
};

const BlockTables = struct {
    A: []f32 = &.{},
    B: []f32 = &.{},
    C: []f32 = &.{},
    window: []f32 = &.{},
    bit_reverse: []u32 = &.{},
};

const inverse_db = [256]f32{
    1.0649863e-07, 1.1341951e-07, 1.2079015e-07, 1.2863978e-07,
    1.3699951e-07, 1.4590251e-07, 1.5538408e-07, 1.6548181e-07,
    1.7623575e-07, 1.8768855e-07, 1.9988561e-07, 2.1287530e-07,
    2.2670913e-07, 2.4144197e-07, 2.5713223e-07, 2.7384213e-07,
    2.9163793e-07, 3.1059021e-07, 3.3077411e-07, 3.5226968e-07,
    3.7516214e-07, 3.9954229e-07, 4.2550680e-07, 4.5315863e-07,
    4.8260743e-07, 5.1396998e-07, 5.4737065e-07, 5.8294187e-07,
    6.2082472e-07, 6.6116941e-07, 7.0413592e-07, 7.4989464e-07,
    7.9862701e-07, 8.5052630e-07, 9.0579828e-07, 9.6466216e-07,
    1.0273513e-06, 1.0941144e-06, 1.1652161e-06, 1.2409384e-06,
    1.3215816e-06, 1.4074654e-06, 1.4989305e-06, 1.5963394e-06,
    1.7000785e-06, 1.8105592e-06, 1.9282195e-06, 2.0535261e-06,
    2.1869758e-06, 2.3290978e-06, 2.4804557e-06, 2.6416497e-06,
    2.8133190e-06, 2.9961443e-06, 3.1908506e-06, 3.3982101e-06,
    3.6190449e-06, 3.8542308e-06, 4.1047004e-06, 4.3714470e-06,
    4.6555282e-06, 4.9580707e-06, 5.2802740e-06, 5.6234160e-06,
    5.9888572e-06, 6.3780469e-06, 6.7925283e-06, 7.2339451e-06,
    7.7040476e-06, 8.2047000e-06, 8.7378876e-06, 9.3057248e-06,
    9.9104632e-06, 1.0554501e-05, 1.1240392e-05, 1.1970856e-05,
    1.2748789e-05, 1.3577278e-05, 1.4459606e-05, 1.5399272e-05,
    1.6400004e-05, 1.7465768e-05, 1.8600792e-05, 1.9809576e-05,
    2.1096914e-05, 2.2467911e-05, 2.3928002e-05, 2.5482978e-05,
    2.7139006e-05, 2.8902651e-05, 3.0780908e-05, 3.2781225e-05,
    3.4911534e-05, 3.7180282e-05, 3.9596466e-05, 4.2169667e-05,
    4.4910090e-05, 4.7828601e-05, 5.0936773e-05, 5.4246931e-05,
    5.7772202e-05, 6.1526565e-05, 6.5524908e-05, 6.9783085e-05,
    7.4317983e-05, 7.9147585e-05, 8.4291040e-05, 8.9768747e-05,
    9.5602426e-05, 0.00010181521, 0.00010843174, 0.00011547824,
    0.00012298267, 0.00013097477, 0.00013948625, 0.00014855085,
    0.00015820453, 0.00016848555, 0.00017943469, 0.00019109536,
    0.00020351382, 0.00021673929, 0.00023082423, 0.00024582449,
    0.00026179955, 0.00027881276, 0.00029693158, 0.00031622787,
    0.00033677814, 0.00035866388, 0.00038197188, 0.00040679456,
    0.00043323036, 0.00046138411, 0.00049136745, 0.00052329927,
    0.00055730621, 0.00059352311, 0.00063209358, 0.00067317058,
    0.00071691700, 0.00076350630, 0.00081312324, 0.00086596457,
    0.00092223983, 0.00098217216, 0.0010459992, 0.0011139742,
    0.0011863665, 0.0012634633, 0.0013455702, 0.0014330129,
    0.0015261382, 0.0016253153, 0.0017309374, 0.0018434235,
    0.0019632195, 0.0020908006, 0.0022266726, 0.0023713743,
    0.0025254795, 0.0026895994, 0.0028643847, 0.0030505286,
    0.0032487691, 0.0034598925, 0.0036847358, 0.0039241906,
    0.0041792066, 0.0044507950, 0.0047400328, 0.0050480668,
    0.0053761186, 0.0057254891, 0.0060975636, 0.0064938176,
    0.0069158225, 0.0073652516, 0.0078438871, 0.0083536271,
    0.0088964928, 0.009474637, 0.010090352, 0.010746080,
    0.011444421, 0.012188144, 0.012980198, 0.013823725,
    0.014722068, 0.015678791, 0.016697687, 0.017782797,
    0.018938423, 0.020169149, 0.021479854, 0.022875735,
    0.024362330, 0.025945531, 0.027631618, 0.029427276,
    0.031339626, 0.033376252, 0.035545228, 0.037855157,
    0.040315199, 0.042935108, 0.045725273, 0.048696758,
    0.051861348, 0.055231591, 0.058820850, 0.062643361,
    0.066714279, 0.071049749, 0.075666962, 0.080584227,
    0.085821044, 0.091398179, 0.097337747, 0.10366330,
    0.11039993, 0.11757434, 0.12521498, 0.13335215,
    0.14201813, 0.15124727, 0.16107617, 0.17154380,
    0.18269168, 0.19456402, 0.20720788, 0.22067342,
    0.23501402, 0.25028656, 0.26655159, 0.28387361,
    0.30232132, 0.32196786, 0.34289114, 0.36517414,
    0.38890521, 0.41417847, 0.44109412, 0.46975890,
    0.50028648, 0.53279791, 0.56742212, 0.60429640,
    0.64356699, 0.68538959, 0.72993007, 0.77736504,
    0.82788260, 0.88168307, 0.9389798, 1.0,
};

fn computeTwiddle(n: usize, a_arr: []f32, b_arr: []f32, c_arr: []f32) void {
    const n4 = n >> 2;
    const n8 = n >> 3;
    const pi: f64 = std.math.pi;
    var k: usize = 0;
    var k2: usize = 0;
    while (k < n4) : ({
        k += 1;
        k2 += 2;
    }) {
        a_arr[k2] = @floatCast(@cos(4.0 * @as(f64, @floatFromInt(k)) * pi / @as(f64, @floatFromInt(n))));
        a_arr[k2 + 1] = @floatCast(-@sin(4.0 * @as(f64, @floatFromInt(k)) * pi / @as(f64, @floatFromInt(n))));
        b_arr[k2] = @floatCast(@cos(@as(f64, @floatFromInt(k2 + 1)) * pi / @as(f64, @floatFromInt(n)) / 2.0) * 0.5);
        b_arr[k2 + 1] = @floatCast(@sin(@as(f64, @floatFromInt(k2 + 1)) * pi / @as(f64, @floatFromInt(n)) / 2.0) * 0.5);
    }
    k = 0;
    k2 = 0;
    while (k < n8) : ({
        k += 1;
        k2 += 2;
    }) {
        c_arr[k2] = @floatCast(@cos(2.0 * @as(f64, @floatFromInt(k2 + 1)) * pi / @as(f64, @floatFromInt(n))));
        c_arr[k2 + 1] = @floatCast(-@sin(2.0 * @as(f64, @floatFromInt(k2 + 1)) * pi / @as(f64, @floatFromInt(n))));
    }
}

fn computeWindow(n: usize, window: []f32) void {
    const n2 = n >> 1;
    const pi: f64 = std.math.pi;
    for (0..n2) |i| {
        const s = @sin((@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(n2)) * 0.5 * pi);
        window[i] = @floatCast(@sin(0.5 * pi * s * s));
    }
}

fn computeBitReverse(n: usize, rev: []u32) void {
    const ld_i: i32 = @as(i32, ilog(@intCast(n))) - 1;
    const sh: u5 = @intCast(35 - ld_i);
    const n8 = n >> 3;
    for (0..n8) |i| {
        rev[i] = (bitReverse(@intCast(i)) >> sh) << 2;
    }
}

const Decoder = struct {
    alloc: std.mem.Allocator, // arena allocator
    stream: []const u8,
    pos: usize = 0,
    eof: bool = false,

    sample_rate: u32 = 0,
    channels: usize = 0,
    blocksize: [2]usize = .{ 0, 0 },
    codebooks: []Codebook = &.{},
    floors: []Floor1 = &.{},
    residues: []Residue = &.{},
    residue_types: []u16 = &.{},
    mappings: []Mapping = &.{},
    modes: []Mode = &.{},

    tables: [2]BlockTables = .{ .{}, .{} },
    channel_buffers: [MAX_CHANNELS][]f32 = @splat(&.{}),
    previous_window: [MAX_CHANNELS][]f32 = @splat(&.{}),
    final_y: [MAX_CHANNELS][]i32 = @splat(&.{}),
    class_word_scratch: []u32 = &.{},
    max_class_words: usize = 1,

    // ogg page/packet state
    segment_count: usize = 0,
    segments: [255]u8 = @splat(0),
    page_flag: u8 = 0,
    bytes_in_seg: usize = 0,
    next_seg: isize = -1,
    last_seg: bool = false,
    last_seg_which: i32 = 0,
    end_seg_with_known_loc: i32 = -2,
    known_loc_for_packet: u64 = 0,
    first_decode: bool = true,
    current_loc: i64 = 0,
    discard_samples_deferred: i32 = 0,
    acc: u32 = 0,
    valid_bits: i32 = 0,
    packet_bytes: usize = 0,
    previous_length: i32 = 0,
    previous_window_len: usize = 0,

    fn get8(f: *Decoder) u8 {
        if (f.pos >= f.stream.len) {
            f.eof = true;
            return 0;
        }
        const v = f.stream[f.pos];
        f.pos += 1;
        return v;
    }

    fn get32(f: *Decoder) u32 {
        var x: u32 = 0;
        for (0..4) |sh| x |= @as(u32, f.get8()) << @intCast(sh * 8);
        return x;
    }

    fn get64(f: *Decoder) u64 {
        var x: u64 = 0;
        for (0..8) |sh| x |= @as(u64, f.get8()) << @intCast(sh * 8);
        return x;
    }

    fn getn(f: *Decoder, dst: []u8) bool {
        if (f.pos + dst.len > f.stream.len) {
            f.eof = true;
            return false;
        }
        @memcpy(dst, f.stream[f.pos .. f.pos + dst.len]);
        f.pos += dst.len;
        return true;
    }

    fn skip(f: *Decoder, n: usize) void {
        f.pos = @min(f.stream.len, f.pos + n);
        if (f.pos >= f.stream.len) f.eof = true;
    }

    fn capturePattern(f: *Decoder) bool {
        return f.get8() == 0x4f and f.get8() == 0x67 and f.get8() == 0x67 and f.get8() == 0x53;
    }

    fn startPageNoCapture(f: *Decoder) bool {
        if (f.get8() != 0) return false;
        f.page_flag = f.get8();
        const loc = f.get64();
        if (loc >= (@as(u64, 1) << 50)) return false;
        _ = f.get32(); // serial
        _ = f.get32(); // page sequence
        _ = f.get32(); // crc32
        f.segment_count = f.get8();
        if (!f.getn(f.segments[0..f.segment_count])) return false;
        f.end_seg_with_known_loc = -2;
        if (loc != ~@as(u64, 0)) {
            var i: isize = @as(isize, @intCast(f.segment_count)) - 1;
            while (i >= 0 and f.segments[@intCast(i)] >= 255) : (i -= 1) {}
            if (i >= 0) {
                f.end_seg_with_known_loc = @intCast(i);
                f.known_loc_for_packet = loc;
            }
        }
        f.next_seg = 0;
        return true;
    }

    fn startPage(f: *Decoder) bool {
        if (!f.capturePattern()) return false;
        return f.startPageNoCapture();
    }

    fn startPacket(f: *Decoder) bool {
        while (f.next_seg == -1) {
            if (!f.startPage()) return false;
            if ((f.page_flag & PAGEFLAG_CONTINUED) != 0) return false;
        }
        f.last_seg = false;
        f.valid_bits = 0;
        f.packet_bytes = 0;
        f.bytes_in_seg = 0;
        return true;
    }

    fn maybeStartPacket(f: *Decoder) bool {
        if (f.next_seg == -1) {
            if (f.pos >= f.stream.len) {
                f.eof = true;
                return false;
            }
            if (!f.capturePattern()) return false;
            if (!f.startPageNoCapture()) return false;
            if ((f.page_flag & PAGEFLAG_CONTINUED) != 0) {
                f.last_seg = false;
                f.bytes_in_seg = 0;
                return false;
            }
        }
        return f.startPacket();
    }

    fn nextSegment(f: *Decoder) u32 {
        if (f.last_seg) return 0;
        if (f.next_seg == -1) {
            f.last_seg_which = @as(i32, @intCast(f.segment_count)) - 1;
            if (!f.startPage()) {
                f.last_seg = true;
                return 0;
            }
            if ((f.page_flag & PAGEFLAG_CONTINUED) == 0) return 0;
        }
        const seg_idx: usize = @intCast(f.next_seg);
        const len: u8 = f.segments[seg_idx];
        f.next_seg = @intCast(seg_idx + 1);
        if (len < 255) {
            f.last_seg = true;
            f.last_seg_which = @intCast(seg_idx);
        }
        if (f.next_seg >= f.segment_count) f.next_seg = -1;
        f.bytes_in_seg = len;
        return len;
    }

    fn get8PacketRaw(f: *Decoder) i32 {
        if (f.bytes_in_seg == 0) {
            if (f.last_seg) return EOP;
            if (f.nextSegment() == 0) return EOP;
        }
        f.bytes_in_seg -= 1;
        f.packet_bytes += 1;
        return f.get8();
    }

    fn get8Packet(f: *Decoder) i32 {
        const x = f.get8PacketRaw();
        f.valid_bits = 0;
        return x;
    }

    fn get32Packet(f: *Decoder) u32 {
        var x: u32 = 0;
        for (0..4) |sh| {
            const b = f.get8Packet();
            if (b == EOP) return 0;
            x |= @as(u32, @intCast(b)) << @intCast(sh * 8);
        }
        return x;
    }

    fn flushPacket(f: *Decoder) void {
        while (f.get8PacketRaw() != EOP) {}
    }

    fn getBits(f: *Decoder, n_in: i32) u32 {
        const n = n_in;
        if (f.valid_bits < 0 or n < 0) return 0;
        if (f.valid_bits < n) {
            if (n > 24) {
                const lo = f.getBits(24);
                const hi = f.getBits(n - 24);
                return lo +% (hi << 24);
            }
            if (f.valid_bits == 0) f.acc = 0;
            while (f.valid_bits < n) {
                const p = f.get8PacketRaw();
                if (p == EOP) {
                    f.valid_bits = INVALID_BITS;
                    return 0;
                }
                f.acc +%= @as(u32, @intCast(p)) << @intCast(f.valid_bits);
                f.valid_bits += 8;
            }
        }
        const mask: u32 = if (n == 0) 0 else (@as(u32, 1) << @intCast(n)) - 1;
        const z = f.acc & mask;
        if (n > 0) {
            f.acc >>= @intCast(n);
            f.valid_bits -= n;
        }
        return z;
    }

    fn prepHuffman(f: *Decoder) void {
        if (f.valid_bits <= 24) {
            if (f.valid_bits == 0) f.acc = 0;
            while (f.valid_bits <= 24) {
                if (f.last_seg and f.bytes_in_seg == 0) return;
                const z = f.get8PacketRaw();
                if (z == EOP) return;
                f.acc +%= @as(u32, @intCast(z)) << @intCast(f.valid_bits);
                f.valid_bits += 8;
            }
        }
    }

    fn codebookDecodeScalarRaw(f: *Decoder, c: *const Codebook) i32 {
        f.prepHuffman();
        if (c.codewords.len == 0 and c.sorted_codewords.len == 0) return -1;

        const use_binary = if (c.entries > 8) (c.sorted_codewords.len != 0) else (c.codewords.len == 0);
        if (use_binary) {
            const code = bitReverse(f.acc);
            var x: usize = 0;
            var n: usize = c.sorted_entries;
            while (n > 1) {
                const m = x + (n >> 1);
                if (c.sorted_codewords[m] <= code) {
                    x = m;
                    n -= (n >> 1);
                } else {
                    n >>= 1;
                }
            }
            const sym: i32 = if (c.sparse) @intCast(x) else c.sorted_values[x + 1];
            if (sym < 0) {
                f.valid_bits = 0;
                return -1;
            }
            const len: i32 = if (c.sparse) c.codeword_lengths[x] else c.codeword_lengths[@intCast(sym)];
            if (f.valid_bits >= len) {
                f.acc >>= @intCast(len);
                f.valid_bits -= len;
                return sym;
            }
            f.valid_bits = 0;
            return -1;
        }

        for (c.codewords[0..c.entries], 0..) |cw, i| {
            const l = c.codeword_lengths[i];
            if (l == NO_CODE) continue;
            const mask: u32 = (@as(u32, 2) << @intCast(l - 1)) -% 1;
            if (cw == (f.acc & mask)) {
                if (f.valid_bits >= l) {
                    f.acc >>= @intCast(l);
                    f.valid_bits -= l;
                    return @intCast(i);
                }
                f.valid_bits = 0;
                return -1;
            }
        }
        f.valid_bits = 0;
        return -1;
    }

    fn decodeRaw(f: *Decoder, c: *const Codebook) i32 {
        if (f.valid_bits < FAST_HUFFMAN_LENGTH) f.prepHuffman();
        var v: i32 = c.fast_huffman[f.acc & FAST_HUFFMAN_TABLE_MASK];
        if (v >= 0) {
            const cl: i32 = c.codeword_lengths[@intCast(v)];
            f.acc >>= @intCast(cl);
            f.valid_bits -= cl;
            if (f.valid_bits < 0) {
                f.valid_bits = 0;
                v = -1;
            }
        } else {
            v = f.codebookDecodeScalarRaw(c);
        }
        return v;
    }

    fn decodeScalar(f: *Decoder, c: *const Codebook) i32 {
        const v = f.decodeRaw(c);
        if (v < 0) return -1;
        if (c.sparse) {
            if (@as(usize, @intCast(v)) >= c.sorted_entries) return -1;
            return c.sorted_values[@as(usize, @intCast(v)) + 1];
        }
        return v;
    }

    fn codebookDecodeStart(f: *Decoder, c: *const Codebook) i32 {
        if (c.lookup_type == 0) return -1;
        const z = f.decodeRaw(c);
        if (z < 0) return -1;
        return z;
    }

    fn codebookDecode(f: *Decoder, c: *const Codebook, target: []f32, offset_in: usize, n_len: usize) bool {
        const z = f.codebookDecodeStart(c);
        if (z < 0) return false;
        const count = @min(n_len, c.dimensions);
        const base: usize = @intCast(z); const bidx = base * c.dimensions;
        if (bidx + count > c.multiplicands.len) return false;
        for (0..count) |i| {
            if (offset_in + i >= target.len) break;
            target[offset_in + i] += c.multiplicands[bidx + i];
        }
        return true;
    }

    fn codebookDecodeStep(f: *Decoder, c: *const Codebook, target: []f32, offset: usize, n_len: usize, step: usize) bool {
        const z = f.codebookDecodeStart(c);
        if (z < 0) return false;
        const count = @min(n_len, c.dimensions);
        const base: usize = @intCast(z); const bidx = base * c.dimensions;
        if (bidx + count > c.multiplicands.len) return false;
        for (0..count) |i| {
            const idx = offset + i * step;
            if (idx >= target.len) break;
            target[idx] += c.multiplicands[bidx + i];
        }
        return true;
    }

    fn residueDecode(f: *Decoder, book: *const Codebook, target: []f32, offset: usize, n: usize, rtype: u16) bool {
        if (rtype == 0) {
            if (book.dimensions == 0) return false;
            const step = n / book.dimensions;
            if (step == 0) return true;
            for (0..step) |k| {
                if (!f.codebookDecodeStep(book, target, offset + k, n - k, step)) return false;
            }
            return true;
        } else {
            var k: usize = 0;
            var off = offset;
            while (k < n) : ({
                k += book.dimensions;
                off += book.dimensions;
            }) {
                if (!f.codebookDecode(book, target, off, n - k)) return false;
            }
            return true;
        }
    }

    fn codebookDecodeDeinterleave(
        f: *Decoder,
        c: *const Codebook,
        outputs: *[MAX_CHANNELS]?[]f32,
        ch: usize,
        c_inter_p: *usize,
        p_inter_p: *usize,
        len: usize,
        total_decode_in: usize,
    ) bool {
        var c_inter = c_inter_p.*;
        var p_inter = p_inter_p.*;
        var total_decode = total_decode_in;
        if (c.lookup_type == 0 or ch == 0) return false;
        while (total_decode > 0) {
            const z = f.decodeRaw(c);
            if (z < 0) return false;
            var effective = c.dimensions;
            if (c_inter + p_inter * ch + effective > len * ch) {
                const cur = p_inter * ch + c_inter;
                effective = if (cur >= len * ch) 0 else (len * ch - cur);
            }
            const base: usize = @intCast(z); const bidx = base * c.dimensions;
            if (bidx + effective > c.multiplicands.len) return false;
            for (0..effective) |i| {
                if (outputs[c_inter]) |buf| {
                    if (p_inter < buf.len) buf[p_inter] += c.multiplicands[bidx + i];
                }
                c_inter += 1;
                if (c_inter == ch) {
                    c_inter = 0;
                    p_inter += 1;
                }
            }
            if (effective == 0) break;
            total_decode -|= effective;
        }
        c_inter_p.* = c_inter;
        p_inter_p.* = p_inter;
        return true;
    }

    fn decodeResidue(f: *Decoder, residue_buffers: *[MAX_CHANNELS]?[]f32, ch: usize, n: usize, rn: usize, do_not_decode: *const [MAX_CHANNELS]bool) void {
        const r = &f.residues[rn];
        const rtype = f.residue_types[rn];
        const classbook = &f.codebooks[r.classbook];
        const classwords: usize = classbook.dimensions;
        const actual_size: usize = if (rtype == 2) n * ch else n;
        const limit_begin: usize = @min(r.begin, actual_size);
        const limit_end: usize = @min(r.end, actual_size);
        const n_read: usize = if (limit_end > limit_begin) limit_end - limit_begin else 0;
        const part_read: usize = n_read / r.part_size;
        if (part_read == 0 or ch == 0) return;

        for (0..ch) |i| {
            if (!do_not_decode[i]) {
                if (residue_buffers[i]) |b| @memset(b[0..@min(n, b.len)], 0);
            }
        }

        if (rtype == 2 and ch != 1) {
            var any_nonzero = false;
            for (0..ch) |j| {
                if (!do_not_decode[j]) {
                    any_nonzero = true;
                    break;
                }
            }
            if (!any_nonzero) return;

            for (0..8) |pass| {
                var pcount: usize = 0;
                var class_set: usize = 0;
                while (pcount < part_read) {
                    const z0: usize = @as(usize, r.begin) + pcount * @as(usize, r.part_size);
                    var c_inter = z0 % ch;
                    var p_inter = z0 / ch;
                    if (pass == 0) {
                        const q = f.decodeScalar(classbook);
                        if (q < 0) return;
                        f.class_word_scratch[class_set] = @intCast(q);
                    }
                    var i: usize = 0;
                    while (i < classwords and pcount < part_read) : ({
                        i += 1;
                        pcount += 1;
                    }) {
                        const q = f.class_word_scratch[class_set];
                        const c = r.classdata[q * classwords + i];
                        const b = r.residue_books[c][pass];
                        if (b >= 0) {
                            const book = &f.codebooks[@intCast(b)];
                            if (!f.codebookDecodeDeinterleave(book, residue_buffers, ch, &c_inter, &p_inter, n, r.part_size)) return;
                        } else {
                            const z = @as(usize, r.begin) + pcount * @as(usize, r.part_size) + @as(usize, r.part_size);
                            c_inter = z % ch;
                            p_inter = z / ch;
                        }
                    }
                    class_set += 1;
                }
            }
            return;
        }

        for (0..8) |pass| {
            var pcount: usize = 0;
            var class_set: usize = 0;
            while (pcount < part_read) {
                if (pass == 0) {
                    for (0..ch) |j| {
                        if (!do_not_decode[j]) {
                            const temp = f.decodeScalar(classbook);
                            if (temp < 0) return;
                            f.class_word_scratch[j * part_read + class_set] = @intCast(temp);
                        }
                    }
                }
                var i: usize = 0;
                while (i < classwords and pcount < part_read) : ({
                    i += 1;
                    pcount += 1;
                }) {
                    for (0..ch) |j| {
                        if (!do_not_decode[j]) {
                            const temp = f.class_word_scratch[j * part_read + class_set];
                            const c = r.classdata[temp * classwords + i];
                            const b = r.residue_books[c][pass];
                            if (b >= 0) {
                                if (residue_buffers[j]) |target| {
                                    const offset: usize = @as(usize, r.begin) + pcount * @as(usize, r.part_size);
                                    const book = &f.codebooks[@intCast(b)];
                                    if (!f.residueDecode(book, target, offset, r.part_size, rtype)) return;
                                }
                            }
                        }
                    }
                }
                class_set += 1;
            }
        }
    }

    // ---------------- Setup header parsing ----------------

    fn parseCodebook(f: *Decoder) !Codebook {
        var c = Codebook{};
        if (f.getBits(8) != 0x42 or f.getBits(8) != 0x43 or f.getBits(8) != 0x56) return error.InvalidSetup;
        const x = f.getBits(8);
        c.dimensions = @intCast((f.getBits(8) << 8) + x);
        const x2 = f.getBits(8);
        const y2 = f.getBits(8);
        c.entries = @intCast((f.getBits(8) << 16) + (y2 << 8) + x2);
        const ordered = f.getBits(1) != 0;
        c.sparse = if (ordered) false else (f.getBits(1) != 0);

        if (c.dimensions == 0 and c.entries != 0) return error.InvalidSetup;
        if (c.entries == 0) return error.InvalidSetup;
        if (c.entries > (1 << 18)) return error.InvalidSetup;
        if (c.entries != 0 and (1 << 18) / c.entries < c.dimensions) return error.InvalidSetup;

        const lengths = try f.alloc.alloc(u8, c.entries);
        defer f.alloc.free(lengths);
        var total: usize = 0;

        if (ordered) {
            var current_entry: usize = 0;
            var current_length: u32 = f.getBits(5) + 1;
            while (current_entry < c.entries) {
                const limit: i32 = @intCast(c.entries - current_entry);
                const n: usize = f.getBits(ilog(limit));
                if (current_length >= 32) return error.InvalidSetup;
                if (current_entry + n > c.entries) return error.InvalidSetup;
                @memset(lengths[current_entry .. current_entry + n], @intCast(current_length));
                current_entry += n;
                current_length += 1;
            }
        } else {
            for (0..c.entries) |j| {
                const present = if (c.sparse) (f.getBits(1) != 0) else true;
                if (present) {
                    const l = f.getBits(5) + 1;
                    lengths[j] = @intCast(l);
                    total += 1;
                    if (l == 32) return error.InvalidSetup;
                } else {
                    lengths[j] = NO_CODE;
                }
            }
        }

        if (c.sparse and total >= (c.entries >> 2)) {
            c.sparse = false;
        }

        var sorted_count: usize = 0;
        if (c.sparse) {
            sorted_count = total;
        } else {
            for (lengths) |l| {
                if (l > FAST_HUFFMAN_LENGTH and l != NO_CODE) sorted_count += 1;
            }
        }
        c.sorted_entries = sorted_count;

        var values: []u32 = &.{};
        defer if (values.len != 0) f.alloc.free(values);
        var temp_lengths: []u8 = &.{};
        defer if (temp_lengths.len != 0) f.alloc.free(temp_lengths);
        var raw_lengths: []u8 = lengths;

        var cw_buf: []u32 = &.{};
        if (!c.sparse) {
            c.codeword_lengths = try f.alloc.dupe(u8, lengths);
            c.codewords = try f.alloc.alloc(u32, c.entries);
            @memset(c.codewords, 0);
            cw_buf = c.codewords;
        } else {
            c.codeword_lengths = try f.alloc.alloc(u8, sorted_count);
            @memset(c.codeword_lengths, NO_CODE);
            temp_lengths = try f.alloc.dupe(u8, lengths);
            raw_lengths = temp_lengths;
            cw_buf = try f.alloc.alloc(u32, @max(1, sorted_count));
            defer f.alloc.free(cw_buf);
            values = try f.alloc.alloc(u32, @max(1, sorted_count));
            @memset(values, 0);
        }

        if (!computeCodewords(&c, cw_buf, raw_lengths, values)) return error.InvalidSetup;

        if (c.sorted_entries != 0) {
            c.sorted_codewords = try f.alloc.alloc(u32, c.sorted_entries + 1);
            c.sorted_values = try f.alloc.alloc(i32, c.sorted_entries + 1);
            c.sorted_values[0] = -1;
            computeSortedHuffman(&c, cw_buf, raw_lengths, values);
        }

        computeAcceleratedHuffman(&c);

        c.lookup_type = @intCast(f.getBits(4));
        if (c.lookup_type > 2) return error.InvalidSetup;
        if (c.lookup_type > 0) {
            c.minimum_value = float32Unpack(f.getBits(32));
            c.delta_value = float32Unpack(f.getBits(32));
            c.value_bits = @intCast(f.getBits(4) + 1);
            c.sequence_p = f.getBits(1) != 0;
            var lookup_values: usize = 0;
            if (c.lookup_type == 1) {
                lookup_values = lookup1Values(c.entries, c.dimensions) orelse return error.InvalidSetup;
            } else {
                lookup_values = std.math.mul(usize, c.entries, c.dimensions) catch return error.InvalidSetup;
            }
            if (lookup_values == 0 or lookup_values > (1 << 24)) return error.InvalidSetup;
            c.lookup_values = lookup_values;

            const mults = try f.alloc.alloc(u16, lookup_values);
            defer f.alloc.free(mults);
            for (0..lookup_values) |j| {
                const q = f.getBits(c.value_bits);
                if (f.valid_bits < 0) return error.InvalidSetup;
                mults[j] = @intCast(q);
            }

            if (c.lookup_type == 1) {
                if (!(c.sparse and c.sorted_entries == 0)) {
                    const cblen = if (c.sparse) c.sorted_entries else c.entries;
                    c.multiplicands = try f.alloc.alloc(f32, cblen * c.dimensions);
                    for (0..cblen) |j| {
                        const sym: usize = if (c.sparse) @intCast(c.sorted_values[j + 1]) else j;
                        var last: f32 = 0;
                        var div: usize = 1;
                        for (0..c.dimensions) |k| {
                            const off = (sym / div) % lookup_values;
                            const val: f32 = @as(f32, @floatFromInt(mults[off])) * c.delta_value + c.minimum_value + last;
                            c.multiplicands[j * c.dimensions + k] = val;
                            if (c.sequence_p) last = val;
                            if (k + 1 < c.dimensions) {
                                if (div > std.math.maxInt(usize) / lookup_values) return error.InvalidSetup;
                                div *= lookup_values;
                            }
                        }
                    }
                    c.lookup_type = 2;
                }
            } else {
                c.multiplicands = try f.alloc.alloc(f32, lookup_values);
                var last: f32 = 0;
                for (0..lookup_values) |j| {
                    const val: f32 = @as(f32, @floatFromInt(mults[j])) * c.delta_value + c.minimum_value + last;
                    c.multiplicands[j] = val;
                    if (c.sequence_p) last = val;
                }
            }
        }
        return c;
    }

    fn computeCodewords(c: *Codebook, codewords: []u32, len: []const u8, values: []u32) bool {
        var available: [32]u32 = @splat(0);
        var k: usize = 0;
        while (k < len.len and len[k] >= NO_CODE) : (k += 1) {}
        if (k == len.len) return true;
        if (len[k] >= 32) return false;

        var m: usize = 0;
        if (c.sparse) {
            codewords[m] = 0;
            c.codeword_lengths[m] = len[k];
            values[m] = @intCast(k);
        } else {
            codewords[k] = 0;
        }
        m += 1;

        var i: usize = 1;
        while (i <= len[k]) : (i += 1) {
            available[i] = @as(u32, 1) << @intCast(32 - i);
        }

        i = k + 1;
        while (i < len.len) : (i += 1) {
            const l = len[i];
            if (l == NO_CODE) continue;
            if (l >= 32) return false;
            var z: usize = l;
            while (z > 0 and available[z] == 0) : (z -= 1) {}
            if (z == 0) return false;
            const res = available[z];
            available[z] = 0;
            if (c.sparse) {
                codewords[m] = bitReverse(res);
                c.codeword_lengths[m] = l;
                values[m] = @intCast(i);
            } else {
                codewords[i] = bitReverse(res);
            }
            m += 1;
            if (z != l) {
                var y: usize = l;
                while (y > z) : (y -= 1) {
                    available[y] = res +% (@as(u32, 1) << @intCast(32 - y));
                }
            }
        }
        return true;
    }

    fn includeInSort(c: *const Codebook, l: u8) bool {
        if (c.sparse) return true;
        if (l == NO_CODE) return false;
        return l > FAST_HUFFMAN_LENGTH;
    }

    fn computeAcceleratedHuffman(c: *Codebook) void {
        @memset(&c.fast_huffman, -1);
        const len: usize = @min(if (c.sparse) c.sorted_entries else c.entries, 32767);
        for (0..len) |i| {
            const l: u32 = c.codeword_lengths[i];
            if (l <= FAST_HUFFMAN_LENGTH and l > 0) {
                var z: u32 = if (c.sparse) bitReverse(c.sorted_codewords[i]) else c.codewords[i];
                while (z < FAST_HUFFMAN_TABLE_SIZE) {
                    c.fast_huffman[z] = @intCast(i);
                    z += @as(u32, 1) << @intCast(l);
                }
            }
        }
    }

    fn computeSortedHuffman(c: *Codebook, codewords: []const u32, lengths: []const u8, values: []const u32) void {
        const se = c.sorted_entries;
        if (se == 0) return;
        if (c.sparse) {
            for (0..se) |i| c.sorted_codewords[i] = bitReverse(codewords[i]);
        } else {
            var k: usize = 0;
            for (0..c.entries) |i| {
                if (includeInSort(c, lengths[i]) and k < se) {
                    c.sorted_codewords[k] = bitReverse(codewords[i]);
                    k += 1;
                }
            }
        }
        shellSortU32(c.sorted_codewords[0..se]);
        c.sorted_codewords[se] = 0xffffffff;

        const len = if (c.sparse) se else c.entries;
        for (0..len) |i| {
            const huff_len: u8 = if (c.sparse) lengths[values[i]] else lengths[i];
            if (includeInSort(c, huff_len)) {
                const code = bitReverse(codewords[i]);
                var x: usize = 0;
                var n: usize = se;
                while (n > 1) {
                    const m = x + (n >> 1);
                    if (c.sorted_codewords[m] <= code) {
                        x = m;
                        n -= (n >> 1);
                    } else {
                        n >>= 1;
                    }
                }
                if (c.sparse) {
                    c.sorted_values[x + 1] = @intCast(values[i]);
                    c.codeword_lengths[x] = huff_len;
                } else {
                    c.sorted_values[x + 1] = @intCast(i);
                }
            }
        }
    }

    fn startDecoder(f: *Decoder) !void {
        if (!f.startPage()) return error.MissingCapturePattern;
        if ((f.page_flag & PAGEFLAG_FIRST) == 0) return error.InvalidHeader;
        if ((f.page_flag & PAGEFLAG_LAST) != 0) return error.InvalidHeader;
        if ((f.page_flag & PAGEFLAG_CONTINUED) != 0) return error.InvalidHeader;
        if (f.segment_count != 1) return error.InvalidHeader;
        if (f.segments[0] != 30) return error.UnsupportedFeature;

        var header: [6]u8 = undefined;
        if (f.get8() != 1) return error.InvalidHeader;
        if (!f.getn(&header)) return error.UnexpectedEof;
        if (!std.mem.eql(u8, &header, "vorbis")) return error.InvalidHeader;
        if (f.get32() != 0) return error.InvalidHeader;
        f.channels = f.get8();
        if (f.channels == 0 or f.channels > MAX_CHANNELS) return error.UnsupportedFeature;
        f.sample_rate = f.get32();
        if (f.sample_rate == 0) return error.InvalidHeader;
        _ = f.get32();
        _ = f.get32();
        _ = f.get32();
        const bs = f.get8();
        const log0: u4 = @intCast(bs & 15);
        const log1: u4 = @intCast(bs >> 4);
        f.blocksize[0] = @as(usize, 1) << log0;
        f.blocksize[1] = @as(usize, 1) << log1;
        if (log0 < 8 or log0 > 13 or log1 < 8 or log1 > 13 or log0 > log1) return error.InvalidSetup;
        const max_blocksize = f.blocksize[1];
        if ((f.get8() & 1) == 0) return error.InvalidHeader;

        // second packet: comment header
        if (!f.startPage()) return error.UnexpectedEof;
        if (!f.startPacket()) return error.UnexpectedEof;
        if (f.nextSegment() == 0) return error.UnexpectedEof;
        if (f.get8Packet() != 3) return error.InvalidSetup;
        if (!f.getPacketBytes(&header)) return error.InvalidSetup;
        if (!std.mem.eql(u8, &header, "vorbis")) return error.InvalidSetup;
        const vendor_len = f.get32Packet();
        if (vendor_len > 1 << 24) return error.InvalidSetup;
        var i: usize = 0;
        while (i < vendor_len) : (i += 1) _ = f.get8Packet();
        const comment_count = f.get32Packet();
        if (comment_count > 1 << 16) return error.InvalidSetup;
        i = 0;
        while (i < comment_count) : (i += 1) {
            const clen = f.get32Packet();
            if (clen > 1 << 24) return error.InvalidSetup;
            var j: usize = 0;
            while (j < clen) : (j += 1) _ = f.get8Packet();
        }
        if ((f.get8Packet() & 1) == 0) return error.InvalidSetup;

        f.skip(f.bytes_in_seg);
        f.bytes_in_seg = 0;
        while (true) {
            const len = f.nextSegment();
            f.skip(len);
            f.bytes_in_seg = 0;
            if (len == 0) break;
        }

        // third packet: setup header
        if (!f.startPacket()) return error.UnexpectedEof;
        if (f.get8Packet() != 5) return error.InvalidSetup;
        if (!f.getPacketBytes(&header)) return error.InvalidSetup;
        if (!std.mem.eql(u8, &header, "vorbis")) return error.InvalidSetup;

        const cb_count: usize = f.getBits(8) + 1;
        f.codebooks = try f.alloc.alloc(Codebook, cb_count);
        for (f.codebooks) |*cb| cb.* = Codebook{};
        for (0..cb_count) |ci| {
            f.codebooks[ci] = try f.parseCodebook();
        }

        const time_count: usize = f.getBits(6) + 1;
        for (0..time_count) |_| {
            if (f.getBits(16) != 0) return error.InvalidSetup;
        }

        const floor_count: usize = f.getBits(6) + 1;
        f.floors = try f.alloc.alloc(Floor1, floor_count);
        var longest_floorlist: usize = 0;
        for (0..floor_count) |fi| {
            const ftype = f.getBits(16);
            if (ftype != 1) return error.UnsupportedFeature; // floor 0 obsolete & unsupported (same as stb_vorbis)
            f.floors[fi] = try f.parseFloor1();
            if (f.floors[fi].values > longest_floorlist) longest_floorlist = f.floors[fi].values;
        }

        const residue_count: usize = f.getBits(6) + 1;
        f.residues = try f.alloc.alloc(Residue, residue_count);
        f.residue_types = try f.alloc.alloc(u16, residue_count);
        var max_part_read: usize = 1;
        for (0..residue_count) |ri| {
            var r = Residue{};
            const rtype = f.getBits(16);
            if (rtype > 2) return error.InvalidSetup;
            f.residue_types[ri] = @intCast(rtype);
            r.begin = f.getBits(24);
            r.end = f.getBits(24);
            if (r.end < r.begin) return error.InvalidSetup;
            const max_vector: u32 = @intCast(max_blocksize * f.channels);
            if (r.end > max_vector) return error.InvalidSetup;
            r.part_size = f.getBits(24) + 1;
            if (r.part_size > max_vector or r.part_size == 0) return error.InvalidSetup;
            r.classifications = @intCast(f.getBits(6) + 1);
            r.classbook = @intCast(f.getBits(8));
            if (r.classbook >= cb_count) return error.InvalidSetup;
            if (f.valid_bits < 0) return error.UnexpectedEof;

            var cascade: [64]u8 = @splat(0);
            for (0..r.classifications) |j| {
                const low_bits = f.getBits(3);
                var high_bits: u32 = 0;
                if (f.getBits(1) != 0) high_bits = f.getBits(5);
                cascade[j] = @intCast(high_bits * 8 + low_bits);
            }
            for (0..r.classifications) |j| {
                for (0..8) |k| {
                    if ((cascade[j] & (@as(u8, 1) << @intCast(k))) != 0) {
                        const b = f.getBits(8);
                        if (b >= cb_count) return error.InvalidSetup;
                        r.residue_books[j][k] = @intCast(b);
                    } else {
                        r.residue_books[j][k] = -1;
                    }
                }
            }

            const cb_entries = f.codebooks[r.classbook].entries;
            const classwords = f.codebooks[r.classbook].dimensions;
            r.classdata = try f.alloc.alloc(u8, cb_entries * classwords);
            for (0..cb_entries) |j| {
                var temp: usize = j;
                var k: usize = classwords;
                while (k > 0) {
                    k -= 1;
                    r.classdata[j * classwords + k] = @intCast(temp % r.classifications);
                    temp /= r.classifications;
                }
            }
            if (classwords > f.max_class_words) f.max_class_words = classwords;
            f.residues[ri] = r;

            const actual = (max_blocksize * (if (rtype == 2) f.channels else 1)) >> 1;
            const lb = @min(@as(usize, r.begin), actual);
            const le = @min(@as(usize, r.end), actual);
            const nr = if (le > lb) le - lb else 0;
            const pr = nr / r.part_size;
            if (pr > max_part_read) max_part_read = pr;
        }

        const map_count: usize = f.getBits(6) + 1;
        f.mappings = try f.alloc.alloc(Mapping, map_count);
        for (0..map_count) |mi| {
            var m = Mapping{};
            if (f.getBits(16) != 0) return error.InvalidSetup;
            const ch_len = @max(f.channels, 1);
            m.channels = try f.alloc.alloc(MappingChannel, ch_len);
            for (m.channels) |*mc| mc.* = MappingChannel{};
            m.submaps = if (f.getBits(1) != 0) @intCast(f.getBits(4) + 1) else 1;
            if (f.getBits(1) != 0) {
                m.coupling_steps = f.getBits(8) + 1;
                if (m.coupling_steps > f.channels) return error.InvalidSetup;
                const bits = ilog(@as(i32, @intCast(f.channels)) - 1);
                for (0..m.coupling_steps) |k| {
                    m.channels[k].magnitude = @intCast(f.getBits(bits));
                    m.channels[k].angle = @intCast(f.getBits(bits));
                    if (m.channels[k].magnitude >= f.channels or m.channels[k].angle >= f.channels) return error.InvalidSetup;
                    if (m.channels[k].magnitude == m.channels[k].angle) return error.InvalidSetup;
                }
            } else {
                m.coupling_steps = 0;
            }
            if (f.getBits(2) != 0) return error.InvalidSetup;
            for (0..f.channels) |j| {
                m.channels[j].mux = if (m.submaps > 1) @intCast(f.getBits(4)) else 0;
                if (m.channels[j].mux >= m.submaps) return error.InvalidSetup;
            }
            for (0..m.submaps) |j| {
                _ = f.getBits(8);
                m.submap_floor[j] = @intCast(f.getBits(8));
                m.submap_residue[j] = @intCast(f.getBits(8));
                if (m.submap_floor[j] >= floor_count or m.submap_residue[j] >= residue_count) return error.InvalidSetup;
            }
            f.mappings[mi] = m;
        }

        const mode_count: usize = f.getBits(6) + 1;
        f.modes = try f.alloc.alloc(Mode, mode_count);
        for (0..mode_count) |mi| {
            var mode = Mode{};
            mode.blockflag = f.getBits(1) != 0;
            mode.windowtype = @intCast(f.getBits(16));
            mode.transformtype = @intCast(f.getBits(16));
            mode.mapping = @intCast(f.getBits(8));
            if (f.valid_bits < 0 or mode.windowtype != 0 or mode.transformtype != 0 or mode.mapping >= map_count) return error.InvalidSetup;
            f.modes[mi] = mode;
        }

        f.flushPacket();
        f.previous_length = 0;
        f.previous_window_len = 0;

        for (0..f.channels) |ch| {
            f.channel_buffers[ch] = try f.alloc.alloc(f32, max_blocksize);
            f.previous_window[ch] = try f.alloc.alloc(f32, max_blocksize / 2);
            f.final_y[ch] = try f.alloc.alloc(i32, @max(longest_floorlist, 2));
            @memset(f.channel_buffers[ch], 0);
            @memset(f.previous_window[ch], 0);
        }

        for (0..2) |b| {
            const n = f.blocksize[b];
            f.tables[b].A = try f.alloc.alloc(f32, n / 2);
            f.tables[b].B = try f.alloc.alloc(f32, n / 2);
            f.tables[b].C = try f.alloc.alloc(f32, n / 4);
            f.tables[b].window = try f.alloc.alloc(f32, n / 2);
            f.tables[b].bit_reverse = try f.alloc.alloc(u32, n / 8);
            computeTwiddle(n, f.tables[b].A, f.tables[b].B, f.tables[b].C);
            computeWindow(n, f.tables[b].window);
            computeBitReverse(n, f.tables[b].bit_reverse);
        }

        f.class_word_scratch = try f.alloc.alloc(u32, f.channels * max_part_read + 1);
    }


    fn getPacketBytes(f: *Decoder, dst: []u8) bool {
        for (dst) |*b| {
            const v = f.get8Packet();
            if (v == EOP) return false;
            b.* = @intCast(v);
        }
        return true;
    }

    fn parseFloor1(f: *Decoder) !Floor1 {
        var g = Floor1{};
        g.partitions = f.getBits(5);
        var max_class: i32 = -1;
        for (0..g.partitions) |j| {
            g.partition_class_list[j] = @intCast(f.getBits(4));
            if (g.partition_class_list[j] > max_class) max_class = g.partition_class_list[j];
        }
        var mc: i32 = 0;
        while (mc <= max_class) : (mc += 1) {
            const cls: usize = @intCast(mc);
            g.class_dimensions[cls] = @intCast(f.getBits(3) + 1);
            g.class_subclasses[cls] = @intCast(f.getBits(2));
            if (f.valid_bits < 0) return error.UnexpectedEof;
            if (g.class_subclasses[cls] != 0) {
                g.class_masterbooks[cls] = @intCast(f.getBits(8));
                if (g.class_masterbooks[cls] >= f.codebooks.len) return error.InvalidSetup;
            }
            const nbooks: usize = @as(usize, 1) << @intCast(g.class_subclasses[cls]);
            for (0..nbooks) |k| {
                const b: i32 = @as(i32, @intCast(f.getBits(8))) - 1;
                if (b >= @as(i32, @intCast(f.codebooks.len))) return error.InvalidSetup;
                g.subclass_books[cls][k] = @intCast(b);
            }
        }
        g.multiplier = @intCast(f.getBits(2) + 1);
        g.rangebits = @intCast(f.getBits(4));
        g.x_list[0] = 0;
        g.x_list[1] = @as(u16, 1) << @intCast(g.rangebits);
        g.values = 2;
        for (0..g.partitions) |j| {
            const c = g.partition_class_list[j];
            for (0..g.class_dimensions[c]) |_| {
                if (g.values >= 250) return error.InvalidSetup;
                g.x_list[g.values] = @intCast(f.getBits(g.rangebits));
                g.values += 1;
            }
        }
        if (f.valid_bits < 0) return error.UnexpectedEof;

        var p: [250]Point = undefined;
        for (0..g.values) |j| p[j] = .{ .x = g.x_list[j], .id = @intCast(j) };
        insertionSortPoints(p[0..g.values]);
        for (0..g.values - 1) |j| {
            if (p[j].x == p[j + 1].x) return error.InvalidSetup;
        }
        for (0..g.values) |j| g.sorted_order[j] = p[j].id;
        for (2..g.values) |j| {
            const nb = findNeighbors(g.x_list[0..g.values], j);
            g.neighbors[j][0] = @intCast(nb[0]);
            g.neighbors[j][1] = @intCast(nb[1]);
        }
        return g;
    }

    // ---------------- Frame decoding ----------------

    fn inverseMdct(f: *Decoder, buffer: []f32, n: usize, blocktype: usize) void {
        const n2 = n >> 1;
        const n4 = n >> 2;
        const n8 = n >> 3;
        // Allocate temporary half-block on stack? Max blocksize is 8192 -> n2 <= 4096 floats = 16KB.
        var buf2_storage: [4096]f32 = undefined;
        const v = buf2_storage[0..n2];
        const t = f.tables[blocktype];
        const a_arr = t.A;

        // merged step 0
        var d: isize = @as(isize, @intCast(n2)) - 2;
        var aa: usize = 0;
        var e: usize = 0;
        while (e < n2) : ({
            e += 4;
            d -= 2;
            aa += 2;
        }) {
            v[@intCast(d + 1)] = buffer[e] * a_arr[aa] - buffer[e + 2] * a_arr[aa + 1];
            v[@intCast(d)] = buffer[e] * a_arr[aa + 1] + buffer[e + 2] * a_arr[aa];
        }
        var ei: isize = @as(isize, @intCast(n2)) - 3;
        while (d >= 0) : ({
            ei -= 4;
            d -= 2;
            aa += 2;
        }) {
            v[@intCast(d + 1)] = -buffer[@intCast(ei + 2)] * a_arr[aa] + buffer[@intCast(ei)] * a_arr[aa + 1];
            v[@intCast(d)] = -buffer[@intCast(ei + 2)] * a_arr[aa + 1] - buffer[@intCast(ei)] * a_arr[aa];
        }

        // step 2
        var aa_i: isize = @as(isize, @intCast(n2)) - 8;
        var e0: isize = @intCast(n4);
        var e1: isize = 0;
        var d0: isize = @intCast(n4);
        var d1: isize = 0;
        while (aa_i >= 0) : ({
            aa_i -= 8;
            d0 += 4;
            d1 += 4;
            e0 += 4;
            e1 += 4;
        }) {
            const aau: usize = @intCast(aa_i);
            var v41 = v[@intCast(e0 + 1)] - v[@intCast(e1 + 1)];
            var v40 = v[@intCast(e0)] - v[@intCast(e1)];
            buffer[@intCast(d0 + 1)] = v[@intCast(e0 + 1)] + v[@intCast(e1 + 1)];
            buffer[@intCast(d0)] = v[@intCast(e0)] + v[@intCast(e1)];
            buffer[@intCast(d1 + 1)] = v41 * a_arr[aau + 4] - v40 * a_arr[aau + 5];
            buffer[@intCast(d1)] = v40 * a_arr[aau + 4] + v41 * a_arr[aau + 5];

            v41 = v[@intCast(e0 + 3)] - v[@intCast(e1 + 3)];
            v40 = v[@intCast(e0 + 2)] - v[@intCast(e1 + 2)];
            buffer[@intCast(d0 + 3)] = v[@intCast(e0 + 3)] + v[@intCast(e1 + 3)];
            buffer[@intCast(d0 + 2)] = v[@intCast(e0 + 2)] + v[@intCast(e1 + 2)];
            buffer[@intCast(d1 + 3)] = v41 * a_arr[aau] - v40 * a_arr[aau + 1];
            buffer[@intCast(d1 + 2)] = v40 * a_arr[aau] + v41 * a_arr[aau + 1];
        }

        // step 3
        const ld: i32 = @as(i32, ilog(@intCast(n))) - 1;
        imdctStep3Iter0(buffer, n >> 4, n2 - 1 - n4 * 0, -@as(isize, @intCast(n >> 3)), a_arr);
        imdctStep3Iter0(buffer, n >> 4, n2 - 1 - n4 * 1, -@as(isize, @intCast(n >> 3)), a_arr);

        imdctStep3InnerR(buffer, n >> 5, n2 - 1 - n8 * 0, -@as(isize, @intCast(n >> 4)), a_arr, 16);
        imdctStep3InnerR(buffer, n >> 5, n2 - 1 - n8 * 1, -@as(isize, @intCast(n >> 4)), a_arr, 16);
        imdctStep3InnerR(buffer, n >> 5, n2 - 1 - n8 * 2, -@as(isize, @intCast(n >> 4)), a_arr, 16);
        imdctStep3InnerR(buffer, n >> 5, n2 - 1 - n8 * 3, -@as(isize, @intCast(n >> 4)), a_arr, 16);

        var l: i32 = 2;
        while (l < ((ld - 3) >> 1)) : (l += 1) {
            const lu: u5 = @intCast(l);
            const k0: usize = n >> (lu + 2);
            const k0_2: isize = @intCast(k0 >> 1);
            const lim: usize = @as(usize, 1) << @intCast(lu + 1);
            for (0..lim) |i| {
                imdctStep3InnerR(buffer, n >> (lu + 4), n2 - 1 - k0 * i, -k0_2, a_arr, @as(usize, 1) << @intCast(lu + 3));
            }
        }
        while (l < ld - 6) : (l += 1) {
            const lu: u5 = @intCast(l);
            const k0: usize = n >> (lu + 2);
            const k1: usize = @as(usize, 1) << @intCast(lu + 3);
            const k0_2: isize = @intCast(k0 >> 1);
            const rlim: usize = n >> (lu + 6);
            const lim: usize = @as(usize, 1) << @intCast(lu + 1);
            var a0_off: usize = 0;
            var i_off: isize = @as(isize, @intCast(n2)) - 1;
            for (0..rlim) |_| {
                imdctStep3InnerS(buffer, lim, i_off, -k0_2, a_arr[a0_off..], k1, k0);
                a0_off += k1 * 4;
                i_off -= 8;
            }
        }
        imdctStep3Ld654(buffer, n >> 5, n2 - 1, a_arr, n);

        // steps 4, 5, 6
        const bitrev = t.bit_reverse;
        var bi: usize = 0;
        var dd0: isize = @as(isize, @intCast(n4)) - 4;
        var dd1: isize = @as(isize, @intCast(n2)) - 4;
        while (dd0 >= 0) : ({
            bi += 2;
            dd0 -= 4;
            dd1 -= 4;
        }) {
            const k4_0: usize = bitrev[bi];
            const k4_1: usize = bitrev[bi + 1];
            v[@intCast(dd1 + 3)] = buffer[k4_0];
            v[@intCast(dd1 + 2)] = buffer[k4_0 + 1];
            v[@intCast(dd0 + 3)] = buffer[k4_0 + 2];
            v[@intCast(dd0 + 2)] = buffer[k4_0 + 3];

            v[@intCast(dd1 + 1)] = buffer[k4_1];
            v[@intCast(dd1)] = buffer[k4_1 + 1];
            v[@intCast(dd0 + 1)] = buffer[k4_1 + 2];
            v[@intCast(dd0)] = buffer[k4_1 + 3];
        }

        // step 7
        const c_arr = t.C;
        var di: usize = 0;
        var ci: usize = 0;
        var epos: isize = @as(isize, @intCast(n2)) - 4;
        while (@as(isize, @intCast(di)) < epos) : ({
            ci += 4;
            di += 4;
            epos -= 4;
        }) {
            const ep: usize = @intCast(epos);
            var a02 = v[di] - v[ep + 2];
            var a11 = v[di + 1] + v[ep + 3];
            var b0 = c_arr[ci + 1] * a02 + c_arr[ci] * a11;
            var b1 = c_arr[ci + 1] * a11 - c_arr[ci] * a02;
            var b2 = v[di] + v[ep + 2];
            var b3 = v[di + 1] - v[ep + 3];
            v[di] = b2 + b0;
            v[di + 1] = b3 + b1;
            v[ep + 2] = b2 - b0;
            v[ep + 3] = b1 - b3;

            a02 = v[di + 2] - v[ep];
            a11 = v[di + 3] + v[ep + 1];
            b0 = c_arr[ci + 3] * a02 + c_arr[ci + 2] * a11;
            b1 = c_arr[ci + 3] * a11 - c_arr[ci + 2] * a02;
            b2 = v[di + 2] + v[ep];
            b3 = v[di + 3] - v[ep + 1];
            v[di + 2] = b2 + b0;
            v[di + 3] = b3 + b1;
            v[ep] = b2 - b0;
            v[ep + 1] = b1 - b3;
        }

        // step 8 + decode kernel
        const b_arr = t.B;
        var bb_i: isize = @as(isize, @intCast(n2)) - 8;
        var ee_i: isize = @as(isize, @intCast(n2)) - 8;
        var out0: isize = 0;
        var out1: isize = @as(isize, @intCast(n2)) - 4;
        var out2: isize = @intCast(n2);
        var out3: isize = @as(isize, @intCast(n)) - 4;
        while (ee_i >= 0) : ({
            bb_i -= 8;
            ee_i -= 8;
            out0 += 4;
            out2 += 4;
            out1 -= 4;
            out3 -= 4;
        }) {
            const bu: usize = @intCast(bb_i);
            const eu: usize = @intCast(ee_i);
            const o0: usize = @intCast(out0);
            const o1: usize = @intCast(out1);
            const o2: usize = @intCast(out2);
            const o3: usize = @intCast(out3);

            const p3 = v[eu + 6] * b_arr[bu + 7] - v[eu + 7] * b_arr[bu + 6];
            const p2 = -v[eu + 6] * b_arr[bu + 6] - v[eu + 7] * b_arr[bu + 7];
            buffer[o0] = p3;
            buffer[o1 + 3] = -p3;
            buffer[o2] = p2;
            buffer[o3 + 3] = p2;

            const p1b = v[eu + 4] * b_arr[bu + 5] - v[eu + 5] * b_arr[bu + 4];
            const p0 = -v[eu + 4] * b_arr[bu + 4] - v[eu + 5] * b_arr[bu + 5];
            buffer[o0 + 1] = p1b;
            buffer[o1 + 2] = -p1b;
            buffer[o2 + 1] = p0;
            buffer[o3 + 2] = p0;

            const p3b = v[eu + 2] * b_arr[bu + 3] - v[eu + 3] * b_arr[bu + 2];
            const p2b = -v[eu + 2] * b_arr[bu + 2] - v[eu + 3] * b_arr[bu + 3];
            buffer[o0 + 2] = p3b;
            buffer[o1 + 1] = -p3b;
            buffer[o2 + 2] = p2b;
            buffer[o3 + 1] = p2b;

            const p1c = v[eu] * b_arr[bu + 1] - v[eu + 1] * b_arr[bu];
            const p0c = -v[eu] * b_arr[bu] - v[eu + 1] * b_arr[bu + 1];
            buffer[o0 + 3] = p1c;
            buffer[o1] = -p1c;
            buffer[o2 + 3] = p0c;
            buffer[o3] = p0c;
        }
    }

    fn decodePacket(self: *Decoder, left_out: *usize, right_out: *usize, len_out: *usize) bool {
        const ch_count = self.channels;
        // find next audio packet
        while (true) {
            if (!self.maybeStartPacket()) return false;
            if (self.getBits(1) != 0) {
                while (self.get8Packet() != EOP) {}
                continue;
            }
            break;
        }

        const mi = self.getBits(ilog(@as(i32, @intCast(self.modes.len)) - 1));
        if (self.valid_bits < 0 or mi >= self.modes.len) return false;
        const m = self.modes[mi];
        var prev_flag: u32 = 0;
        var next_flag: u32 = 0;
        var n: usize = 0;
        if (m.blockflag) {
            n = self.blocksize[1];
            prev_flag = self.getBits(1);
            next_flag = self.getBits(1);
        } else {
            n = self.blocksize[0];
        }

        const window_center = n >> 1;
        var left_start: usize = if (m.blockflag and prev_flag == 0) (n - self.blocksize[0]) >> 2 else 0;
        var left_end: usize = if (m.blockflag and prev_flag == 0) (n + self.blocksize[0]) >> 2 else window_center;
        const right_start: usize = if (m.blockflag and next_flag == 0) (n * 3 - self.blocksize[0]) >> 2 else window_center;
        const right_end: usize = if (m.blockflag and next_flag == 0) (n * 3 + self.blocksize[0]) >> 2 else n;
        _ = &left_end;

        const map = &self.mappings[m.mapping];
        const n2 = n >> 1;

        var zero_channel: [MAX_CHANNELS]bool = @splat(false);
        var final_y_buf: [MAX_CHANNELS][]i32 = undefined;
        for (0..ch_count) |i| final_y_buf[i] = self.final_y[i];

        // decode floors (floor 1)
        for (0..ch_count) |i| {
            const s = map.channels[i].mux;
            zero_channel[i] = false;
            const floor = map.submap_floor[s];
            const g = &self.floors[floor];
            if (self.getBits(1) != 0) {
                const final_y = final_y_buf[i];
                const range_list = [_]i32{ 256, 128, 86, 64 };
                const range: i32 = range_list[g.multiplier - 1];
                var offset: usize = 2;
                final_y[0] = @intCast(self.getBits(@intCast(ilog(range) - 1)));
                final_y[1] = @intCast(self.getBits(@intCast(ilog(range) - 1)));
                for (0..g.partitions) |j| {
                    const pclass = g.partition_class_list[j];
                    const cdim = g.class_dimensions[pclass];
                    const cbits = g.class_subclasses[pclass];
                    const csub: u32 = (@as(u32, 1) << @intCast(cbits)) - 1;
                    var cval: u32 = 0;
                    if (cbits != 0) {
                        const cv = self.decodeScalar(&self.codebooks[g.class_masterbooks[pclass]]);
                        if (cv < 0) {
                            zero_channel[i] = true;
                            break;
                        }
                        cval = @intCast(cv);
                    }
                    for (0..cdim) |_| {
                        if (offset >= g.values) break;
                        const book = g.subclass_books[pclass][cval & csub];
                        cval >>= @intCast(cbits);
                        if (book >= 0) {
                            const temp = self.decodeScalar(&self.codebooks[@intCast(book)]);
                            if (temp < 0) {
                                zero_channel[i] = true;
                                break;
                            }
                            final_y[offset] = temp;
                        } else {
                            final_y[offset] = 0;
                        }
                        offset += 1;
                    }
                    if (zero_channel[i]) break;
                }
                if (zero_channel[i] or self.valid_bits == INVALID_BITS) {
                    zero_channel[i] = true;
                    continue;
                }

                var step2_flag: [250]bool = @splat(false);
                step2_flag[0] = true;
                step2_flag[1] = true;
                for (2..g.values) |j| {
                    const low: usize = g.neighbors[j][0];
                    const high: usize = g.neighbors[j][1];
                    const pred = predictPoint(g.x_list[j], g.x_list[low], g.x_list[high], final_y[low], final_y[high]);
                    const val = final_y[j];
                    const highroom = range - pred;
                    const lowroom = pred;
                    const room = if (highroom < lowroom) highroom * 2 else lowroom * 2;
                    if (val != 0) {
                        step2_flag[low] = true;
                        step2_flag[high] = true;
                        step2_flag[j] = true;
                        if (val >= room) {
                            if (highroom > lowroom) {
                                final_y[j] = val - lowroom + pred;
                            } else {
                                final_y[j] = pred - val + highroom - 1;
                            }
                        } else {
                            if ((val & 1) != 0) {
                                final_y[j] = pred - ((val + 1) >> 1);
                            } else {
                                final_y[j] = pred + (val >> 1);
                            }
                        }
                    } else {
                        step2_flag[j] = false;
                        final_y[j] = pred;
                    }
                }
                for (0..g.values) |j| {
                    if (!step2_flag[j]) final_y[j] = -1;
                }
            } else {
                zero_channel[i] = true;
            }
        }

        // re-enable coupled channels if necessary
        const really_zero = zero_channel;
        for (0..map.coupling_steps) |i| {
            const mag = map.channels[i].magnitude;
            const ang = map.channels[i].angle;
            if (!zero_channel[mag] or !zero_channel[ang]) {
                zero_channel[mag] = false;
                zero_channel[ang] = false;
            }
        }

        // residue decode per submap
        for (0..map.submaps) |sub| {
            var residue_buffers: [MAX_CHANNELS]?[]f32 = @splat(null);
            var do_not_decode: [MAX_CHANNELS]bool = @splat(true);
            var ch: usize = 0;
            for (0..ch_count) |j| {
                if (map.channels[j].mux == sub) {
                    if (zero_channel[j]) {
                        do_not_decode[ch] = true;
                        residue_buffers[ch] = null;
                    } else {
                        do_not_decode[ch] = false;
                        residue_buffers[ch] = self.channel_buffers[j];
                    }
                    ch += 1;
                }
            }
            self.decodeResidue(&residue_buffers, ch, n2, map.submap_residue[sub], &do_not_decode);
        }

        // inverse coupling
        var ci: isize = @as(isize, @intCast(map.coupling_steps)) - 1;
        while (ci >= 0) : (ci -= 1) {
            const cu: usize = @intCast(ci);
            const m1 = self.channel_buffers[map.channels[cu].magnitude];
            const a1 = self.channel_buffers[map.channels[cu].angle];
            for (0..n2) |j| {
                var m2: f32 = undefined;
                var a2: f32 = undefined;
                if (m1[j] > 0) {
                    if (a1[j] > 0) {
                        m2 = m1[j];
                        a2 = m1[j] - a1[j];
                    } else {
                        a2 = m1[j];
                        m2 = m1[j] + a1[j];
                    }
                } else {
                    if (a1[j] > 0) {
                        m2 = m1[j];
                        a2 = m1[j] + a1[j];
                    } else {
                        a2 = m1[j];
                        m2 = m1[j] - a1[j];
                    }
                }
                m1[j] = m2;
                a1[j] = a2;
            }
        }

        // finish floors (multiply residue by floor curve)
        for (0..ch_count) |i| {
            const buf = self.channel_buffers[i];
            if (really_zero[i]) {
                @memset(buf[0..n2], 0);
            } else {
                applyFloorCurve(self, map, i, n2, buf);
            }
        }

        // IMDCT
        for (0..ch_count) |i| {
            self.inverseMdct(self.channel_buffers[i], n, @intFromBool(m.blockflag));
        }

        self.flushPacket();

        if (self.first_decode) {
            self.current_loc = -@as(i64, @intCast(n2));
            self.discard_samples_deferred = @intCast(n - right_end);
            self.first_decode = false;
        } else if (self.discard_samples_deferred != 0) {
            const span: i32 = @intCast(right_start - left_start);
            if (self.discard_samples_deferred >= span) {
                self.discard_samples_deferred -= span;
                left_start = right_start;
            } else {
                left_start += @intCast(self.discard_samples_deferred);
                self.discard_samples_deferred = 0;
            }
        }

        var len: usize = right_end;
        if (self.last_seg_which == self.end_seg_with_known_loc) {
            if ((self.page_flag & PAGEFLAG_LAST) != 0) {
                const current_end: i64 = @intCast(self.known_loc_for_packet);
                if (current_end < self.current_loc + @as(i64, @intCast(right_end - left_start))) {
                    if (self.previous_length < 0) {
                        left_out.* = left_start;
                        right_out.* = 0;
                        len_out.* = 0;
                        return true;
                    }
                    if (current_end < self.current_loc) {
                        len = 0;
                    } else {
                        len = @intCast(current_end - self.current_loc);
                    }
                    len += left_start;
                    if (len > right_end) len = right_end;
                    self.current_loc += @intCast(len);
                    left_out.* = left_start;
                    right_out.* = right_start;
                    len_out.* = len;
                    return self.finishFrame(left_out, right_out, len_out);
                }
            }
            self.current_loc = @as(i64, @intCast(self.known_loc_for_packet)) - @as(i64, @intCast(n2 -| left_start));
        }
        self.current_loc += @intCast(@as(i64, @intCast(right_start)) - @as(i64, @intCast(left_start)));

        left_out.* = left_start;
        right_out.* = right_start;
        len_out.* = len;
        return self.finishFrame(left_out, right_out, len_out);
    }

    fn finishFrame(f: *Decoder, left_p: *usize, right_p: *usize, len_p: *usize) bool {
        if (f.previous_length < 0) {
            left_p.* = 0;
            right_p.* = 0;
            len_p.* = 0;
            return true;
        }
        const left = left_p.*;
        const right = right_p.*;
        const len = len_p.*;

        if (f.previous_length > 0) {
            const plen: usize = @intCast(f.previous_length);
            const win_len: usize = plen * 2;
            const win: []const f32 = if (win_len == f.blocksize[0]) f.tables[0].window else f.tables[1].window;
            if (left + plen > f.channel_buffers[0].len) {
                left_p.* = 0;
                len_p.* = 0;
                return true;
            }
            for (0..f.channels) |i| {
                const cb = f.channel_buffers[i];
                const pw = f.previous_window[i];
                for (0..plen) |j| {
                    cb[left + j] = cb[left + j] * win[j] + pw[j] * win[plen - 1 - j];
                }
            }
        }

        const prev = f.previous_length;
        f.previous_length = @as(i32, @intCast(len)) - @as(i32, @intCast(right));
        f.previous_window_len = if (f.previous_length > 0) @intCast(f.previous_length) else 0;
        if (f.previous_length <= 0) f.previous_length = -1;

        for (0..f.channels) |i| {
            const cb = f.channel_buffers[i];
            const pw = f.previous_window[i];
            if (right < len) {
                const cnt = @min(len - right, pw.len);
                @memcpy(pw[0..cnt], cb[right .. right + cnt]);
            }
        }

        if (prev == 0) {
            left_p.* = 0;
            len_p.* = 0;
            return true;
        }

        const r_clamped = @min(len, right);
        left_p.* = left;
        len_p.* = if (r_clamped > left) r_clamped - left else 0;
        return true;
    }
};

fn applyFloorCurve(f: *Decoder, map: *const Mapping, ch_idx: usize, n2: usize, target: []f32) void {
    const s = map.channels[ch_idx].mux;
    const floor = map.submap_floor[s];
    const g = &f.floors[floor];
    const final_y = f.final_y[ch_idx];
    var lx: i32 = 0;
    var ly: i32 = final_y[0] * g.multiplier;
    for (1..g.values) |q| {
        const j = g.sorted_order[q];
        if (final_y[j] >= 0) {
            const hy: i32 = final_y[j] * g.multiplier;
            const hx: i32 = g.x_list[j];
            if (lx != hx) drawLine(target, lx, ly, hx, hy, @intCast(n2));
            lx = hx;
            ly = hy;
        }
    }
    if (lx < n2) {
        var j: usize = @intCast(lx);
        while (j < n2) : (j += 1) {
            target[j] *= inverse_db[@intCast(@mod(ly, 256))];
        }
    }
}

const Point = struct { x: u16, id: u8 };

fn insertionSortPoints(items: []Point) void {
    for (1..items.len) |i| {
        const tmp = items[i];
        var j = i;
        while (j > 0 and items[j - 1].x > tmp.x) : (j -= 1) {
            items[j] = items[j - 1];
        }
        items[j] = tmp;
    }
}

fn findNeighbors(x: []const u16, n: usize) [2]usize {
    var low: i32 = -1;
    var high: i32 = 65536;
    var plow: usize = 0;
    var phigh: usize = 0;
    const xn: i32 = x[n];
    for (0..n) |i| {
        const xi: i32 = x[i];
        if (xi > low and xi < xn) {
            plow = i;
            low = xi;
        }
        if (xi < high and xi > xn) {
            phigh = i;
            high = xi;
        }
    }
    return .{ plow, phigh };
}

fn predictPoint(x: u16, x0: u16, x1: u16, y0: i32, y1: i32) i32 {
    const dy = y1 - y0;
    const adx: i32 = @as(i32, x1) - @as(i32, x0);
    if (adx == 0) return y0;
    const err: i32 = @intCast(@as(i64, @intCast(@abs(dy))) * (@as(i64, x) - @as(i64, x0)));
    const off = @divTrunc(err, adx);
    return if (dy < 0) y0 - off else y0 + off;
}

fn drawLine(output: []f32, x0: i32, y0: i32, x1_in: i32, y1: i32, n: i32) void {
    if (x0 < 0 or x0 >= n) return;
    const dy: i64 = @as(i64, y1) - @as(i64, y0);
    const adx: i64 = @as(i64, x1_in) - @as(i64, x0);
    if (adx <= 0) return;
    var ady: i64 = @intCast(@abs(dy));
    const base: i64 = @divTrunc(dy, adx);
    const sy: i64 = base + (if (dy < 0) @as(i64, -1) else @as(i64, 1));
    ady -= @as(i64, @intCast(@abs(base))) * adx;
    var x = x0;
    var y = y0;
    var err: i64 = 0;
    const x1 = @min(x1_in, n);
    if (x < x1) {
        output[@intCast(x)] *= inverse_db[@intCast(@mod(y, 256))];
        x += 1;
        while (x < x1) : (x += 1) {
            err += ady;
            if (err >= adx) {
                err -= adx;
                y += @intCast(sy);
            } else {
                y += @intCast(base);
            }
            output[@intCast(x)] *= inverse_db[@intCast(@mod(y, 256))];
        }
    }
}

fn imdctStep3Iter0(u: []f32, n: usize, i_off: usize, k_off: isize, a_arr: []const f32) void {
    var ee0: isize = @intCast(i_off);
    var ee2: isize = ee0 + k_off;
    var ai: usize = 0;
    for (0..n >> 2) |_| {
        inline for (0..4) |blk| {
            const off: isize = -@as(isize, @intCast(blk * 2));
            const k00 = u[@intCast(ee0 + off)] - u[@intCast(ee2 + off)];
            const k01 = u[@intCast(ee0 + off - 1)] - u[@intCast(ee2 + off - 1)];
            u[@intCast(ee0 + off)] += u[@intCast(ee2 + off)];
            u[@intCast(ee0 + off - 1)] += u[@intCast(ee2 + off - 1)];
            u[@intCast(ee2 + off)] = k00 * a_arr[ai] - k01 * a_arr[ai + 1];
            u[@intCast(ee2 + off - 1)] = k01 * a_arr[ai] + k00 * a_arr[ai + 1];
            ai += 8;
        }
        ee0 -= 8;
        ee2 -= 8;
    }
}

fn imdctStep3InnerR(e: []f32, lim: usize, d0: usize, k_off: isize, a_arr: []const f32, k1: usize) void {
    var ai: usize = 0;
    var e0: isize = @intCast(d0);
    var e2: isize = e0 + k_off;
    for (0..lim >> 2) |_| {
        inline for (0..4) |blk| {
            const off: isize = -@as(isize, @intCast(blk * 2));
            const k00 = e[@intCast(e0 + off)] - e[@intCast(e2 + off)];
            const k01 = e[@intCast(e0 + off - 1)] - e[@intCast(e2 + off - 1)];
            e[@intCast(e0 + off)] += e[@intCast(e2 + off)];
            e[@intCast(e0 + off - 1)] += e[@intCast(e2 + off - 1)];
            e[@intCast(e2 + off)] = k00 * a_arr[ai] - k01 * a_arr[ai + 1];
            e[@intCast(e2 + off - 1)] = k01 * a_arr[ai] + k00 * a_arr[ai + 1];
            ai += k1;
        }
        e0 -= 8;
        e2 -= 8;
    }
}

fn imdctStep3InnerS(e: []f32, n: usize, i_off: isize, k_off: isize, a_sub: []const f32, a_off: usize, k0: usize) void {
    const a0 = a_sub[0];
    const a1 = a_sub[1];
    const a2 = a_sub[a_off];
    const a3 = a_sub[a_off + 1];
    const a4 = a_sub[a_off * 2];
    const a5 = a_sub[a_off * 2 + 1];
    const a6 = a_sub[a_off * 3];
    const a7 = a_sub[a_off * 3 + 1];

    var ee0 = i_off;
    var ee2 = ee0 + k_off;
    const k0s: isize = @intCast(k0);
    for (0..n) |_| {
        const pairs = [_][2]f32{ .{ a0, a1 }, .{ a2, a3 }, .{ a4, a5 }, .{ a6, a7 } };
        inline for (0..4) |blk| {
            const off: isize = -@as(isize, @intCast(blk * 2));
            const k00 = e[@intCast(ee0 + off)] - e[@intCast(ee2 + off)];
            const k11 = e[@intCast(ee0 + off - 1)] - e[@intCast(ee2 + off - 1)];
            e[@intCast(ee0 + off)] = e[@intCast(ee0 + off)] + e[@intCast(ee2 + off)];
            e[@intCast(ee0 + off - 1)] = e[@intCast(ee0 + off - 1)] + e[@intCast(ee2 + off - 1)];
            e[@intCast(ee2 + off)] = k00 * pairs[blk][0] - k11 * pairs[blk][1];
            e[@intCast(ee2 + off - 1)] = k11 * pairs[blk][0] + k00 * pairs[blk][1];
        }
        ee0 -= k0s;
        ee2 -= k0s;
    }
}

fn iter54(z_in: []f32, base: isize) void {
    const z = base;
    const k00 = z_in[@intCast(z)] - z_in[@intCast(z - 4)];
    const y0 = z_in[@intCast(z)] + z_in[@intCast(z - 4)];
    const y2 = z_in[@intCast(z - 2)] + z_in[@intCast(z - 6)];
    const k22 = z_in[@intCast(z - 2)] - z_in[@intCast(z - 6)];
    z_in[@intCast(z)] = y0 + y2;
    z_in[@intCast(z - 2)] = y0 - y2;

    const k33 = z_in[@intCast(z - 3)] - z_in[@intCast(z - 7)];
    z_in[@intCast(z - 4)] = k00 + k33;
    z_in[@intCast(z - 6)] = k00 - k33;

    const k11 = z_in[@intCast(z - 1)] - z_in[@intCast(z - 5)];
    const y1 = z_in[@intCast(z - 1)] + z_in[@intCast(z - 5)];
    const y3 = z_in[@intCast(z - 3)] + z_in[@intCast(z - 7)];
    z_in[@intCast(z - 1)] = y1 + y3;
    z_in[@intCast(z - 3)] = y1 - y3;
    z_in[@intCast(z - 5)] = k11 - k22;
    z_in[@intCast(z - 7)] = k11 + k22;
}

fn imdctStep3Ld654(e: []f32, n: usize, i_off: usize, a_arr: []const f32, base_n: usize) void {
    const a_off = base_n >> 3;
    const a2 = a_arr[a_off];
    var z: isize = @intCast(i_off);
    const base: isize = z - @as(isize, @intCast(16 * n));
    while (z > base) : (z -= 16) {
        var k00 = e[@intCast(z)] - e[@intCast(z - 8)];
        var k11 = e[@intCast(z - 1)] - e[@intCast(z - 9)];
        var l00 = e[@intCast(z - 2)] - e[@intCast(z - 10)];
        var l11 = e[@intCast(z - 3)] - e[@intCast(z - 11)];
        e[@intCast(z)] = e[@intCast(z)] + e[@intCast(z - 8)];
        e[@intCast(z - 1)] = e[@intCast(z - 1)] + e[@intCast(z - 9)];
        e[@intCast(z - 2)] = e[@intCast(z - 2)] + e[@intCast(z - 10)];
        e[@intCast(z - 3)] = e[@intCast(z - 3)] + e[@intCast(z - 11)];
        e[@intCast(z - 8)] = k00;
        e[@intCast(z - 9)] = k11;
        e[@intCast(z - 10)] = (l00 + l11) * a2;
        e[@intCast(z - 11)] = (l11 - l00) * a2;

        k00 = e[@intCast(z - 4)] - e[@intCast(z - 12)];
        k11 = e[@intCast(z - 5)] - e[@intCast(z - 13)];
        l00 = e[@intCast(z - 6)] - e[@intCast(z - 14)];
        l11 = e[@intCast(z - 7)] - e[@intCast(z - 15)];
        e[@intCast(z - 4)] = e[@intCast(z - 4)] + e[@intCast(z - 12)];
        e[@intCast(z - 5)] = e[@intCast(z - 5)] + e[@intCast(z - 13)];
        e[@intCast(z - 6)] = e[@intCast(z - 6)] + e[@intCast(z - 14)];
        e[@intCast(z - 7)] = e[@intCast(z - 7)] + e[@intCast(z - 15)];
        e[@intCast(z - 12)] = k11;
        e[@intCast(z - 13)] = -k00;
        e[@intCast(z - 14)] = (l11 - l00) * a2;
        e[@intCast(z - 15)] = (l00 + l11) * -a2;

        iter54(e, z);
        iter54(e, z - 8);
    }
}

/// Decode a complete Ogg Vorbis byte buffer into interleaved f32 PCM.
pub fn decode(alloc: std.mem.Allocator, data: []const u8) !Decoded {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dec = Decoder{
        .alloc = arena,
        .stream = data,
    };
    try dec.startDecoder();

    // Locate total sample count from the final page granule position (for exact trimming).
    var total_samples: ?u64 = null;
    {
        var p: usize = 0;
        while (p + 27 <= data.len) {
            if (!std.mem.eql(u8, data[p .. p + 4], "OggS")) {
                p += 1;
                continue;
            }
            const nseg: usize = data[p + 26];
            if (p + 27 + nseg > data.len) break;
            var body_len: usize = 0;
            for (data[p + 27 .. p + 27 + nseg]) |s| body_len += s;
            if (p + 27 + nseg + body_len > data.len) break;
            const flags = data[p + 5];
            if ((flags & PAGEFLAG_LAST) != 0) {
                const gran = std.mem.readInt(u64, data[p + 6 ..][0..8], .little);
                if (gran != ~@as(u64, 0)) total_samples = gran;
            }
            p += 27 + nseg + body_len;
        }
    }

    // Rough capacity estimate; grow dynamically as needed.
    var out = std.ArrayListUnmanaged(f32).empty;
    errdefer out.deinit(alloc);
    if (total_samples) |ts| {
        if (ts <= (1 << 32)) {
            const est = @as(usize, @intCast(ts)) * dec.channels;
            out.ensureTotalCapacity(alloc, @min(est + 65536, 1 << 28)) catch {};
        }
    }

    var total_frames: usize = 0;
    while (true) {
        var left: usize = 0;
        var right: usize = 0;
        var len: usize = 0;
        if (!dec.decodePacket(&left, &right, &len)) break;
        if (len == 0) continue;
        if (total_samples) |ts| {
            if (total_frames >= ts) break;
            if (total_frames + len > ts) len = @intCast(ts - total_frames);
        }
        const old_len = out.items.len;
        try out.resize(alloc, old_len + len * dec.channels);
        for (0..len) |j| {
            for (0..dec.channels) |c| {
                out.items[old_len + j * dec.channels + c] = dec.channel_buffers[c][left + j];
            }
        }
        total_frames += len;
    }

    const samples = try out.toOwnedSlice(alloc);
    return .{
        .samples = samples,
        .frames = samples.len / dec.channels,
        .sample_rate = dec.sample_rate,
        .channels = @intCast(dec.channels),
    };
}

test "vorbis ilog and float32 unpack primitives" {
    try std.testing.expectEqual(@as(u5, 1), ilog(1));
    try std.testing.expectEqual(@as(u5, 2), ilog(2));
    try std.testing.expectEqual(@as(u5, 4), ilog(8));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), float32Unpack(0x60100000), 1e-6);
}










