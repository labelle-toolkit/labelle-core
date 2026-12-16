//! Generic Android seam: the running `ANativeActivity*` and a tap on the raw
//! `AInputEvent` stream (labelle-core#89).
//!
//! Nothing here is about one kind of device. A plugin that needs Android
//! input (for example a gamepad plugin) registers a listener; a plugin or the
//! engine that needs the activity (JNI calls, immersive mode) asks
//! `nativeActivity()`. The backend that owns the NativeActivity shell feeds
//! both sides:
//!
//!   * it registers a provider with `setNativeActivityProvider`, and
//!   * it offers every `AInputEvent` to `dispatchInputEvent` before its own
//!     handling, skipping that handling when a listener consumed the event.
//!
//! ## Compatibility
//!
//! `nativeActivity()` falls back to the deprecated `AndroidBackendContext`
//! (`android_backend.zig`) when no provider is set, so backends that only
//! register that context keep working unchanged.
//!
//! ## Threading
//!
//! Register providers and listeners from the game thread (plugin setup), the
//! same thread the NativeActivity glue delivers input on. Nothing here locks.

const std = @import("std");
const android_backend = @import("android_backend.zig");

/// The NDK's `AInputEvent` (android/input.h), opaque. A backend with its own
/// opaque declaration passes it through `@ptrCast`.
pub const AInputEvent = opaque {};

/// Returns the running `ANativeActivity*`, or null before the activity exists.
pub const NativeActivityProvider = *const fn () callconv(.c) ?*anyopaque;

/// Called with each raw input event. Returns true to consume it: later
/// listeners and the backend's own handling then skip it.
pub const InputEventListener = *const fn (event: *AInputEvent) bool;

/// How many listeners can be registered at once.
pub const max_input_event_listeners = 8;

var provider: ?NativeActivityProvider = null;
var listeners: [max_input_event_listeners]InputEventListener = undefined;
var listener_count: usize = 0;

/// Called by the backend that owns the NativeActivity shell, once at startup.
/// A later call replaces the provider.
pub fn setNativeActivityProvider(p: NativeActivityProvider) void {
    provider = p;
}

/// The running `ANativeActivity*` as an opaque pointer, or null when no
/// backend provides one (or the activity doesn't exist yet). Uses the
/// provider when one is set, else the deprecated `AndroidBackendContext`.
pub fn nativeActivity() ?*anyopaque {
    if (provider) |p| return p();
    if (android_backend.get()) |ctx| return ctx.get_native_activity();
    return null;
}

/// Add `listener` to the end of the list. Events are offered in registration
/// order. Adding a listener that is already registered does nothing.
pub fn addInputEventListener(listener: InputEventListener) error{TooManyInputEventListeners}!void {
    for (listeners[0..listener_count]) |l| if (l == listener) return;
    if (listener_count == max_input_event_listeners) return error.TooManyInputEventListeners;
    listeners[listener_count] = listener;
    listener_count += 1;
}

/// Remove `listener` if it is registered; keeps the others in order.
pub fn removeInputEventListener(listener: InputEventListener) void {
    for (listeners[0..listener_count], 0..) |l, i| {
        if (l != listener) continue;
        std.mem.copyForwards(InputEventListener, listeners[i .. listener_count - 1], listeners[i + 1 .. listener_count]);
        listener_count -= 1;
        return;
    }
}

/// Called by the backend for each `AInputEvent`, before its own handling.
/// Returns true when a listener consumed the event; the backend then reports
/// it handled and skips its own path. With no listeners this returns false.
///
/// The event goes to the listeners registered when the dispatch starts. A
/// listener that adds or removes listeners (itself included) during the
/// dispatch changes only the next dispatch: no listener is skipped or called
/// twice for this event.
pub fn dispatchInputEvent(event: *AInputEvent) bool {
    const count = listener_count;
    const snapshot = listeners;
    for (snapshot[0..count]) |l| {
        if (l(event)) return true;
    }
    return false;
}

/// Clear the provider and every listener. For tests.
pub fn reset() void {
    provider = null;
    listener_count = 0;
}

// ── Tests ───────────────────────────────────────────────────────────

const testing = std.testing;

fn fakeEvent() *AInputEvent {
    const S = struct {
        var byte: u8 = 0;
    };
    return @ptrCast(&S.byte);
}

test "nativeActivity: null with nothing registered" {
    reset();
    android_backend.reset();
    defer reset();
    try testing.expect(nativeActivity() == null);
}

test "nativeActivity: the provider wins over the deprecated context" {
    reset();
    android_backend.reset();
    defer reset();
    defer android_backend.reset();

    const S = struct {
        var a: u8 = 0;
        var b: u8 = 0;
        fn fromProvider() callconv(.c) ?*anyopaque {
            return @ptrCast(&a);
        }
        fn fromContext() callconv(.c) ?*anyopaque {
            return @ptrCast(&b);
        }
        fn noop(_: ?*anyopaque) callconv(.c) void {}
        fn noop0() callconv(.c) void {}
    };

    android_backend.registerAndroidBackend(.{
        .get_native_activity = &S.fromContext,
        .gamepad_init = &S.noop,
        .gamepad_shutdown = &S.noop0,
    });
    // Only the deprecated context: it is used.
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&S.b)), nativeActivity());

    setNativeActivityProvider(&S.fromProvider);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&S.a)), nativeActivity());
}

test "dispatchInputEvent: false with no listeners" {
    reset();
    defer reset();
    try testing.expect(!dispatchInputEvent(fakeEvent()));
}

test "dispatchInputEvent: listeners run in order and the first consumer stops it" {
    reset();
    defer reset();

    const S = struct {
        var calls: [4]u8 = undefined;
        var n: usize = 0;
        fn first(_: *AInputEvent) bool {
            calls[n] = 1;
            n += 1;
            return false;
        }
        fn second(_: *AInputEvent) bool {
            calls[n] = 2;
            n += 1;
            return true;
        }
        fn third(_: *AInputEvent) bool {
            calls[n] = 3;
            n += 1;
            return true;
        }
    };
    S.n = 0;

    try addInputEventListener(&S.first);
    try addInputEventListener(&S.second);
    try addInputEventListener(&S.third);
    try testing.expect(dispatchInputEvent(fakeEvent()));
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, S.calls[0..S.n]);

    // Without the consumer, every listener runs and nothing is consumed...
    removeInputEventListener(&S.second);
    removeInputEventListener(&S.third);
    S.n = 0;
    try testing.expect(!dispatchInputEvent(fakeEvent()));
    try testing.expectEqualSlices(u8, &.{1}, S.calls[0..S.n]);
}

test "dispatchInputEvent: a listener removing itself skips no one and repeats no one" {
    reset();
    defer reset();

    const S = struct {
        var calls: [8]u8 = undefined;
        var n: usize = 0;
        fn a(_: *AInputEvent) bool {
            calls[n] = 1;
            n += 1;
            removeInputEventListener(&a);
            return false;
        }
        fn b(_: *AInputEvent) bool {
            calls[n] = 2;
            n += 1;
            return false;
        }
        fn c(_: *AInputEvent) bool {
            calls[n] = 3;
            n += 1;
            return false;
        }
    };
    S.n = 0;

    try addInputEventListener(&S.a);
    try addInputEventListener(&S.b);
    try addInputEventListener(&S.c);
    try testing.expect(!dispatchInputEvent(fakeEvent()));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, S.calls[0..S.n]);

    // The removal applies from the next dispatch on.
    S.n = 0;
    try testing.expect(!dispatchInputEvent(fakeEvent()));
    try testing.expectEqualSlices(u8, &.{ 2, 3 }, S.calls[0..S.n]);
}

test "dispatchInputEvent: after A removes itself, B still consumes the event" {
    reset();
    defer reset();

    const S = struct {
        var calls: [8]u8 = undefined;
        var n: usize = 0;
        fn a(_: *AInputEvent) bool {
            calls[n] = 1;
            n += 1;
            removeInputEventListener(&a);
            return false;
        }
        fn b(_: *AInputEvent) bool {
            calls[n] = 2;
            n += 1;
            return true;
        }
        fn c(_: *AInputEvent) bool {
            calls[n] = 3;
            n += 1;
            return false;
        }
    };
    S.n = 0;

    try addInputEventListener(&S.a);
    try addInputEventListener(&S.b);
    try addInputEventListener(&S.c);
    try testing.expect(dispatchInputEvent(fakeEvent()));
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, S.calls[0..S.n]);
}

test "dispatchInputEvent: removing or adding another listener applies from the next dispatch" {
    reset();
    defer reset();

    const S = struct {
        var calls: [8]u8 = undefined;
        var n: usize = 0;
        fn a(_: *AInputEvent) bool {
            calls[n] = 1;
            n += 1;
            removeInputEventListener(&b);
            addInputEventListener(&d) catch unreachable;
            return false;
        }
        fn b(_: *AInputEvent) bool {
            calls[n] = 2;
            n += 1;
            return false;
        }
        fn c(_: *AInputEvent) bool {
            calls[n] = 3;
            n += 1;
            return false;
        }
        fn d(_: *AInputEvent) bool {
            calls[n] = 4;
            n += 1;
            return false;
        }
    };
    S.n = 0;

    try addInputEventListener(&S.a);
    try addInputEventListener(&S.b);
    try addInputEventListener(&S.c);
    // This event still goes to A, B and C, each once; D isn't called yet.
    try testing.expect(!dispatchInputEvent(fakeEvent()));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, S.calls[0..S.n]);

    // Next dispatch: B is gone and D runs (A re-adding D is a no-op).
    S.n = 0;
    try testing.expect(!dispatchInputEvent(fakeEvent()));
    try testing.expectEqualSlices(u8, &.{ 1, 3, 4 }, S.calls[0..S.n]);
}

test "addInputEventListener: duplicates are ignored, the list is bounded" {
    reset();
    defer reset();

    const S = struct {
        fn l(_: *AInputEvent) bool {
            return false;
        }
    };
    try addInputEventListener(&S.l);
    try addInputEventListener(&S.l);
    try testing.expectEqual(@as(usize, 1), listener_count);

    // Fill the rest with distinct listeners generated at comptime.
    inline for (1..max_input_event_listeners) |i| {
        const G = struct {
            fn l(_: *AInputEvent) bool {
                return i == 0;
            }
        };
        try addInputEventListener(&G.l);
    }
    const Extra = struct {
        fn l(_: *AInputEvent) bool {
            return true;
        }
    };
    try testing.expectError(error.TooManyInputEventListeners, addInputEventListener(&Extra.l));

    // Removing an unknown listener is a no-op.
    removeInputEventListener(&Extra.l);
    try testing.expectEqual(@as(usize, max_input_event_listeners), listener_count);
}
