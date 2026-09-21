//! Cancellable subprocess I/O. No shell, no inherited Holodex credentials, bounded output.
const std = @import("std");
const Self = @This();
const Allocator = std.mem.Allocator;
const compat = @import("compat.zig");

fn nowMs() i64 {
    return std.Io.Timestamp.now(compat.io(), .awake).toMilliseconds();
}

child: std.process.Child,
env: std.process.Environ.Map,
stop: *const std.atomic.Value(bool),

fn executable(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return false;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return std.c.access(@ptrCast(&buf), @intCast(std.c.X_OK)) == 0;
}

fn resolveExecutable(alloc: Allocator, name: []const u8, path: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return alloc.dupe(u8, name);
    var entries = std.mem.splitScalar(u8, path, ':');
    while (entries.next()) |dir| {
        if (dir.len == 0) continue;
        const candidate = try std.fmt.allocPrint(alloc, "{s}/{s}", .{ dir, name });
        if (executable(candidate)) return candidate;
        alloc.free(candidate);
    }
    return error.FileNotFound;
}

pub fn init(alloc: Allocator, argv: []const []const u8, stop: *const std.atomic.Value(bool)) !Self {
    var env = try compat.environMap(alloc);
    errdefer env.deinit();
    _ = env.orderedRemove("HOLODEX_API_KEY");
    // Finder launches do not inherit a login shell PATH. Include conventional tool locations.
    const path = try std.fmt.allocPrint(alloc, "{s}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin", .{env.get("PATH") orelse ""});
    defer alloc.free(path);
    try env.put("PATH", path);
    const resolved = try resolveExecutable(alloc, argv[0], path);
    defer alloc.free(resolved);
    const argv_copy = try alloc.dupe([]const u8, argv);
    defer alloc.free(argv_copy);
    argv_copy[0] = resolved;
    const child = try std.process.spawn(compat.io(), .{
        .argv = argv_copy,
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        // Never retain decoder diagnostics: URLs can contain signed tokens and headers.
        .stderr = .ignore,
        .pgid = 0,
    });
    return .{ .child = child, .env = env, .stop = stop };
}

pub fn deinit(self: *Self) void {
    if (self.child.id) |id| {
        std.posix.kill(-id, std.posix.SIG.KILL) catch {};
        _ = self.child.wait(compat.io()) catch {};
    }
    self.env.deinit();
}

pub fn read(self: *Self, buffer: []u8, deadline: i64) !usize {
    while (!self.stop.load(.acquire)) {
        if (nowMs() > deadline) return error.MediaProcessTimeout;
        var fds = [_]std.posix.pollfd{.{ .fd = self.child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 100) == 0) continue;
        return self.child.stdout.?.readStreaming(compat.io(), &.{buffer}) catch |err| switch (err) {
            error.EndOfStream => 0,
            else => err,
        };
    }
    return error.MediaCancelled;
}

/// EOF is not proof of child exit. Poll the child so even a tool that closes
/// stdout and hangs cannot block config reload or app shutdown indefinitely.
pub fn wait(self: *Self) !std.process.Child.Term {
    const deadline = nowMs() + 5000;
    while (!self.stop.load(.acquire)) {
        var status: c_int = 0;
        const pid = std.c.waitpid(self.child.id.?, &status, std.c.W.NOHANG);
        if (pid == self.child.id.?) {
            if (self.child.stdout) |file| file.close(compat.io());
            self.child.stdout = null;
            self.child.id = null;
            if ((status & 0x7f) == 0) return .{ .exited = @intCast((status >> 8) & 0xff) };
            return .{ .signal = @fromBackingInt(@intCast(status & 0x7f)) };
        }
        if (nowMs() >= deadline) return error.MediaProcessTimeout;
        std.Io.sleep(compat.io(), .fromMilliseconds(10), .awake) catch {};
    }
    return error.MediaCancelled;
}

pub fn output(alloc: Allocator, args: []const []const u8, stop: *const std.atomic.Value(bool)) ![]u8 {
    var process = try init(alloc, args, stop);
    defer process.deinit();
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(alloc);
    const deadline = nowMs() + 45_000;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = try process.read(&buf, deadline);
        if (n == 0) break;
        if (bytes.items.len + n > 4 * 1024 * 1024) return error.MediaMetadataTooLarge;
        try bytes.appendSlice(alloc, buf[0..n]);
    }
    // wait() closes Child's pipe handles. deinit may safely call kill after wait.
    const term = try process.wait();
    if (term != .exited or term.exited != 0) return error.MediaProcessFailed;
    return bytes.toOwnedSlice(alloc);
}

test "resolveExecutable finds executables and skips non-executables" {
    const a = std.testing.allocator;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(compat.io(), ".", a);
    defer a.free(root);

    const tool = try std.fmt.allocPrint(a, "{s}/tool", .{root});
    defer a.free(tool);
    var file = try std.Io.Dir.cwd().createFile(compat.io(), tool, .{});
    file.close(compat.io());
    const tool_z = try std.fmt.allocPrintSentinel(a, "{s}", .{tool}, 0);
    defer a.free(tool_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(tool_z, 0o755));

    const plain = try std.fmt.allocPrint(a, "{s}/plain", .{root});
    defer a.free(plain);
    try std.Io.Dir.cwd().createDirPath(compat.io(), plain);
    const plain_tool = try std.fmt.allocPrint(a, "{s}/tool", .{plain});
    defer a.free(plain_tool);
    var skipped = try std.Io.Dir.cwd().createFile(compat.io(), plain_tool, .{});
    skipped.close(compat.io());

    const path = try std.fmt.allocPrint(a, "/nonexistent-dir:{s}:{s}", .{ plain, root });
    defer a.free(path);
    const found = try resolveExecutable(a, "tool", path);
    defer a.free(found);
    try std.testing.expectEqualStrings(tool, found);

    try std.testing.expectError(error.FileNotFound, resolveExecutable(a, "missing-tool", path));

    const direct = try resolveExecutable(a, "/bin/echo", path);
    defer a.free(direct);
    try std.testing.expectEqualStrings("/bin/echo", direct);
}

test "output collects child stdout through end of stream" {
    const a = std.testing.allocator;
    var stop: std.atomic.Value(bool) = .init(false);
    const result = try output(a, &.{ "/bin/echo", "hello" }, &stop);
    defer a.free(result);
    try std.testing.expectEqualStrings("hello\n", result);
}
