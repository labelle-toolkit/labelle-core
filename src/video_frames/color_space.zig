//! A decoded stream's colour metadata and the `yuv.Matrix` it selects
//! (labelle-bgfx#302). Moved unchanged from labelle-android
//! `src/video/decoder.zig` (0.8.x) so renderers read it without a platform
//! package. `fromFormat` takes MediaFormat's integer constants, which other
//! decoders can map to as well.

const std = @import("std");
const yuv = @import("yuv.zig");

pub const ColorSpace = struct {
    pub const Standard = enum { unspecified, bt709, bt601_pal, bt601_ntsc, bt2020, other };
    pub const Range = enum { unspecified, full, limited };
    pub const Transfer = enum { unspecified, linear, sdr_video, st2084, hlg, other };

    standard: Standard = .unspecified,
    range: Range = .unspecified,
    transfer: Transfer = .unspecified,

    /// From the raw `MediaFormat` values (`null` = key absent):
    /// COLOR_STANDARD_BT709 = 1, BT601_PAL = 2, BT601_NTSC = 4, BT2020 = 6;
    /// COLOR_RANGE_FULL = 1, LIMITED = 2; COLOR_TRANSFER_LINEAR = 1,
    /// SDR_VIDEO = 3, ST2084 = 6, HLG = 7.
    pub fn fromFormat(standard: ?i32, range: ?i32, transfer: ?i32) ColorSpace {
        return .{
            .standard = if (standard) |s| switch (s) {
                1 => .bt709,
                2 => .bt601_pal,
                4 => .bt601_ntsc,
                6 => .bt2020,
                else => .other,
            } else .unspecified,
            .range = if (range) |r| switch (r) {
                1 => .full,
                2 => .limited,
                else => .unspecified,
            } else .unspecified,
            .transfer = if (transfer) |t| switch (t) {
                1 => .linear,
                3 => .sdr_video,
                6 => .st2084,
                7 => .hlg,
                else => .other,
            } else .unspecified,
        };
    }

    /// The CPU conversion matrix for a stream of `height` rows. BT.709 for
    /// `.bt709` (and `.bt2020`, whose Y'CbCr coefficients are far closer to
    /// 709 than 601 — a proper 2020 matrix is not carried); BT.601 for the
    /// two 601 standards. An UNSPECIFIED standard follows the ffmpeg /
    /// Chromium convention: HD (≥ 720 rows) is BT.709, SD is BT.601. Range
    /// defaults to limited (what every MediaCodec decoder emits unless the
    /// stream says full).
    pub fn matrix(self: ColorSpace, height: u32) yuv.Matrix {
        const hd = switch (self.standard) {
            .bt709, .bt2020 => true,
            .bt601_pal, .bt601_ntsc => false,
            .unspecified, .other => height >= 720,
        };
        const full = self.range == .full;
        return if (hd) (if (full) .bt709_full else .bt709_limited) else (if (full) .bt601_full else .bt601_limited);
    }
};

const testing = std.testing;

test "ColorSpace.fromFormat: the MediaFormat constants; absent keys stay unspecified" {
    const hd = ColorSpace.fromFormat(1, 2, 3);
    try testing.expectEqual(ColorSpace.Standard.bt709, hd.standard);
    try testing.expectEqual(ColorSpace.Range.limited, hd.range);
    try testing.expectEqual(ColorSpace.Transfer.sdr_video, hd.transfer);
    try testing.expectEqual(ColorSpace.Standard.bt601_pal, ColorSpace.fromFormat(2, null, null).standard);
    try testing.expectEqual(ColorSpace.Standard.bt601_ntsc, ColorSpace.fromFormat(4, null, null).standard);
    try testing.expectEqual(ColorSpace.Standard.bt2020, ColorSpace.fromFormat(6, 1, 6).standard);
    try testing.expectEqual(ColorSpace.Range.full, ColorSpace.fromFormat(6, 1, 6).range);
    try testing.expectEqual(ColorSpace.Transfer.st2084, ColorSpace.fromFormat(6, 1, 6).transfer);
    try testing.expectEqual(ColorSpace.Transfer.hlg, ColorSpace.fromFormat(null, null, 7).transfer);
    try testing.expectEqual(ColorSpace.Standard.other, ColorSpace.fromFormat(99, 99, 99).standard);
    try testing.expectEqual(ColorSpace.Range.unspecified, ColorSpace.fromFormat(99, 99, 99).range);
    try testing.expectEqual(ColorSpace{}, ColorSpace.fromFormat(null, null, null));
}

test "ColorSpace.matrix: standard + range pick the matrix; unspecified follows HD/SD by height" {
    const M = yuv.Matrix;
    try testing.expectEqual(M.bt709_limited, (ColorSpace{ .standard = .bt709, .range = .limited }).matrix(1080));
    try testing.expectEqual(M.bt709_full, (ColorSpace{ .standard = .bt709, .range = .full }).matrix(1080));
    try testing.expectEqual(M.bt601_limited, (ColorSpace{ .standard = .bt601_ntsc }).matrix(1080)); // tagged 601 wins over height
    try testing.expectEqual(M.bt601_full, (ColorSpace{ .standard = .bt601_pal, .range = .full }).matrix(480));
    try testing.expectEqual(M.bt709_limited, (ColorSpace{ .standard = .bt2020 }).matrix(2160));
    // Untagged: the ffmpeg/Chromium convention.
    try testing.expectEqual(M.bt709_limited, (ColorSpace{}).matrix(1080));
    try testing.expectEqual(M.bt709_limited, (ColorSpace{}).matrix(720));
    try testing.expectEqual(M.bt601_limited, (ColorSpace{}).matrix(576));
    try testing.expectEqual(M.bt601_full, (ColorSpace{ .range = .full }).matrix(480));
}
