//! Renderer- and platform-neutral video frame helpers (labelle-bgfx#302,
//! epic labelle-bgfx#301): CPU YUV 4:2:0 → RGBA8 conversion and plane
//! tightening for GPU YUV upload. Pure Zig, no NDK, host-tested.
//!
//! This is the single source of truth for these helpers. Renderers (the
//! desktop and Android video paths) and platform decoders (labelle-android)
//! import them from here instead of from each other. They moved here
//! unchanged from labelle-android `src/video/{yuv,planes}.zig` (0.8.x),
//! which keeps its copies only until it re-exports these.

pub const yuv = @import("video_frames/yuv.zig");
pub const planes = @import("video_frames/planes.zig");
/// Stream colour metadata → `yuv.Matrix` (moved from labelle-android
/// `video.ColorSpace`).
pub const ColorSpace = @import("video_frames/color_space.zig").ColorSpace;

test {
    _ = yuv;
    _ = planes;
    _ = @import("video_frames/color_space.zig");
}
