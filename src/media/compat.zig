const std = @import("std");
const builtin = @import("builtin");

var threaded_state: std.atomic.Value(u8) = .init(0);
var threaded: std.Io.Threaded = undefined;

pub fn io() std.Io {
    if (builtin.is_test) return std.testing.io;
    while (true) switch (threaded_state.load(.acquire)) {
        0 => {
            if (threaded_state.cmpxchgStrong(0, 1, .acq_rel, .monotonic) == null) {
                threaded = .init(std.heap.c_allocator, .{});
                threaded_state.store(2, .release);
            }
        },
        1 => std.Thread.yield() catch {},
        else => return threaded.io(),
    };
}

pub fn nowMs() i64 {
    if (builtin.is_test) return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
    var ts: std.c.timespec = undefined;
    std.debug.assert(std.c.clock_gettime(.MONOTONIC, &ts) == 0);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

pub fn sleepMs(ms: u64) void {
    if (builtin.is_test) {
        std.Io.sleep(std.testing.io, .fromMilliseconds(ms), .awake) catch {};
        return;
    }
    var req: std.c.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    while (std.c.nanosleep(&req, &req) != 0) {}
}

pub fn environMap(alloc: std.mem.Allocator) !std.process.Environ.Map {
    if (builtin.is_test) return std.testing.environ.createMap(alloc);
    if (builtin.os.tag == .windows or builtin.os.tag == .wasi) return .init(alloc);
    const environ: std.process.Environ = .{ .block = .{ .slice = std.c.environ[0..len: {
        var len: usize = 0;
        while (std.c.environ[len]) |_| : (len += 1) {}
        break :len len;
    } :null] } };
    return environ.createMap(alloc);
}

pub fn envVarOwned(alloc: std.mem.Allocator, key: []const u8) !?[]u8 {
    var map = try environMap(alloc);
    defer map.deinit();
    const value = map.get(key) orelse return null;
    return try alloc.dupe(u8, value);
}

pub fn readToEndAlloc(file: std.Io.File, alloc: std.mem.Allocator, max_bytes: usize) ![]u8 {
    var result: std.ArrayList(u8) = .empty;
    defer result.deinit(alloc);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io(), &.{buf[0..]}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };
        if (n == 0) continue;
        if (result.items.len + n > max_bytes) return error.FileTooBig;
        try result.appendSlice(alloc, buf[0..n]);
    }
    return result.toOwnedSlice(alloc);
}
