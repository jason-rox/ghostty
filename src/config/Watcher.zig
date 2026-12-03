//! Watches configuration files for meaningful changes and requests reloads.
const std = @import("std");
const cli = @import("../cli.zig");
const global = @import("../global.zig");
const Config = @import("Config.zig");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.config_watcher);

const max_file_size = 1024 * 1024;

pub const Observation = union(enum) {
    missing,
    unreadable,
    present: u64,
};

pub const Decision = enum { none, reload, enter_defer };

pub const DecisionState = struct {
    candidate: ?u64 = null,
    deferring: bool = false,

    pub fn observe(
        self: *DecisionState,
        baselines: []const ?u64,
        observations: []const Observation,
    ) Decision {
        for (observations) |observation| {
            if (observation == .unreadable) {
                self.candidate = null;
                return .none;
            }
        }

        var deferred = false;
        for (baselines, observations) |baseline, observation| {
            if (baseline != null and observation == .missing) deferred = true;
        }
        if (deferred) {
            self.candidate = null;
            if (!self.deferring) {
                self.deferring = true;
                return .enter_defer;
            }
            return .none;
        }
        self.deferring = false;

        var changed = false;
        for (baselines, observations) |baseline, observation| {
            switch (observation) {
                .missing => {
                    if (baseline != null) changed = true;
                },
                .present => |value| {
                    if (baseline == null or baseline.? != value) changed = true;
                },
                .unreadable => unreachable,
            }
        }
        if (!changed) {
            self.candidate = null;
            return .none;
        }

        const digest = observationsDigest(observations);
        if (self.candidate != digest) {
            self.candidate = digest;
            return .none;
        }
        self.candidate = null;
        return .reload;
    }
};

fn observationsDigest(observations: []const Observation) u64 {
    var hash: std.hash.Wyhash = .init(0);
    for (observations) |observation| {
        const tag: u8 = switch (observation) {
            .missing => 0,
            .unreadable => 1,
            .present => 2,
        };
        hash.update(&.{tag});
        if (observation == .present) {
            const value = observation.present;
            hash.update(std.mem.asBytes(&value));
        }
        hash.update(&.{0xff});
    }
    return hash.final();
}

pub fn fingerprint(bytes: []const u8) u64 {
    var input = bytes;
    const bom: []const u8 = &.{ 0xef, 0xbb, 0xbf };
    if (std.mem.startsWith(u8, input, bom)) input = input[bom.len..];
    var reader: std.Io.Reader = .fixed(input);
    var iter: cli.args.LineIterator = .init(&reader);
    var hash: std.hash.Wyhash = .init(0);
    while (iter.next()) |arg| {
        hash.update(arg);
        hash.update(&.{0});
    }
    return hash.final();
}

pub const Notify = struct {
    context: *anyopaque,
    invoke: *const fn (context: *anyopaque) void,
};

const Entry = struct {
    path: [:0]const u8,
    baseline: ?u64,
};

alloc: Allocator,
mutex: std.Io.Mutex = .init,
entries: std.ArrayList(Entry) = .empty,
decision: DecisionState = .{},
notify: Notify,
thread: ?std.Thread = null,
stop: std.atomic.Value(bool) = .init(false),

pub fn init(alloc: Allocator, notify: Notify) @This() {
    return .{ .alloc = alloc, .notify = notify };
}

pub fn deinit(self: *@This()) void {
    self.stopThread();
    self.clearEntries();
    self.entries.deinit(self.alloc);
    self.* = undefined;
}

fn clearEntries(self: *@This()) void {
    for (self.entries.items) |entry| self.alloc.free(entry.path);
    self.entries.clearRetainingCapacity();
}

pub fn update(self: *@This(), config: *const Config) !void {
    self.stopThread();
    self.mutex.lockUncancelable(global.io());
    defer self.mutex.unlock(global.io());

    var old = self.entries;
    var used = try self.alloc.alloc(bool, old.items.len);
    defer self.alloc.free(used);
    @memset(used, false);

    var next: std.ArrayList(Entry) = .empty;
    errdefer {
        for (next.items) |entry| self.alloc.free(entry.path);
        next.deinit(self.alloc);
    }

    for (config._loaded_files.items) |path| {
        var duplicate = false;
        for (next.items) |entry| {
            if (std.mem.eql(u8, entry.path, path)) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;

        var existing: ?usize = null;
        for (old.items, 0..) |entry, i| {
            if (!used[i] and std.mem.eql(u8, entry.path, path)) {
                existing = i;
                break;
            }
        }
        if (existing) |i| {
            used[i] = true;
            try next.append(self.alloc, old.items[i]);
        } else {
            const copy = try self.alloc.dupeSentinel(u8, path, 0);
            errdefer self.alloc.free(copy);
            try next.append(self.alloc, .{ .path = copy, .baseline = baselineForPath(self.alloc, copy) });
        }
    }

    for (old.items, 0..) |entry, i| {
        if (!used[i]) self.alloc.free(entry.path);
    }
    old.deinit(self.alloc);
    self.entries = next;
    self.decision = .{};

    if (config.@"config-auto-reload" and self.entries.items.len != 0) {
        self.startThread();
    }
}

fn baselineForPath(alloc: Allocator, path: []const u8) ?u64 {
    return switch (observePath(alloc, path)) {
        .present => |value| value,
        else => null,
    };
}

fn observePath(alloc: Allocator, path: []const u8) Observation {
    const bytes = std.Io.Dir.cwd().readFileAlloc(global.io(), path, alloc, .limited(max_file_size)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return .missing,
        else => return .unreadable,
    };
    defer alloc.free(bytes);
    return .{ .present = fingerprint(bytes) };
}

pub fn poll(self: *@This()) void {
    self.mutex.lockUncancelable(global.io());
    if (self.entries.items.len == 0) {
        self.mutex.unlock(global.io());
        return;
    }

    const observations = self.alloc.alloc(Observation, self.entries.items.len) catch {
        self.mutex.unlock(global.io());
        return;
    };
    defer self.alloc.free(observations);
    for (self.entries.items, observations) |entry, *observation| {
        observation.* = observePath(self.alloc, entry.path);
    }

    const baselines = self.alloc.alloc(?u64, self.entries.items.len) catch {
        self.mutex.unlock(global.io());
        return;
    };
    defer self.alloc.free(baselines);
    for (self.entries.items, baselines) |entry, *baseline| baseline.* = entry.baseline;

    const action = self.decision.observe(baselines, observations);
    switch (action) {
        .none => {},
        .enter_defer => log.info("configuration file missing; automatic reload deferred", .{}),
        .reload => {
            for (self.entries.items, observations) |*entry, observation| {
                entry.baseline = switch (observation) {
                    .missing => null,
                    .present => |value| value,
                    .unreadable => unreachable,
                };
            }
        },
    }
    self.mutex.unlock(global.io());

    if (action == .reload) self.notify.invoke(self.notify.context);
}

fn startThread(self: *@This()) void {
    if (self.thread != null) return;
    self.stop.store(false, .release);
    self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch |err| {
        log.warn("configuration watcher thread failed to start err={}", .{err});
        return;
    };
}

fn stopThread(self: *@This()) void {
    const thread = self.thread orelse return;
    self.stop.store(true, .release);
    thread.join();
    self.thread = null;
    self.stop.store(false, .release);
}

fn threadMain(self: *@This()) void {
    while (!self.stop.load(.acquire)) {
        self.poll();
        var i: usize = 0;
        while (i < 25 and !self.stop.load(.acquire)) : (i += 1) {
            std.Io.sleep(global.io(), .fromMilliseconds(10), .awake) catch {};
        }
    }
}

test "config watcher fingerprint ignores meaningless edits" {
    const base = "background-media-opacity = 0.2\nbackground-media-url = https://youtu.be/abcdefghijk\n";
    const decorated = "\xef\xbb\xbf  background-media-opacity = 0.2\n\n# comment\n\tbackground-media-url = https://youtu.be/abcdefghijk  \n\n";
    try std.testing.expectEqual(fingerprint(base), fingerprint(decorated));
    try std.testing.expect(fingerprint(base) != fingerprint("background-media-opacity = 0.3\nbackground-media-url = https://youtu.be/abcdefghijk\n"));
    try std.testing.expect(fingerprint(base) != fingerprint("background-media-fit = cover\nbackground-media-url = https://youtu.be/abcdefghijk\n"));
    try std.testing.expect(fingerprint(base) != fingerprint("background-media-url = https://youtu.be/abcdefghijk\nbackground-media-opacity = 0.2\n"));
}

test "config watcher decision defers and stabilizes changes" {
    var state: DecisionState = .{};
    {
        const baselines = [_]?u64{1};
        const missing = [_]Observation{.missing};
        try std.testing.expectEqual(.enter_defer, state.observe(&baselines, &missing));
        try std.testing.expectEqual(.none, state.observe(&baselines, &missing));
        try std.testing.expectEqual(@as(?u64, 1), baselines[0]);
        const same = [_]Observation{.{ .present = 1 }};
        try std.testing.expectEqual(.none, state.observe(&baselines, &same));
        const different = [_]Observation{.{ .present = 2 }};
        try std.testing.expectEqual(.none, state.observe(&baselines, &different));
        try std.testing.expectEqual(.reload, state.observe(&baselines, &different));
    }
    {
        state = .{};
        const baselines = [_]?u64{null};
        const created = [_]Observation{.{ .present = 7 }};
        try std.testing.expectEqual(.none, state.observe(&baselines, &created));
        try std.testing.expectEqual(.reload, state.observe(&baselines, &created));
    }
    {
        state = .{};
        const baselines = [_]?u64{1};
        const unreadable = [_]Observation{.unreadable};
        try std.testing.expectEqual(.none, state.observe(&baselines, &unreadable));
        const changed = [_]Observation{.{ .present = 2 }};
        const original = [_]Observation{.{ .present = 1 }};
        try std.testing.expectEqual(.none, state.observe(&baselines, &changed));
        try std.testing.expectEqual(.none, state.observe(&baselines, &original));
        try std.testing.expectEqual(.none, state.observe(&baselines, &changed));
    }
}

const TestNotify = struct {
    count: usize = 0,
    fn invoke(context: *anyopaque) void {
        const self: *TestNotify = @ptrCast(@alignCast(context));
        self.count += 1;
    }
};

fn writeTmpFile(tmp: *std.testing.TmpDir, name: []const u8, data: []const u8) !void {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data });
}

fn tmpPath(alloc: Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try tmp.dir.realPathFile(std.testing.io, name, &buf)];
    return alloc.dupe(u8, path);
}

test "config watcher integration ignores whitespace deletion and reloads stable changes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeTmpFile(&tmp, "include", "background-media-opacity = 0.2\n");
    try writeTmpFile(&tmp, "config", "config-auto-reload = false\nconfig-file = include\nbackground-media-url = https://youtu.be/abcdefghijk\n");
    const main_path = try tmpPath(alloc, &tmp, "config");
    defer alloc.free(main_path);

    var config: Config = try .default(alloc);
    defer config.deinit();
    try config.loadFile(alloc, main_path);
    try config.loadRecursiveFiles(alloc);

    var notify: TestNotify = .{};
    var watcher: @This() = .init(alloc, .{ .context = &notify, .invoke = TestNotify.invoke });
    defer watcher.deinit();
    try watcher.update(&config);

    try writeTmpFile(&tmp, "config", "\n# comment\n  config-auto-reload = false  \nconfig-file = include\n\nbackground-media-url = https://youtu.be/abcdefghijk  \n");
    watcher.poll();
    watcher.poll();
    try std.testing.expectEqual(@as(usize, 0), notify.count);

    try writeTmpFile(&tmp, "config", "config-auto-reload = false\nconfig-file = include\nbackground-media-url = https://youtu.be/bcdefghijkl\n");
    watcher.poll();
    try std.testing.expectEqual(@as(usize, 0), notify.count);
    watcher.poll();
    try std.testing.expectEqual(@as(usize, 1), notify.count);

    try tmp.dir.deleteFile(std.testing.io, "config");
    watcher.poll();
    watcher.poll();
    try std.testing.expectEqual(@as(usize, 1), notify.count);

    try writeTmpFile(&tmp, "config", "config-auto-reload = false\nconfig-file = include\nbackground-media-url = https://youtu.be/bcdefghijkl\n");
    watcher.poll();
    watcher.poll();
    try std.testing.expectEqual(@as(usize, 1), notify.count);

    try writeTmpFile(&tmp, "config", "config-auto-reload = false\nconfig-file = include\nbackground-media-url = https://youtu.be/cdefghijklm\n");
    watcher.poll();
    watcher.poll();
    try std.testing.expectEqual(@as(usize, 2), notify.count);

    try writeTmpFile(&tmp, "include", "background-media-opacity = 0.3\n");
    watcher.poll();
    watcher.poll();
    try std.testing.expectEqual(@as(usize, 3), notify.count);
}

test {
    _ = DecisionState{};
}
