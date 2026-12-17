//! Platform contract: the boundary between a platform provider and a
//! renderer (labelle-core#93, epic labelle-bgfx#301).
//!
//! A *platform provider* (labelle-android, labelle-web, ...) owns the native
//! window, the run loop and the platform services. A *renderer* (bgfx, wgpu,
//! ...) draws into the surface the provider lends it. Neither depends on the
//! other: both depend on this file, and the assembler wires the provider the
//! project selected into the generated game. Core does no provider
//! discovery, no JNI and no toolchain configuration.
//!
//! ## Surface lifecycle
//!
//! The renderer registers `RendererHooks` with `setRendererHooks`. The
//! provider reports what happens with `surfaceCreated`, `surfaceResized`,
//! `surfaceDestroyed`, `paused`, `resumed` and `teardown`, and this module
//! calls the hooks in a well-formed order:
//!
//!   * the provider owns the native window. `NativeSurface.handle` is
//!     borrowed from `surface_created` until `surface_destroyed` returns, and
//!     the renderer must release everything that uses it before returning;
//!   * a surface replacement always reaches the renderer as
//!     `surface_destroyed` and then `surface_created`, even when the provider
//!     reports a new surface without destroying the old one;
//!   * hooks registered while a surface exists get `surface_created` at once,
//!     so registration order between provider and renderer does not matter;
//!   * `teardown` destroys the current surface first, then calls the
//!     renderer's `teardown` hook, then forgets the hooks.
//!
//! A renderer maps these hooks onto its window's optional
//! `surfaceLost` / `surfaceRestored` (`window_contract.zig`). This contract
//! adds no new meaning to them.
//!
//! Web providers need none of this: the canvas is the window. Their only
//! service is persistence, which the engine's storage interface covers.
//!
//! ## Optional services
//!
//! A provider may offer services as public declarations on its module. A
//! renderer checks them at comptime with `hasService` and degrades when one
//! is missing (for example, its mixer runs silent without `audio_output`).
//!
//! ## Threading
//!
//! The provider owns the run loop and reports every event from the app
//! (render) thread, never from the platform's UI thread. Nothing here locks.
//!
//! A hook must not call back into the provider side (`surfaceCreated`,
//! `teardown`, ...) or `setRendererHooks`: that would re-enter this module
//! while it is still delivering the event.
//!
//! ## Compatibility
//!
//! `PLATFORM_CONTRACT_VERSION` changes only when an existing hook or service
//! changes meaning. New optional hooks and services are added with defaults,
//! so older renderers and providers keep working.

const std = @import("std");

pub const PLATFORM_CONTRACT_VERSION: u32 = 1;

/// A native surface lent by the provider: an `ANativeWindow*` on Android,
/// for example. `width` and `height` are in pixels.
pub const NativeSurface = extern struct {
    handle: *anyopaque,
    width: i32,
    height: i32,
};

/// The renderer's side of the surface lifecycle. Only `surface_created` and
/// `surface_destroyed` are required.
pub const RendererHooks = struct {
    surface_created: *const fn (surface: NativeSurface) void,
    /// Release everything that uses the surface before returning.
    surface_destroyed: *const fn () void,
    surface_resized: ?*const fn (width: i32, height: i32) void = null,
    paused: ?*const fn () void = null,
    resumed: ?*const fn () void = null,
    teardown: ?*const fn () void = null,
};

var hooks: ?RendererHooks = null;
var current: ?NativeSurface = null;
var is_paused: bool = false;

// ── Renderer side ───────────────────────────────────────────────────

/// Register the renderer's hooks, replacing any earlier ones. When a surface
/// already exists, the earlier hooks first get `surface_destroyed` (they
/// must give the surface back), then the new ones get `surface_created`
/// with it at once. A renderer that registers while the app is paused gets
/// only `surface_created`: it asks `isPaused()` for the pause state.
pub fn setRendererHooks(h: RendererHooks) void {
    if (current) |_| if (hooks) |old| old.surface_destroyed();
    hooks = h;
    if (current) |s| h.surface_created(s);
}

/// The surface lent to the renderer right now, if any.
pub fn currentSurface() ?NativeSurface {
    return current;
}

/// Whether the provider reported the app as paused and not yet resumed.
pub fn isPaused() bool {
    return is_paused;
}

// ── Provider side ───────────────────────────────────────────────────

/// A new native surface is ready. If one was already lent, the renderer
/// first gets `surface_destroyed` for it.
pub fn surfaceCreated(s: NativeSurface) void {
    if (current != null) surfaceDestroyed();
    current = s;
    if (hooks) |h| h.surface_created(s);
}

/// The current surface changed size. Ignored without a surface.
pub fn surfaceResized(width: i32, height: i32) void {
    const s = &(current orelse return);
    if (s.width == width and s.height == height) return;
    s.width = width;
    s.height = height;
    if (hooks) |h| if (h.surface_resized) |f| f(width, height);
}

/// The current surface is going away. The renderer releases it before this
/// returns; after that the provider may free it. Ignored without a surface.
pub fn surfaceDestroyed() void {
    if (current == null) return;
    if (hooks) |h| h.surface_destroyed();
    current = null;
}

/// The app lost the foreground. Repeated calls are ignored.
pub fn paused() void {
    if (is_paused) return;
    is_paused = true;
    if (hooks) |h| if (h.paused) |f| f();
}

/// The app is back in the foreground. Ignored unless paused.
pub fn resumed() void {
    if (!is_paused) return;
    is_paused = false;
    if (hooks) |h| if (h.resumed) |f| f();
}

/// The app is ending: destroy the surface, tell the renderer, then forget
/// the hooks.
pub fn teardown() void {
    surfaceDestroyed();
    if (hooks) |h| if (h.teardown) |f| f();
    reset();
}

/// Forget the hooks, the surface and the pause state. For tests.
pub fn reset() void {
    hooks = null;
    current = null;
    is_paused = false;
}

// ── Optional services ───────────────────────────────────────────────

/// Audio output device. `ensureStarted(mix: MixCallback, sample_rate: u32,
/// channels: u8) bool`, `stop() void`, `framesMixed() u64`.
pub const audio_output_decls = [_][]const u8{ "ensureStarted", "stop", "framesMixed" };

/// Fills `out` (interleaved samples, `channels` per frame).
pub const MixCallback = *const fn (out: []i16, channels: u8) void;

/// Packaged asset access (APK assets on Android). `openAsset(path: []const u8)
/// ?AssetFd`, `closeAsset(AssetFd) void`.
pub const asset_decls = [_][]const u8{ "openAsset", "closeAsset" };

/// A packaged asset as a byte range of an open file descriptor.
pub const AssetFd = struct {
    fd: i32,
    start: i64,
    len: i64,
};

/// Whether `P` declares every name in `decls`.
pub fn hasService(comptime P: type, comptime decls: []const []const u8) bool {
    return comptime missingServiceDecls(P, decls).len == 0;
}

/// The names in `decls` that `P` does not declare.
pub fn missingServiceDecls(comptime P: type, comptime decls: []const []const u8) []const []const u8 {
    comptime {
        var missing: []const []const u8 = &.{};
        for (decls) |d| {
            if (!@hasDecl(P, d)) missing = missing ++ [_][]const u8{d};
        }
        return missing;
    }
}

// ── Tests ───────────────────────────────────────────────────────────
// A fake renderer records the hooks it receives; the tests play the
// provider.

const testing = std.testing;

const FakeRenderer = struct {
    var log: [32]u8 = undefined;
    var len: usize = 0;
    var handle: ?*anyopaque = null;
    var width: i32 = 0;

    fn put(c: u8) void {
        log[len] = c;
        len += 1;
    }
    fn created(s: NativeSurface) void {
        std.debug.assert(handle == null); // never two surfaces at once
        handle = s.handle;
        width = s.width;
        put('C');
    }
    fn destroyed() void {
        std.debug.assert(handle != null);
        handle = null;
        put('D');
    }
    fn resized(w: i32, _: i32) void {
        width = w;
        put('R');
    }
    fn onPause() void {
        put('P');
    }
    fn onResume() void {
        put('U');
    }
    fn onTeardown() void {
        put('T');
    }

    const all: RendererHooks = .{
        .surface_created = created,
        .surface_destroyed = destroyed,
        .surface_resized = resized,
        .paused = onPause,
        .resumed = onResume,
        .teardown = onTeardown,
    };

    fn begin() void {
        reset();
        len = 0;
        handle = null;
        width = 0;
    }
    fn seen() []const u8 {
        return log[0..len];
    }
};

var window_a: u8 = 0;
var window_b: u8 = 0;

fn surface(w: *u8, width: i32) NativeSurface {
    return .{ .handle = w, .width = width, .height = 480 };
}

test "platform: create, pause, resume, destroy, teardown" {
    FakeRenderer.begin();
    setRendererHooks(FakeRenderer.all);
    surfaceCreated(surface(&window_a, 800));
    try testing.expectEqual(@as(?*anyopaque, &window_a), FakeRenderer.handle);
    paused();
    surfaceDestroyed();
    try testing.expect(isPaused());
    try testing.expectEqual(@as(?NativeSurface, null), currentSurface());
    surfaceCreated(surface(&window_a, 800));
    resumed();
    teardown();
    try testing.expectEqualStrings("CPDCUDT", FakeRenderer.seen());
    try testing.expectEqual(@as(?*anyopaque, null), FakeRenderer.handle);
}

test "platform: a replacement surface destroys the old one first" {
    FakeRenderer.begin();
    setRendererHooks(FakeRenderer.all);
    surfaceCreated(surface(&window_a, 800));
    surfaceCreated(surface(&window_b, 1024));
    try testing.expectEqualStrings("CDC", FakeRenderer.seen());
    try testing.expectEqual(@as(?*anyopaque, &window_b), FakeRenderer.handle);
    try testing.expectEqual(@as(i32, 1024), FakeRenderer.width);
}

test "platform: hooks registered after the surface get it at once" {
    FakeRenderer.begin();
    surfaceCreated(surface(&window_a, 800));
    try testing.expectEqualStrings("", FakeRenderer.seen());
    setRendererHooks(FakeRenderer.all);
    try testing.expectEqualStrings("C", FakeRenderer.seen());
    try testing.expectEqual(@as(?*anyopaque, &window_a), FakeRenderer.handle);
}

const OtherRenderer = struct {
    var holds: ?*anyopaque = null;
    fn created(s: NativeSurface) void {
        holds = s.handle;
    }
    fn destroyed() void {
        holds = null;
    }
};

test "platform: replacing the hooks gives the surface back from the old renderer" {
    FakeRenderer.begin();
    OtherRenderer.holds = null;
    setRendererHooks(.{ .surface_created = OtherRenderer.created, .surface_destroyed = OtherRenderer.destroyed });
    surfaceCreated(surface(&window_a, 800));
    try testing.expectEqual(@as(?*anyopaque, &window_a), OtherRenderer.holds);
    setRendererHooks(FakeRenderer.all);
    try testing.expectEqual(@as(?*anyopaque, null), OtherRenderer.holds);
    try testing.expectEqual(@as(?*anyopaque, &window_a), FakeRenderer.handle);
    try testing.expectEqualStrings("C", FakeRenderer.seen());
    teardown();
}

test "platform: events with nothing to act on are ignored" {
    FakeRenderer.begin();
    setRendererHooks(FakeRenderer.all);
    surfaceDestroyed();
    surfaceResized(10, 10);
    resumed();
    paused();
    paused();
    surfaceCreated(surface(&window_a, 800));
    surfaceResized(800, 480);
    surfaceResized(640, 480);
    try testing.expectEqualStrings("PCR", FakeRenderer.seen());
    try testing.expectEqual(@as(i32, 640), currentSurface().?.width);
}

test "platform: only the required hooks" {
    FakeRenderer.begin();
    setRendererHooks(.{ .surface_created = FakeRenderer.created, .surface_destroyed = FakeRenderer.destroyed });
    surfaceCreated(surface(&window_a, 800));
    surfaceResized(640, 480);
    paused();
    resumed();
    teardown();
    try testing.expectEqualStrings("CD", FakeRenderer.seen());
}

test "platform: events before any renderer are tracked, not lost" {
    FakeRenderer.begin();
    surfaceCreated(surface(&window_a, 800));
    surfaceResized(1024, 480);
    paused();
    setRendererHooks(FakeRenderer.all);
    try testing.expectEqualStrings("C", FakeRenderer.seen());
    try testing.expectEqual(@as(i32, 1024), FakeRenderer.width);
    try testing.expect(isPaused());
    teardown();
}

test "platform: optional services are checked at comptime" {
    const Full = struct {
        pub fn ensureStarted(_: MixCallback, _: u32, _: u8) bool {
            return true;
        }
        pub fn stop() void {}
        pub fn framesMixed() u64 {
            return 0;
        }
        pub fn openAsset(_: []const u8) ?AssetFd {
            return null;
        }
        pub fn closeAsset(_: AssetFd) void {}
    };
    const Partial = struct {
        pub fn stop() void {}
    };
    try testing.expect(hasService(Full, &audio_output_decls));
    try testing.expect(hasService(Full, &asset_decls));
    try testing.expect(!hasService(Partial, &audio_output_decls));
    const missing = comptime missingServiceDecls(Partial, &audio_output_decls);
    try testing.expectEqual(@as(usize, 2), missing.len);
    try testing.expectEqualStrings("ensureStarted", missing[0]);
    try testing.expect(!hasService(struct {}, &asset_decls));
}
