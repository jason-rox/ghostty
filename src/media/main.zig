//! Shared background media playback. Renderers hold immutable, reference-counted frames.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
pub const Settings = @import("Settings.zig");
const Process = @import("Process.zig");
const Cache = @import("Cache.zig");
const Http = @import("Http.zig");
const log = std.log.scoped(.background_media);
const compat = @import("compat.zig");

fn nowMs() i64 {
    return std.Io.Timestamp.now(compat.io(), .awake).toMilliseconds();
}

fn sleepMs(ms: u64) void {
    std.Io.sleep(compat.io(), .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

const alloc = std.heap.c_allocator;

pub const Viewport = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    surface_width: f32 = 0,
    surface_height: f32 = 0,

    pub fn scaled(self: Viewport, width: f32, height: f32) Viewport {
        if (self.width <= 0 or self.height <= 0 or self.surface_width <= 0 or self.surface_height <= 0)
            return .{ .width = width, .height = height, .surface_width = width, .surface_height = height };
        const sx = width / self.surface_width;
        const sy = height / self.surface_height;
        return .{ .x = self.x * sx, .y = self.y * sy, .width = self.width * sx, .height = self.height * sy, .surface_width = width, .surface_height = height };
    }
};
pub const Frame = struct {
    refs: std.atomic.Value(usize) = .init(1),
    sequence: u64,
    width: u32,
    height: u32,
    nv12: bool,
    full_range: bool,
    data: []u8,
    timestamp: f64,
    pub fn retain(self: *Frame) *Frame {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }
    pub fn release(self: *Frame) void {
        if (self.refs.fetchSub(1, .acq_rel) == 1) {
            alloc.free(self.data);
            alloc.destroy(self);
        }
    }
};

const UpcomingArtwork = struct {
    id: []const u8,
    live_status: ?[]const u8 = null,
    thumbnail: ?[]const u8 = null,

    fn url(self: UpcomingArtwork, expected_id: []const u8) ![]const u8 {
        if (!std.mem.eql(u8, self.id, expected_id)) return error.UnexpectedYoutubeVideo;
        if (!optionalStringEql(self.live_status, "is_upcoming")) return error.StreamNotUpcoming;
        const address = self.thumbnail orelse return error.MissingArtwork;
        const uri = std.Uri.parse(address) catch return error.InvalidArtworkUrl;
        if ((!std.mem.eql(u8, uri.scheme, "https") and !std.mem.eql(u8, uri.scheme, "http")) or
            uri.host == null or uri.host.?.isEmpty() or uri.user != null or uri.password != null or
            std.mem.indexOfAny(u8, address, "\x00\r\n") != null) return error.InvalidArtworkUrl;
        return address;
    }
};

pub const DecodeDecision = struct {
    os: std.Target.Os.Tag,
    hardware_acceleration: Settings.Acceleration,
    software: bool,
    alpha: bool,
    scale_vt: bool,
    pix_fmt: []const u8,
    color_space: []const u8,
};

/// VideoToolbox is only color-correct for 8-bit 4:2:0 sources with explicit
/// color metadata. Untagged input is left on the software path because
/// VideoToolbox otherwise keeps BT.601 coefficients while swscale converts.
pub fn useVideoToolbox(input: DecodeDecision) bool {
    if (input.os != .macos or input.hardware_acceleration != .auto or
        input.software or input.alpha or !input.scale_vt) return false;
    if (!std.mem.eql(u8, input.pix_fmt, "yuv420p") and
        !std.mem.eql(u8, input.pix_fmt, "yuvj420p") and
        !std.mem.eql(u8, input.pix_fmt, "nv12")) return false;
    return input.color_space.len != 0 and !std.mem.eql(u8, input.color_space, "unknown");
}

pub fn scaleVtProbeAvailable(output: []const u8) bool {
    return std.mem.indexOf(u8, output, "Filter scale_vt") != null;
}

var scale_vt_mutex: std.Io.Mutex = .init;
var scale_vt_cache: std.StringHashMapUnmanaged(bool) = .empty;

fn scaleVtAvailable(ffmpeg: []const u8, stop: *const std.atomic.Value(bool)) bool {
    scale_vt_mutex.lockUncancelable(compat.io());
    if (scale_vt_cache.get(ffmpeg)) |cached| {
        scale_vt_mutex.unlock(compat.io());
        return cached;
    }
    scale_vt_mutex.unlock(compat.io());

    const output = Process.output(alloc, &.{ ffmpeg, "-hide_banner", "-h", "filter=scale_vt" }, stop) catch "";
    defer if (output.len != 0) alloc.free(output);
    const available = scaleVtProbeAvailable(output);

    scale_vt_mutex.lockUncancelable(compat.io());
    defer scale_vt_mutex.unlock(compat.io());
    const key = alloc.dupe(u8, ffmpeg) catch return available;
    scale_vt_cache.put(alloc, key, available) catch alloc.free(key);
    return available;
}

/// Reference conversion mirrored by the Metal and GLSL background-media shaders.
pub fn nv12RgbReference(y_byte: u8, u_byte: u8, v_byte: u8, full_range: bool) [3]u8 {
    var y = @as(f32, @floatFromInt(y_byte)) / 255.0;
    var u = @as(f32, @floatFromInt(u_byte)) / 255.0;
    var v = @as(f32, @floatFromInt(v_byte)) / 255.0;
    if (full_range) {
        u -= 128.0 / 255.0;
        v -= 128.0 / 255.0;
    } else {
        y = (y - 16.0 / 255.0) * (255.0 / 219.0);
        u = (u - 128.0 / 255.0) * (255.0 / 224.0);
        v = (v - 128.0 / 255.0) * (255.0 / 224.0);
    }
    const rgb = [3]f32{
        y + 1.5748 * v,
        y - 0.187324 * u - 0.468124 * v,
        y + 1.8556 * u,
    };
    var out: [3]u8 = undefined;
    for (rgb, &out) |c, *dst| dst.* = @intFromFloat(@round(std.math.clamp(c, 0.0, 1.0) * 255.0));
    return out;
}

fn appendHwAccelArgs(
    a: std.mem.Allocator,
    args: *std.ArrayList([]const u8),
    vt: bool,
    software: bool,
    alpha: bool,
    acceleration: Settings.Acceleration,
) !void {
    if (vt) {
        try args.appendSlice(a, &.{ "-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld" });
    } else if (!software and !alpha and acceleration == .auto) {
        try args.appendSlice(a, &.{ "-hwaccel", "auto" });
    }
}

pub const Manager = struct {
    mutex: std.Io.Mutex = .init,
    players: std.ArrayList(*Player) = .empty,
    key: ?[]u8 = null,
    key_error: bool = false,
    network: ?[]u8 = null,
    sequence: std.atomic.Value(u64) = .init(0),
    revision: u64 = 0,
    teardowns: std.atomic.Value(usize) = .init(0),

    pub fn deinit(self: *Manager) void {
        while (self.teardowns.load(.acquire) != 0) sleepMs(1);
        std.debug.assert(self.players.items.len == 0);
        self.players.deinit(alloc);
        if (self.key) |key| {
            @memset(key, 0);
            alloc.free(key);
        }
        if (self.network) |network| alloc.free(network);
    }
    pub fn acquire(self: *Manager, settings: Settings) !?*Player {
        if (settings.source == .none) return null;
        try settings.validate();
        var identity_settings = settings;
        // Compositing does not change playback; fit is per-viewport.
        identity_settings.opacity = 1;
        identity_settings.fit = .cover;
        const serialized = try std.json.Stringify.valueAlloc(alloc, identity_settings, .{});
        defer alloc.free(serialized);
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        for (self.players.items) |player| {
            if (std.mem.eql(u8, serialized, player.identity) and player.revision == (if (settings.source == .holodex) self.revision else 0)) {
                player.users += 1;
                return player;
            }
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        errdefer arena.deinit();
        const parsed = try std.json.parseFromSlice(Settings, arena.allocator(), serialized, .{ .allocate = .alloc_always });
        const player = try alloc.create(Player);
        errdefer alloc.destroy(player);
        var key: ?[]const u8 = null;
        if (settings.source == .holodex) {
            if (self.key_error) return error.HolodexCredentialStoreUnavailable;
            key = if (self.key) |value| try arena.allocator().dupe(u8, value) else (compat.envVarOwned(arena.allocator(), "HOLODEX_API_KEY") catch null) orelse null;
        }
        const identity = try arena.allocator().dupe(u8, serialized);
        player.* = .{
            .arena = arena,
            .settings = parsed.value,
            .identity = identity,
            .revision = if (settings.source == .holodex) self.revision else 0,
            .key = key,
            .manager = self,
        };
        try self.players.append(alloc, player);
        errdefer _ = self.players.pop();
        player.thread = try std.Thread.spawn(.{}, Player.run, .{player});
        return player;
    }
    pub fn release(self: *Manager, player: *Player) void {
        self.mutex.lockUncancelable(compat.io());
        player.users -= 1;
        if (player.users != 0) {
            self.mutex.unlock(compat.io());
            return;
        }
        for (self.players.items, 0..) |p, i| if (p == player) {
            _ = self.players.swapRemove(i);
            break;
        };
        self.mutex.unlock(compat.io());
        _ = self.teardowns.fetchAdd(1, .monotonic);
        if (std.Thread.spawn(.{}, teardownThread, .{ self, player })) |thread| {
            thread.detach();
        } else |_| {
            _ = self.teardowns.fetchSub(1, .acq_rel);
            teardown(player);
        }
    }

    fn teardownThread(self: *Manager, player: *Player) void {
        teardown(player);
        _ = self.teardowns.fetchSub(1, .acq_rel);
    }

    fn teardown(player: *Player) void {
        player.stop.store(true, .release);
        if (player.thread) |thread| thread.join();
        if (player.download) |download| download.release();
        if (player.frame) |frame| frame.release();
        if (player.key) |key| @memset(@constCast(key), 0);
        player.viewports.deinit(alloc);
        player.arena.deinit();
        alloc.destroy(player);
    }
    /// Frontends resolve the native credential store asynchronously, then reload config.
    pub fn setKey(self: *Manager, key: ?[]const u8, failed: bool) !void {
        const copy = if (key) |k| try alloc.dupe(u8, try validateKey(k)) else null;
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        if (self.key) |old| {
            @memset(old, 0);
            alloc.free(old);
        }
        self.key = copy;
        self.key_error = failed;
        self.revision +%= 1;
    }

    pub fn setNetwork(self: *Manager, name: ?[]const u8) !void {
        const copy = if (name) |value|
            if (value.len == 0) null else try alloc.dupe(u8, value)
        else
            null;
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        if (self.network) |old| alloc.free(old);
        self.network = copy;
    }

    fn onNetwork(self: *Manager, required: []const u8) bool {
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        const current = self.network orelse return false;
        return std.mem.eql(u8, current, required);
    }

    pub fn wantsNetwork(self: *Manager) bool {
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        for (self.players.items) |player| if (player.settings.gatesNetwork()) return true;
        return false;
    }
};

pub const Playback = struct {
    pub const Refresh = struct {
        redraw: bool = false,
        current_error: ?anyerror = null,
        pending_error: ?anyerror = null,
    };

    manager: *Manager,
    current: ?*Player = null,
    pending: ?*Player = null,
    frame: ?*Frame = null,
    current_error: ?anyerror = null,
    pending_error: ?anyerror = null,

    pub fn deinit(self: *Playback, viewport_id: usize) void {
        self.clearPlayers(viewport_id);
        self.clearFrame();
    }

    pub fn needsContinuous(self: *const Playback) bool {
        if (self.pending != null) return true;
        const player = self.current orelse return false;
        return player.settings.source != .image or self.frame == null;
    }

    pub fn reset(self: *Playback, viewport_id: usize, settings: Settings) !void {
        const next = self.manager.acquire(settings) catch |err| {
            self.dropPending(viewport_id);
            if (self.frame == null) {
                if (self.current) |current| self.releasePlayer(viewport_id, current);
                self.current = null;
                self.current_error = null;
            }
            return err;
        };
        const player = next orelse {
            self.clearPlayers(viewport_id);
            self.clearFrame();
            self.current_error = null;
            self.pending_error = null;
            return;
        };
        if (self.current) |current| {
            if (player == current) {
                self.manager.release(player);
                self.dropPending(viewport_id);
                return;
            }
        }
        if (self.pending) |pending| {
            if (player == pending) {
                self.manager.release(player);
                return;
            }
        }
        if (self.current != null and self.frame != null) {
            self.dropPending(viewport_id);
            self.pending = player;
            self.pending_error = null;
            return;
        }
        if (self.current) |current| self.releasePlayer(viewport_id, current);
        self.dropPending(viewport_id);
        self.current = player;
        self.clearFrame();
        self.current_error = null;
        self.pending_error = null;
    }

    pub fn refresh(self: *Playback, viewport_id: usize, viewport: Viewport, fit: Settings.Fit) Refresh {
        var result: Refresh = .{};
        if (self.current) |player| {
            player.viewport(viewport_id, viewport, fit);
            if (player.getError()) |err| {
                if (self.current_error == null or self.current_error.? != err) {
                    self.current_error = err;
                    result.current_error = err;
                }
            }
        }
        if (self.pending) |player| {
            player.viewport(viewport_id, viewport, fit);
            if (player.getError()) |err| {
                if (self.pending_error == null or self.pending_error.? != err) {
                    self.pending_error = err;
                    result.pending_error = err;
                }
            }
            if (player.snapshot()) |frame| {
                if (self.current) |current| self.releasePlayer(viewport_id, current);
                self.current = player;
                self.pending = null;
                self.clearFrame();
                self.frame = frame;
                self.current_error = null;
                self.pending_error = null;
                result.redraw = true;
                return result;
            }
            if (player.isBlocked()) {
                if (self.current) |current| self.releasePlayer(viewport_id, current);
                self.current = player;
                self.pending = null;
                result.redraw = self.frame != null;
                self.clearFrame();
                self.current_error = null;
                self.pending_error = null;
                return result;
            }
        }
        const player = self.current orelse return result;
        if (player.isBlocked()) {
            result.redraw = self.frame != null;
            self.clearFrame();
            return result;
        }
        const frame = player.snapshot() orelse return result;
        if (self.frame) |old| {
            if (old.sequence == frame.sequence) {
                frame.release();
                return result;
            }
            old.release();
        }
        self.frame = frame;
        result.redraw = true;
        return result;
    }

    fn clearPlayers(self: *Playback, viewport_id: usize) void {
        if (self.current) |player| self.releasePlayer(viewport_id, player);
        self.current = null;
        self.dropPending(viewport_id);
    }

    fn dropPending(self: *Playback, viewport_id: usize) void {
        if (self.pending) |player| self.releasePlayer(viewport_id, player);
        self.pending = null;
        self.pending_error = null;
    }

    fn releasePlayer(self: *Playback, viewport_id: usize, player: *Player) void {
        player.removeViewport(viewport_id);
        self.manager.release(player);
    }

    fn clearFrame(self: *Playback) void {
        if (self.frame) |frame| frame.release();
        self.frame = null;
    }
};

pub fn validateKey(key: []const u8) ![]const u8 {
    const value = std.mem.trim(u8, key, " \r\n\t");
    if (value.len == 0 or value.len > 4096) return error.InvalidHolodexKey;
    for (value) |c| if (c < 33 or c > 126) return error.InvalidHolodexKey;
    return value;
}

pub const Player = struct {
    arena: std.heap.ArenaAllocator,
    settings: Settings,
    identity: []const u8,
    revision: u64,
    key: ?[]const u8,
    manager: *Manager,
    users: usize = 1,
    mutex: std.Io.Mutex = .init,
    frame: ?*Frame = null,
    download: ?*Download = null,
    failure: ?anyerror = null,
    stop: std.atomic.Value(bool) = .init(false),
    blocked: std.atomic.Value(bool) = .init(false),
    vt_disabled: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    viewports: std.AutoHashMapUnmanaged(usize, struct { viewport: Viewport, fit: Settings.Fit, seen: i64 }) = .{},
    sequence: u64 = 0,

    pub fn snapshot(self: *Player) ?*Frame {
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        return if (self.frame) |frame| frame.retain() else null;
    }
    pub fn getError(self: *Player) ?anyerror {
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        return self.failure;
    }
    pub fn isBlocked(self: *Player) bool {
        return self.blocked.load(.acquire);
    }
    fn fetchAllowed(self: *Player) bool {
        if (!self.settings.gatesNetwork()) return true;
        return self.manager.onNetwork(self.settings.network.?);
    }
    fn setBlocked(self: *Player, value: bool) bool {
        const was = self.blocked.swap(value, .acq_rel);
        if (was or !value) return false;
        log.info("background media paused by network restriction", .{});
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        const frame = self.frame orelse return false;
        frame.release();
        self.frame = null;
        return true;
    }
    fn dropDownload(self: *Player) void {
        self.mutex.lockUncancelable(compat.io());
        const download = if (self.download) |download|
            if (download.ready.load(.acquire)) null else download
        else
            null;
        if (download != null) self.download = null;
        self.mutex.unlock(compat.io());
        if (download) |value| value.release();
    }
    pub fn viewport(self: *Player, id: usize, value: Viewport, fit: Settings.Fit) void {
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        self.viewports.put(alloc, id, .{ .viewport = value, .fit = fit, .seen = nowMs() }) catch {};
    }
    pub fn removeViewport(self: *Player, id: usize) void {
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        _ = self.viewports.remove(id);
    }
    fn target(self: *Player, width: u32, height: u32) ?u32 {
        if (self.settings.max_height) |limit| return limit;
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        var result: u32 = 0;
        var it = self.viewports.valueIterator();
        while (it.next()) |v| {
            if (nowMs() - v.seen > 2000) continue;
            result = @max(result, Settings.desiredHeight(@intFromFloat(@max(1, v.viewport.width)), @intFromFloat(@max(1, v.viewport.height)), width, height, v.fit));
        }
        return if (result == 0) null else result;
    }
    fn publish(self: *Player, frame: *Frame, clear_failure: bool) void {
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        if (self.frame) |old| old.release();
        if (frame.sequence == 0) frame.sequence = self.manager.sequence.fetchAdd(1, .monotonic) +% 1;
        self.frame = frame;
        if (clear_failure) self.failure = null;
    }
    fn run(self: *Player) void {
        lowerPriority();
        if (self.settings.source == .image) {
            while (!self.stop.load(.acquire)) {
                self.image() catch |err| {
                    self.recordFailure(err);
                    for (0..100) |_| {
                        if (self.stop.load(.acquire)) return;
                        sleepMs(100);
                    }
                    continue;
                };
                return;
            }
            return;
        }
        self.play() catch |err| self.recordFailure(err);
    }
    fn recordFailure(self: *Player, err: anyerror) void {
        if (err == error.MediaCancelled or err == error.BroadcastUnchanged or err == error.MediaNetworkBlocked) return;
        self.mutex.lockUncancelable(compat.io());
        defer self.mutex.unlock(compat.io());
        self.failure = err;
        log.warn("playback failed: {s}", .{@errorName(err)});
    }
    fn play(self: *Player) !void {
        var current: ?*Pipeline = null;
        defer if (current) |pipeline| pipeline.destroy();
        const initial_target = self.target(16, 9) orelse 720;
        var candidate: ?*Pipeline = try Pipeline.start(self, initial_target, null, null, false, false);
        defer if (candidate) |pipeline| pipeline.destroy();
        var artwork: ?*Artwork = null;
        defer if (artwork) |task| task.destroy();
        var artwork_loaded = false;
        var artwork_retry_at: i64 = 0;
        var playback_started = false;
        var epoch: ?i64 = null;
        var retry_at: i64 = 0;
        var next_poll = nowMs() + 60000;
        var observed_target: u32 = initial_target;
        var changed_at: i64 = nowMs();
        var was_blocked = false;
        while (!self.stop.load(.acquire)) {
            const now = nowMs();
            const allowed = self.fetchAllowed();
            if (!allowed) {
                if (candidate) |pipeline| {
                    if (pipeline.remote.load(.acquire)) {
                        pipeline.destroy();
                        candidate = null;
                        retry_at = now + 10000;
                    }
                }
                if (current) |pipeline| {
                    if (pipeline.remote.load(.acquire)) {
                        pipeline.destroy();
                        current = null;
                        retry_at = now + 10000;
                    }
                }
                if (artwork) |task| {
                    task.destroy();
                    artwork = null;
                }
                self.dropDownload();
                was_blocked = true;
            } else if (was_blocked) {
                retry_at = now;
                artwork_retry_at = 0;
                was_blocked = false;
            }
            if (candidate) |pipeline| {
                if (pipeline.hasFrame()) {
                    // A late cover must never replace a decoded livestream frame.
                    playback_started = true;
                    if (artwork) |task| task.destroy();
                    artwork = null;
                    if (epoch == null or !optionalStringEql(pipeline.live_id, if (current) |old| old.live_id else null))
                        epoch = nowMs();
                    if (current) |old| old.destroy();
                    current = pipeline;
                    candidate = null;
                    pipeline.activate();
                    next_poll = now + 60000;
                } else if (pipeline.done.load(.acquire)) {
                    if (pipeline.failure) |err| self.recordFailure(err);
                    if (!pipeline.prepared and !playback_started and current == null and
                        self.settings.source == .@"youtube-live" and artwork == null and
                        allowed and !artwork_loaded and now >= artwork_retry_at)
                    {
                        artwork_retry_at = now + 60000;
                        artwork = Artwork.start(self) catch null;
                    }
                    pipeline.destroy();
                    candidate = null;
                    retry_at = now + 10000;
                    next_poll = now + 60000;
                }
            }
            if (current) |pipeline| {
                if (pipeline.done.load(.acquire) and candidate == null) {
                    if (pipeline.failure) |err| self.recordFailure(err);
                    pipeline.destroy();
                    current = null;
                    retry_at = now + 1000;
                }
            }
            const cleared_frame = if (allowed or current != null)
                self.setBlocked(false)
            else if (candidate == null)
                self.setBlocked(true)
            else
                false;
            if (cleared_frame) artwork_loaded = false;
            if (candidate == null and now >= retry_at) {
                if (current) |pipeline| {
                    const desired = self.target(pipeline.width, pipeline.height) orelse pipeline.target_height;
                    if (desired != observed_target) {
                        observed_target = desired;
                        changed_at = now;
                    }
                    const resizing = desired != pipeline.target_height and
                        now - changed_at >= (if (desired > pipeline.target_height) @as(i64, 500) else 5000);
                    const polling = self.settings.source == .holodex and now >= next_poll;
                    const cached = pipeline.downloaded();
                    if (resizing or polling or cached) candidate = try Pipeline.start(self, desired, epoch, pipeline.live_id, polling and !resizing, resizing and desired > pipeline.target_height);
                } else candidate = try Pipeline.start(self, observed_target, epoch, null, false, false);
            }
            if (artwork) |task| {
                if (task.done.load(.acquire)) {
                    if (task.frame) |frame| {
                        self.publish(frame.retain(), false);
                        artwork_loaded = true;
                    }
                    task.destroy();
                    artwork = null;
                }
            }
            sleepMs(16);
        }
    }

    /// Optional artwork runs independently of playback retries. The controller
    /// alone publishes its result, preserving the original playback diagnostic.
    const Artwork = struct {
        owner: *Player,
        stop: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        thread: ?std.Thread = null,
        frame: ?*Frame = null,

        fn start(owner: *Player) !*Artwork {
            const self = try alloc.create(Artwork);
            errdefer alloc.destroy(self);
            self.* = .{ .owner = owner };
            self.thread = try std.Thread.spawn(.{}, worker, .{self});
            return self;
        }
        fn destroy(self: *Artwork) void {
            self.stop.store(true, .release);
            self.thread.?.join();
            if (self.frame) |frame| frame.release();
            alloc.destroy(self);
        }
        fn worker(self: *Artwork) void {
            lowerPriority();
            defer self.done.store(true, .release);
            self.frame = self.work() catch |err| {
                if (err != error.MediaCancelled) log.debug("livestream artwork unavailable: {s}", .{@errorName(err)});
                return;
            };
        }
        fn work(self: *Artwork) !*Frame {
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const a = arena.allocator();
            const settings = self.owner.settings;
            const id = try Settings.youtubeID(settings.url);
            const url = try std.fmt.allocPrint(a, "https://www.youtube.com/watch?v={s}", .{id});
            const output = try Process.output(a, &.{ settings.yt_dlp, "--ignore-config", "--no-cache-dir", "--no-playlist", "--no-warnings", "--ignore-no-formats-error", "--skip-download", "--print", "%(.{id,live_status,thumbnail})j", "--", url }, &self.stop);
            const metadata = try std.json.parseFromSlice(UpcomingArtwork, a, output, .{ .ignore_unknown_fields = true });
            const bytes = try Http.artwork(a, try metadata.value.url(id), &self.stop);
            if (self.stop.load(.acquire)) return error.MediaCancelled;
            return imageFrame(bytes);
        }
    };

    /// A candidate owns its subprocesses and keeps at most one decoded frame.
    /// The controller swaps it in only after it has a frame, keeping the current
    /// decoder running during resolution changes and Holodex lookups.
    const Pipeline = struct {
        owner: *Player,
        thread: ?std.Thread = null,
        stop: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        remote: std.atomic.Value(bool) = .init(false),
        mutex: std.Io.Mutex = .init,
        frame: ?*Frame = null,
        download: ?*Download = null,
        frames_published: u64 = 0,
        active: bool = false,
        failure: ?anyerror = null,
        prepared: bool = false,
        arena: std.heap.ArenaAllocator,
        target_height: u32,
        epoch: ?i64,
        previous_live: ?[]const u8,
        poll_only: bool,
        force_resolve: bool,
        live_id: ?[]const u8 = null,
        width: u32 = 16,
        height: u32 = 9,

        fn start(owner: *Player, height: u32, epoch: ?i64, previous: ?[]const u8, poll_only: bool, force_resolve: bool) !*Pipeline {
            const self = try alloc.create(Pipeline);
            errdefer alloc.destroy(self);
            self.* = .{ .owner = owner, .arena = std.heap.ArenaAllocator.init(alloc), .target_height = height, .epoch = epoch, .previous_live = null, .poll_only = poll_only, .force_resolve = force_resolve };
            errdefer self.arena.deinit();
            if (previous) |id| self.previous_live = try self.arena.allocator().dupe(u8, id);
            self.thread = try std.Thread.spawn(.{}, worker, .{self});
            return self;
        }
        fn destroy(self: *Pipeline) void {
            self.stop.store(true, .release);
            self.thread.?.join();
            if (self.download) |download| download.release();
            if (self.frame) |frame| frame.release();
            self.arena.deinit();
            alloc.destroy(self);
        }
        fn downloaded(self: *Pipeline) bool {
            self.mutex.lockUncancelable(compat.io());
            defer self.mutex.unlock(compat.io());
            return if (self.download) |download| download.ready.load(.acquire) else false;
        }
        fn snapshot(self: *Pipeline) ?*Frame {
            self.mutex.lockUncancelable(compat.io());
            defer self.mutex.unlock(compat.io());
            return if (self.frame) |frame| frame.retain() else null;
        }
        fn publish(self: *Pipeline, frame: *Frame) void {
            self.mutex.lockUncancelable(compat.io());
            defer self.mutex.unlock(compat.io());
            if (self.frame) |old| old.release();
            frame.sequence = self.owner.manager.sequence.fetchAdd(1, .monotonic) +% 1;
            self.frame = frame;
            self.frames_published +%= 1;
            if (self.active) self.owner.publish(frame.retain(), true);
        }
        fn activate(self: *Pipeline) void {
            self.mutex.lockUncancelable(compat.io());
            defer self.mutex.unlock(compat.io());
            self.active = true;
            if (self.frame) |frame| self.owner.publish(frame.retain(), true);
        }
        fn hasFrame(self: *Pipeline) bool {
            self.mutex.lockUncancelable(compat.io());
            defer self.mutex.unlock(compat.io());
            return self.frame != null;
        }
        fn worker(self: *Pipeline) void {
            decoderPriority();
            defer self.done.store(true, .release);
            self.work() catch |err| {
                self.failure = err;
            };
        }
        fn work(self: *Pipeline) !void {
            const owner = self.owner;
            const a = self.arena.allocator();
            const path = if (owner.settings.source == .video or owner.settings.source == .gif)
                try expandPath(a, owner.settings.path)
            else
                owner.settings.url;
            var cache: Cache = if (owner.settings.source == .video or owner.settings.source == .gif)
                .{ .alloc = alloc, .root = try alloc.dupe(u8, ""), .budget = 0 }
            else
                try Cache.init(alloc, owner.settings.cache_size_mb * 1024 * 1024);
            defer cache.deinit();
            var entry: ?Cache.Entry = null;
            defer if (entry) |e| e.deinit();
            const prepared = try owner.prepare(a, &cache, path, &entry, self);
            self.prepared = true;
            self.width = prepared.width;
            self.height = prepared.height;
            const position = if (self.epoch) |epoch| @as(f64, @floatFromInt(nowMs() - epoch)) / 1000.0 else 0;
            try owner.decode(prepared, position, self);
        }
    };

    /// Streaming starts immediately from the selected video-only URL while a
    /// cancellable downloader fills the leased rendition for offline loops.
    /// Downloads are shared by video and format across a player's pipelines,
    /// so resizes and decoder restarts never restart an in-progress transfer.
    const Download = struct {
        refs: std.atomic.Value(usize),
        arena: std.heap.ArenaAllocator,
        cache: Cache,
        entry: ?Cache.Entry,
        yt_dlp: []const u8,
        url: []const u8,
        record: Cache.Record,
        stop: std.atomic.Value(bool) = .init(false),
        done: std.atomic.Value(bool) = .init(false),
        ready: std.atomic.Value(bool) = .init(false),
        thread: std.Thread,

        fn start(yt_dlp: []const u8, url: []const u8, cache: Cache, entry: Cache.Entry, record: Cache.Record) !*Download {
            const self = try alloc.create(Download);
            errdefer alloc.destroy(self);
            self.* = .{
                .refs = .init(1),
                .arena = std.heap.ArenaAllocator.init(alloc),
                .cache = .{ .alloc = alloc, .root = try alloc.dupe(u8, cache.root), .budget = cache.budget },
                .entry = entry,
                .yt_dlp = undefined,
                .url = undefined,
                .record = record,
                .thread = undefined,
            };
            errdefer self.arena.deinit();
            errdefer alloc.free(self.cache.root);
            const a = self.arena.allocator();
            self.yt_dlp = try a.dupe(u8, yt_dlp);
            self.url = try a.dupe(u8, url);
            self.record.video = try a.dupe(u8, record.video);
            self.record.format = try a.dupe(u8, record.format);
            self.thread = try std.Thread.spawn(.{}, worker, .{self});
            return self;
        }
        fn retain(self: *Download) *Download {
            _ = self.refs.fetchAdd(1, .monotonic);
            return self;
        }
        fn release(self: *Download) void {
            if (self.refs.fetchSub(1, .acq_rel) != 1) return;
            self.stop.store(true, .release);
            self.thread.join();
            if (self.entry) |e| e.deinit();
            self.cache.deinit();
            self.arena.deinit();
            alloc.destroy(self);
        }
        fn worker(self: *Download) void {
            lowerPriority();
            defer self.done.store(true, .release);
            self.work() catch |err| {
                // A failed download must release its exclusive lease even
                // while stale pipeline references keep this object alive.
                if (self.entry) |e| {
                    std.Io.Dir.cwd().deleteFile(compat.io(), e.path) catch {};
                    e.deinit();
                    self.entry = null;
                }
                if (err != error.MediaCancelled) log.warn("media cache download failed: {s}", .{@errorName(err)});
            };
        }
        fn work(self: *Download) !void {
            const entry = self.entry orelse return error.MediaCancelled;
            var process = try Process.init(alloc, &.{ self.yt_dlp, "--ignore-config", "--no-cache-dir", "--no-playlist", "--no-warnings", "--no-progress", "--no-part", "-f", self.record.format, "-o", "-", "--", self.url }, &self.stop);
            defer process.deinit();
            var file = try std.Io.Dir.cwd().createFile(compat.io(), entry.path, .{});
            defer file.close(compat.io());
            var committed = false;
            defer if (!committed) std.Io.Dir.cwd().deleteFile(compat.io(), entry.path) catch {};
            var buffer: [65536]u8 = undefined;
            var bytes: u64 = 0;
            while (true) {
                const n = try process.read(&buffer, nowMs() + 45000);
                if (n == 0) break;
                try self.cache.append(file, buffer[0..n]);
                bytes += n;
            }
            const term = try process.wait();
            if (term != .exited or term.exited != 0 or bytes == 0) return error.YoutubeDownloadFailed;
            try file.sync(compat.io());
            self.record.bytes = bytes;
            try self.cache.commit(entry, self.record);
            committed = true;
            try entry.lease.lock(compat.io(), .shared);
            self.ready.store(true, .release);
        }
    };

    const Prepared = struct {
        input: []const u8,
        width: u32,
        height: u32,
        duration: f64 = 0,
        live: bool = false,
        alpha: bool = false,
        software: bool = false,
        headers: []const u8 = "",
        target: u32 = 720,
        pix_fmt: []const u8 = "",
        color_space: []const u8 = "",
        color_range: []const u8 = "",
    };
    fn beginFetch(self: *Player, pipeline: *Pipeline) !void {
        pipeline.remote.store(true, .release);
        if (!self.fetchAllowed()) return error.MediaNetworkBlocked;
    }

    fn prepare(self: *Player, a: Allocator, cache: *Cache, path: []const u8, entry: *?Cache.Entry, pipeline: *Pipeline) !Prepared {
        if (self.settings.source == .video or self.settings.source == .gif) return self.probe(a, path, pipeline);
        var url = path;
        if (self.settings.source == .holodex) {
            try self.beginFetch(pipeline);
            const id = try self.holodex(a, pipeline.previous_live, &pipeline.stop) orelse return error.NoHolodexBroadcast;
            pipeline.live_id = id;
            if (pipeline.poll_only and optionalStringEql(pipeline.previous_live, id)) return error.BroadcastUnchanged;
            if (!optionalStringEql(pipeline.previous_live, id)) pipeline.epoch = null;
            url = try std.fmt.allocPrint(a, "https://www.youtube.com/watch?v={s}", .{id});
        }
        const id = try Settings.youtubeID(url);
        const target_height = pipeline.target_height;
        if (self.settings.source == .@"youtube-video") {
            if (try cache.find(id, target_height)) |hit| {
                if (!pipeline.force_resolve or hit.record.height >= target_height or !self.fetchAllowed()) {
                    entry.* = hit.entry;
                    return .{ .input = hit.entry.path, .width = hit.record.width, .height = hit.record.height, .duration = hit.record.duration, .target = target_height };
                }
                // A growing viewport may need a rendition above the cached
                // resolution. The current player keeps using its leased file
                // while this candidate resolves/downloads the larger format.
                hit.entry.deinit();
            }
        }
        const selector = try std.fmt.allocPrint(a, "bestvideo[height<={d}]/worstvideo", .{target_height});
        try self.beginFetch(pipeline);
        const output = try Process.output(a, &.{ self.settings.yt_dlp, "--ignore-config", "--no-cache-dir", "--no-playlist", "--no-warnings", "--skip-download", "--dump-json", "-f", selector, "--", url }, &pipeline.stop);
        const metadata = try std.json.parseFromSlice(std.json.Value, a, output, .{});
        if (metadata.value != .object) return error.InvalidYoutubeMetadata;
        const obj = metadata.value.object;
        const input = obj.get("url") orelse return error.MissingYoutubeStream;
        if (input != .string or !std.mem.startsWith(u8, input.string, "https://")) return error.InvalidYoutubeStream;
        const live = self.settings.source != .@"youtube-video";
        const is_live = if (obj.get("is_live")) |value| value == .bool and value.bool else false;
        if (live != is_live) return error.YoutubeSourceMismatch;
        var result: Prepared = .{
            .input = input.string,
            .width = try jsonDimension(obj.get("width")),
            .height = try jsonDimension(obj.get("height")),
            .duration = jsonFloat(obj.get("duration")) orelse 0,
            .live = live,
            .target = target_height,
        };
        if (obj.get("http_headers")) |headers| {
            if (headers != .object) return error.InvalidYoutubeHeaders;
            var list: std.ArrayList(u8) = .empty;
            var it = headers.object.iterator();
            while (it.next()) |header| {
                if (header.value_ptr.* != .string) return error.InvalidYoutubeHeaders;
                if (std.mem.indexOfAny(u8, header.key_ptr.*, "\r\n") != null or std.mem.indexOfAny(u8, header.value_ptr.string, "\r\n") != null)
                    return error.InvalidYoutubeHeaders;
                try list.appendSlice(a, try std.fmt.allocPrint(a, "{s}: {s}\r\n", .{ header.key_ptr.*, header.value_ptr.string }));
            }
            result.headers = list.items;
        }
        if (!live) {
            const format_value = obj.get("format_id") orelse return error.MissingYoutubeFormat;
            if (format_value != .string) return error.MissingYoutubeFormat;
            const format = format_value.string;
            var reusable: ?*Download = null;
            var dropped: ?*Download = null;
            self.mutex.lockUncancelable(compat.io());
            if (self.download) |d| {
                if (d.done.load(.acquire) and !d.ready.load(.acquire)) {
                    dropped = d;
                    self.download = null;
                } else if (std.mem.eql(u8, d.record.video, id) and std.mem.eql(u8, d.record.format, format)) {
                    reusable = d.retain();
                }
            }
            self.mutex.unlock(compat.io());
            if (dropped) |d| d.release();
            if (reusable) |d| {
                pipeline.mutex.lockUncancelable(compat.io());
                pipeline.download = d;
                pipeline.mutex.unlock(compat.io());
                if (d.ready.load(.acquire)) {
                    result.input = d.entry.?.path;
                    result.headers = "";
                }
            } else {
                entry.* = cache.acquire(id, format) catch |err| switch (err) {
                    error.RenditionInUse => null,
                    else => return err,
                };
                if (entry.*) |e| {
                    if (try cache.complete(e)) {
                        result.input = e.path;
                        result.headers = "";
                    } else {
                        const d = try Download.start(self.settings.yt_dlp, url, cache.*, e, .{ .video = id, .format = format, .width = result.width, .height = result.height, .duration = result.duration });
                        entry.* = null;
                        self.mutex.lockUncancelable(compat.io());
                        const previous = self.download;
                        self.download = d.retain();
                        self.mutex.unlock(compat.io());
                        if (previous) |old| old.release();
                        pipeline.mutex.lockUncancelable(compat.io());
                        pipeline.download = d;
                        pipeline.mutex.unlock(compat.io());
                    }
                }
            }
        }
        const remote_input = std.mem.eql(u8, result.input, input.string);
        pipeline.remote.store(remote_input, .release);
        if (remote_input) {
            if (jsonFloat(obj.get("available_at"))) |at| {
                // YouTube answers 403 until this pre-playback wait ends.
                if (std.math.isFinite(at)) {
                    const now_ms: f64 = @floatFromInt(std.Io.Timestamp.now(compat.io(), .real).toMilliseconds());
                    const wait_ms = std.math.clamp(at * 1000 - now_ms, @as(f64, 0), @as(f64, 120000));
                    const end = std.Io.Timestamp.now(compat.io(), .real).toMilliseconds() + @as(i64, @intFromFloat(wait_ms));
                    while (std.Io.Timestamp.now(compat.io(), .real).toMilliseconds() < end) {
                        if (pipeline.stop.load(.acquire)) return error.MediaCancelled;
                        sleepMs(100);
                    }
                }
            }
        }
        return result;
    }
    fn probe(self: *Player, a: Allocator, path: []const u8, pipeline: *Pipeline) !Prepared {
        const output = try Process.output(a, &.{ self.settings.ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height,pix_fmt,color_space,color_range:format=duration", "-of", "json", path }, &pipeline.stop);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, output, .{});
        if (parsed.value != .object) return error.NoVideoStream;
        const stream_value = parsed.value.object.get("streams") orelse return error.NoVideoStream;
        if (stream_value != .array) return error.NoVideoStream;
        const streams = stream_value.array.items;
        if (streams.len == 0) return error.NoVideoStream;
        if (streams[0] != .object) return error.NoVideoStream;
        const stream = streams[0].object;
        const width: u32 = try jsonDimension(stream.get("width"));
        const height: u32 = try jsonDimension(stream.get("height"));
        if (width == 0 or height == 0 or width > 32768 or height > 32768) return error.InvalidVideoDimensions;
        const format = parsed.value.object.get("format");
        return .{
            .input = path,
            .width = width,
            .height = height,
            .duration = if (format) |f| if (f == .object) jsonFloat(f.object.get("duration")) orelse 0 else 0 else 0,
            .alpha = self.settings.source == .gif,
            .target = pipeline.target_height,
            .pix_fmt = jsonString(stream.get("pix_fmt")) orelse "",
            .color_space = jsonString(stream.get("color_space")) orelse "",
            .color_range = jsonString(stream.get("color_range")) orelse "",
        };
    }
    fn decode(self: *Player, prepared: Prepared, position: f64, pipeline: *Pipeline) !void {
        const scale_vt = if (builtin.os.tag == .macos and
            self.settings.hardware_acceleration == .auto and
            !prepared.software and !prepared.alpha and !self.vt_disabled.load(.acquire))
            scaleVtAvailable(self.settings.ffmpeg, &pipeline.stop)
        else
            false;
        const vt = useVideoToolbox(.{
            .os = builtin.os.tag,
            .hardware_acceleration = self.settings.hardware_acceleration,
            .software = prepared.software or self.vt_disabled.load(.acquire),
            .alpha = prepared.alpha,
            .scale_vt = scale_vt,
            .pix_fmt = prepared.pix_fmt,
            .color_space = prepared.color_space,
        });
        self.decodeWithMode(prepared, position, pipeline, vt) catch |err| {
            // Startup failures in VideoToolbox (before the first frame) retry
            // once in software and disable VT for this shared source.
            if (!vt or err == error.MediaCancelled or pipeline.hasFrame()) return err;
            self.vt_disabled.store(true, .release);
            return self.decodeWithMode(prepared, position, pipeline, false);
        };
    }

    fn decoderArgs(self: *Player, a: Allocator, prepared: Prepared, width: u32, height: u32, vt: bool, seek: f64, loop: bool) ![]const []const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(a, &.{ self.settings.ffmpeg, "-hide_banner", "-nostdin", "-loglevel", "error", "-threads", "2", "-filter_threads", "1" });
        try appendHwAccelArgs(a, &args, vt, prepared.software, prepared.alpha, self.settings.hardware_acceleration);
        if (!prepared.live) {
            try args.appendSlice(a, &.{ "-readrate", "1", "-readrate_initial_burst", "2" });
            if (loop) try args.appendSlice(a, &.{ "-stream_loop", "-1" });
            try args.appendSlice(a, &.{ "-ss", try std.fmt.allocPrint(a, "{d:.6}", .{seek}) });
        } else try args.appendSlice(a, &.{ "-rw_timeout", "15000000" });
        if (prepared.headers.len != 0) try args.appendSlice(a, &.{ "-headers", prepared.headers });
        const filter = if (vt)
            try std.fmt.allocPrint(a, "fps={d},scale_vt=w={d}:h={d}:color_matrix=bt709,hwdownload,format=nv12", .{ self.settings.max_fps, width, height })
        else
            try std.fmt.allocPrint(a, "fps={d},scale={d}:{d}:out_color_matrix=bt709:out_range=full,format={s}", .{ self.settings.max_fps, width, height, if (prepared.alpha) "rgba" else "nv12" });
        try args.appendSlice(a, &.{ "-i", prepared.input, "-map", "0:v:0", "-an", "-sn", "-dn", "-vf", filter, "-f", "rawvideo", "pipe:1" });
        return args.toOwnedSlice(a);
    }

    fn decodeWithMode(self: *Player, prepared: Prepared, position: f64, pipeline: *Pipeline, vt: bool) !void {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const a = arena.allocator();
        const height = @max(2, @min(prepared.height, prepared.target) / 2 * 2);
        const width = @max(2, @as(u32, @intFromFloat(@as(f64, @floatFromInt(prepared.width)) * @as(f64, @floatFromInt(height)) / @as(f64, @floatFromInt(prepared.height)))) / 2 * 2);
        const bytes = @as(usize, width) * height * (if (prepared.alpha) @as(usize, 4) else 3) / (if (prepared.alpha) @as(usize, 1) else 2);
        if (bytes > 32 * 1024 * 1024) return error.MediaFrameTooLarge;
        const seek = if (!prepared.live and prepared.duration > 0) @mod(position, prepared.duration) else position;
        const seamless_loop = !prepared.live and prepared.duration > 0 and seek > 0;
        var process = try Process.init(alloc, try self.decoderArgs(a, prepared, width, height, vt, seek, !seamless_loop), &pipeline.stop);
        defer process.deinit();
        var successor: ?Process = null;
        defer if (successor) |*next| next.deinit();
        var reading_successor = false;
        var clock_start = nowMs();
        var frame_index: u64 = 0;
        const full_range = if (prepared.alpha) true else if (vt)
            std.mem.eql(u8, prepared.color_range, "pc") or std.mem.eql(u8, prepared.pix_fmt, "yuvj420p")
        else
            true;

        while (!pipeline.stop.load(.acquire)) {
            const data = try alloc.alloc(u8, bytes);
            var owned = true;
            errdefer if (owned) alloc.free(data);
            var read: usize = 0;
            while (read < bytes) {
                const n = if (reading_successor)
                    try successor.?.read(data[read..], nowMs() + 15000)
                else
                    try process.read(data[read..], nowMs() + 15000);
                if (n == 0) {
                    if (reading_successor or !seamless_loop) return error.MediaDecoderStopped;
                    if (successor == null) successor = try Process.init(alloc, try self.decoderArgs(a, prepared, width, height, vt, 0, true), &pipeline.stop);
                    _ = try process.wait();
                    reading_successor = true;
                    read = 0;
                    continue;
                }
                read += n;
            }
            const timestamp = @as(f64, @floatFromInt(frame_index)) / @as(f64, @floatFromInt(self.settings.max_fps));
            if (!reading_successor and seamless_loop and successor == null and timestamp >= prepared.duration - seek - 2.0)
                successor = try Process.init(alloc, try self.decoderArgs(a, prepared, width, height, vt, 0, true), &pipeline.stop);
            if (frame_index == 0) clock_start = nowMs();
            frame_index += 1;
            // FFmpeg's initial burst is bounded by this presentation clock, independent of UI focus.
            while ((if (pipeline.epoch) |epoch| @as(f64, @floatFromInt(nowMs() - epoch)) / 1000.0 - position else @as(f64, @floatFromInt(nowMs() - clock_start)) / 1000.0) < timestamp) {
                if (pipeline.stop.load(.acquire)) return error.MediaCancelled;
                sleepMs(2);
            }
            if (pipeline.epoch) |epoch| {
                const elapsed = @as(f64, @floatFromInt(nowMs() - epoch)) / 1000.0;
                if (!prepared.live and position + timestamp + 2.0 / @as(f64, @floatFromInt(self.settings.max_fps)) < elapsed) {
                    alloc.free(data);
                    continue;
                }
            }
            const frame = try alloc.create(Frame);
            frame.* = .{ .sequence = 0, .width = width, .height = height, .nv12 = !prepared.alpha, .full_range = full_range, .data = data, .timestamp = position + timestamp };
            pipeline.publish(frame);
            owned = false;
        }
    }
    fn image(self: *Player) !void {
        const path = try expandPath(alloc, self.settings.path);
        defer alloc.free(path);
        var file = try std.Io.Dir.cwd().openFile(compat.io(), path, .{});
        defer file.close(compat.io());
        const bytes = try compat.readToEndAlloc(file, alloc, 64 * 1024 * 1024);
        defer alloc.free(bytes);
        self.publish(try imageFrame(bytes), true);
    }
    fn holodex(self: *Player, a: Allocator, current: ?[]const u8, stop: *const std.atomic.Value(bool)) !?[]const u8 {
        const key = try validateKey(self.key orelse return error.HolodexKeyRequired);
        const buffer = try Http.holodex(a, key, stop);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, buffer, .{});
        if (parsed.value != .array) return error.InvalidHolodexResponse;
        var selected: ?[]const u8 = null;
        for (self.settings.channels) |channel| {
            var latest: []const u8 = "";
            var candidate: ?[]const u8 = null;
            for (parsed.value.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                if (!std.mem.eql(u8, jsonString(obj.get("status")) orelse continue, "live")) continue;
                const channel_value = obj.get("channel") orelse continue;
                if (channel_value != .object) continue;
                if (!std.mem.eql(u8, jsonString(channel_value.object.get("id")) orelse continue, channel)) continue;
                const id = jsonString(obj.get("id")) orelse continue;
                if (id.len != 11) continue;
                var valid_id = true;
                for (id) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') {
                    valid_id = false;
                    break;
                };
                if (!valid_id) continue;
                if (current) |old| if (std.mem.eql(u8, old, id)) return id;
                const start = if (obj.get("start_actual")) |v| if (v == .string) v.string else "" else "";
                if (candidate == null or std.mem.order(u8, start, latest) == .gt) {
                    candidate = id;
                    latest = start;
                }
            }
            if (selected == null) selected = candidate;
        }
        return selected;
    }
};

/// Still images and livestream covers use the same bounded RGBA upload path.
fn imageFrame(bytes: []const u8) !*Frame {
    const wuffs = @import("wuffs");
    const decoded = if (std.mem.startsWith(u8, bytes, "\x89PNG")) try wuffs.png.decodeWithLimit(alloc, bytes, 64 * 1024 * 1024) else try wuffs.jpeg.decodeWithLimit(alloc, bytes, 64 * 1024 * 1024);
    errdefer alloc.free(decoded.data);
    if (decoded.width == 0 or decoded.height == 0) return error.InvalidImageDimensions;
    const frame = try alloc.create(Frame);
    frame.* = .{ .sequence = 0, .width = decoded.width, .height = decoded.height, .nv12 = false, .full_range = true, .data = decoded.data, .timestamp = 0 };
    return frame;
}

pub fn errorMessage(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound, error.AccessDenied => "Background media could not open the file or decoder. Check the path and install ffmpeg, ffprobe, and yt-dlp for video sources.",
        error.HolodexKeyRequired => "Set your Holodex API key using the command palette, or provide HOLODEX_API_KEY in Ghostty's environment.",
        error.HolodexCredentialStoreUnavailable, error.InvalidHolodexKey => "Unlock the system credential store and use Set Holodex API Key in the command palette to retry.",
        error.NoHolodexBroadcast => "None of the configured Holodex channels is live. Ghostty will keep checking.",
        error.HolodexRequestFailed, error.CurlUnavailable => "The Holodex request failed. Check the network, API key, and system libcurl installation.",
        error.MediaCacheFull => "The background media cache is full and all remaining entries are in use. Increase background-media-cache-size-mb or close other players.",
        error.YoutubeSourceMismatch => "Use youtube-video for recorded videos and youtube-live for a currently live broadcast.",
        else => "Background media playback failed. Check the media configuration, external tools, and Ghostty logs. Playback will retry automatically.",
    };
}

fn optionalStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |value| return if (b) |other| std.mem.eql(u8, value, other) else false;
    return b == null;
}

fn expandPath(a: Allocator, path: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, path, "~/")) {
        const home = (try compat.envVarOwned(a, "HOME")) orelse return error.SkipZigTest;
        defer a.free(home);
        return std.fs.path.join(a, &.{ home, path[2..] });
    }
    return a.dupe(u8, path);
}
fn jsonDimension(value: ?std.json.Value) !u32 {
    const n = jsonInt(value) orelse return error.InvalidVideoDimensions;
    if (n < 1 or n > 32768) return error.InvalidVideoDimensions;
    return @intCast(n);
}
fn jsonString(value: ?std.json.Value) ?[]const u8 {
    const v = value orelse return null;
    return if (v == .string) v.string else null;
}
fn jsonInt(value: ?std.json.Value) ?i64 {
    const v = value orelse return null;
    return if (v == .integer) v.integer else null;
}
fn jsonFloat(value: ?std.json.Value) ?f64 {
    const v = value orelse return null;
    return switch (v) {
        .float => v.float,
        .integer => @floatFromInt(v.integer),
        .string => std.fmt.parseFloat(f64, v.string) catch null,
        else => null,
    };
}
fn threadPriority(qos: c_uint) void {
    if (builtin.os.tag == .macos) {
        const C = struct {
            extern "c" fn pthread_set_qos_class_self_np(c_uint, c_int) c_int;
        };
        _ = C.pthread_set_qos_class_self_np(qos, 0);
    } else if (builtin.os.tag == .linux) {
        const C = struct {
            extern "c" fn nice(c_int) c_int;
        };
        _ = C.nice(10);
    }
}
fn lowerPriority() void {
    threadPriority(0x09);
}
fn decoderPriority() void {
    threadPriority(0x19);
}

test "videotoolbox decision table, probe output, and exact decoder arguments" {
    const base: DecodeDecision = .{
        .os = .macos,
        .hardware_acceleration = .auto,
        .software = false,
        .alpha = false,
        .scale_vt = true,
        .pix_fmt = "yuv420p",
        .color_space = "bt709",
    };
    try std.testing.expect(useVideoToolbox(base));
    try std.testing.expect(useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .auto, .software = false, .alpha = false, .scale_vt = true, .pix_fmt = "nv12", .color_space = "bt709" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .linux, .hardware_acceleration = .auto, .software = false, .alpha = false, .scale_vt = true, .pix_fmt = "yuv420p", .color_space = "bt709" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .off, .software = false, .alpha = false, .scale_vt = true, .pix_fmt = "yuv420p", .color_space = "bt709" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .auto, .software = true, .alpha = false, .scale_vt = true, .pix_fmt = "yuv420p", .color_space = "bt709" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .auto, .software = false, .alpha = true, .scale_vt = true, .pix_fmt = "yuv420p", .color_space = "bt709" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .auto, .software = false, .alpha = false, .scale_vt = false, .pix_fmt = "yuv420p", .color_space = "bt709" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .auto, .software = false, .alpha = false, .scale_vt = true, .pix_fmt = "yuv420p10le", .color_space = "bt709" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .auto, .software = false, .alpha = false, .scale_vt = true, .pix_fmt = "yuv420p", .color_space = "" }));
    try std.testing.expect(!useVideoToolbox(.{ .os = .macos, .hardware_acceleration = .auto, .software = false, .alpha = false, .scale_vt = true, .pix_fmt = "yuv420p", .color_space = "unknown" }));
    try std.testing.expect(scaleVtProbeAvailable("Filter scale_vt\n  Scale Videotoolbox frames\n"));
    try std.testing.expect(!scaleVtProbeAvailable("Filter scale\n"));

    // These strings are the complete hardware and filter arguments consumed by decode().
    const vt_hwaccel = [_][]const u8{ "-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld" };
    try std.testing.expectEqualStrings("videotoolbox", vt_hwaccel[1]);
    try std.testing.expectEqualStrings("videotoolbox_vld", vt_hwaccel[3]);
    var fallback_args: std.ArrayList([]const u8) = .empty;
    defer fallback_args.deinit(std.testing.allocator);
    try appendHwAccelArgs(std.testing.allocator, &fallback_args, false, false, false, .auto);
    try std.testing.expectEqualSlices([]const u8, &.{ "-hwaccel", "auto" }, fallback_args.items);
    const vt_filter = try std.fmt.allocPrint(std.testing.allocator, "fps={d},scale_vt=w={d}:h={d}:color_matrix=bt709,hwdownload,format=nv12", .{ 30, 320, 180 });
    defer std.testing.allocator.free(vt_filter);
    try std.testing.expectEqualStrings("fps=30,scale_vt=w=320:h=180:color_matrix=bt709,hwdownload,format=nv12", vt_filter);
    const sw_filter = try std.fmt.allocPrint(std.testing.allocator, "fps={d},scale={d}:{d}:out_color_matrix=bt709:out_range=full,format={s}", .{ 30, 320, 180, "nv12" });
    defer std.testing.allocator.free(sw_filter);
    try std.testing.expectEqualStrings("fps=30,scale=320:180:out_color_matrix=bt709:out_range=full,format=nv12", sw_filter);
}

test "nv12 shader reference range expansion" {
    try std.testing.expectEqual([3]u8{ 126, 126, 126 }, nv12RgbReference(126, 128, 128, true));
    try std.testing.expectEqual([3]u8{ 128, 128, 128 }, nv12RgbReference(126, 128, 128, false));
}

test "videotoolbox decodes tagged flat colors within software tolerance" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const a = std.testing.allocator;
    var stop: std.atomic.Value(bool) = .init(false);
    const probe = Process.output(a, &.{ "ffmpeg", "-hide_banner", "-h", "filter=scale_vt" }, &stop) catch return error.SkipZigTest;
    defer a.free(probe);
    if (!scaleVtProbeAvailable(probe)) return error.SkipZigTest;

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const rootz = try temp.dir.realPathFileAlloc(compat.io(), ".", a);
    defer a.free(rootz);
    const input = try std.fs.path.join(a, &.{ rootz, "gray.mov" });
    defer a.free(input);

    const encode = Process.output(a, &.{
        "ffmpeg",      "-hide_banner", "-loglevel",        "error",   "-f",         "lavfi",             "-i",           "color=c=0x808080:size=64x64:rate=30",
        "-frames:v",   "3",            "-pix_fmt",         "yuv420p", "-c:v",       "hevc_videotoolbox", "-tag:v",       "hvc1",
        "-colorspace", "bt709",        "-color_primaries", "bt709",   "-color_trc", "bt709",             "-color_range", "tv",
        "-y",          input,
    }, &stop) catch return error.SkipZigTest;
    defer a.free(encode);

    const meta = try Process.output(a, &.{ "ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height,pix_fmt,color_space,color_range:format=duration", "-of", "json", input }, &stop);
    defer a.free(meta);
    try std.testing.expect(std.mem.indexOf(u8, meta, "\"pix_fmt\": \"yuv420p\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, meta, "\"color_range\": \"tv\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, meta, "\"color_space\": \"bt709\"") != null);

    const vt = try Process.output(a, &.{
        "ffmpeg",   "-hide_banner", "-loglevel",              "error",            "-threads",                                                            "2",         "-filter_threads", "1",
        "-hwaccel", "videotoolbox", "-hwaccel_output_format", "videotoolbox_vld", "-i",                                                                  input,       "-map",            "0:v:0",
        "-an",      "-sn",          "-dn",                    "-vf",              "fps=30,scale_vt=w=64:h=64:color_matrix=bt709,hwdownload,format=nv12", "-frames:v", "1",               "-f",
        "rawvideo", "pipe:1",
    }, &stop);
    defer a.free(vt);
    const sw = try Process.output(a, &.{
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-threads", "2",   "-filter_threads",                                                      "1",         "-hwaccel", "auto", "-i",       input,
        "-map",   "0:v:0",        "-an",       "-sn",   "-dn",      "-vf", "fps=30,scale=64:64:out_color_matrix=bt709:out_range=full,format=nv12", "-frames:v", "1",        "-f",   "rawvideo", "pipe:1",
    }, &stop);
    defer a.free(sw);
    if (vt.len != 64 * 64 * 3 / 2 or sw.len != vt.len) return error.SkipZigTest;

    const luma = 64 * 64;
    const center = 32 * 64 + 32;
    const chroma = 16 * 32 + 16;
    const vt_rgb = nv12RgbReference(vt[center], vt[luma + chroma * 2], vt[luma + chroma * 2 + 1], false);
    const sw_rgb = nv12RgbReference(sw[center], sw[luma + chroma * 2], sw[luma + chroma * 2 + 1], true);
    for (vt_rgb, sw_rgb) |x, y| {
        const delta = if (x > y) x - y else y - x;
        try std.testing.expect(delta <= 3);
    }
    try std.testing.expect(vt_rgb[0] > 100 and vt_rgb[0] < 160);
}

test "background media key validation" {
    try std.testing.expectEqualStrings("key", try validateKey(" key \n"));
    try std.testing.expectError(error.InvalidHolodexKey, validateKey("secret\r\nheader"));
}
test {
    _ = Settings;
    _ = Cache;
    _ = Http;
}

test "livestream artwork requires a matching scheduled stream and HTTP image" {
    var metadata: UpcomingArtwork = .{ .id = "abcdefghijk", .live_status = "is_upcoming", .thumbnail = "https://i.ytimg.com/vi/abcdefghijk/maxresdefault.jpg" };
    _ = try metadata.url("abcdefghijk");
    try std.testing.expectError(error.UnexpectedYoutubeVideo, metadata.url("otherstream"));
    for ([_]?[]const u8{ null, "is_live", "was_live", "not_live" }) |status| {
        metadata.live_status = status;
        try std.testing.expectError(error.StreamNotUpcoming, metadata.url("abcdefghijk"));
    }
    metadata.live_status = "is_upcoming";
    for ([_][]const u8{ "file:///private/cover.jpg", "https:///cover.jpg", "https://user:secret@example.com/cover.jpg", "https://example.com/cover\x00.jpg" }) |url| {
        metadata.thumbnail = url;
        try std.testing.expectError(error.InvalidArtworkUrl, metadata.url("abcdefghijk"));
    }
    metadata.thumbnail = null;
    try std.testing.expectError(error.MissingArtwork, metadata.url("abcdefghijk"));
}

test "livestream cover preserves playback errors and yields to live frames" {
    const downloader = (compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_ARTWORK_YT_DLP") catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer alloc.free(downloader);
    const root = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_ARTWORK_ROOT")) orelse return error.SkipZigTest;
    defer alloc.free(root);
    const decoder = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_FFMPEG")) orelse return error.SkipZigTest;
    defer alloc.free(decoder);
    var directory = try std.Io.Dir.cwd().openDir(compat.io(), root, .{});
    defer directory.close(compat.io());
    var manager: Manager = .{};
    defer manager.deinit();
    const player = (try manager.acquire(.{
        .source = .@"youtube-live",
        .url = "https://youtu.be/abcdefghijk",
        .yt_dlp = downloader,
        .ffmpeg = decoder,
        .max_height = 180,
        .hardware_acceleration = .off,
    })).?;
    defer manager.release(player);
    const deadline = nowMs() + 16000;
    var cover_sequence: u64 = 0;
    var live_sequence: u64 = 0;
    while (nowMs() < deadline) {
        if (player.snapshot()) |frame| {
            defer frame.release();
            if (frame.nv12) {
                try std.testing.expect(cover_sequence != 0);
                try std.testing.expect(player.getError() == null);
                live_sequence = frame.sequence;
                break;
            }
            try std.testing.expectEqual(@as(u32, 32), frame.width);
            try std.testing.expectEqual(@as(u32, 32), frame.height);
            try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, frame.data[0..4]);
            try std.testing.expectEqual(error.MediaProcessFailed, player.getError().?);
            if (cover_sequence == 0) {
                cover_sequence = frame.sequence;
                const marker = try directory.createFile(compat.io(), "live", .{});
                marker.close(compat.io());
            } else try std.testing.expectEqual(cover_sequence, frame.sequence);
        } else try std.testing.expectEqual(@as(u64, 0), cover_sequence);
        sleepMs(20);
    }
    try std.testing.expect(live_sequence > cover_sequence and cover_sequence != 0);
    var requests = try directory.openFile(compat.io(), "cover-requests", .{});
    defer requests.close(compat.io());
    try std.testing.expectEqual(@as(u64, 1), (try requests.stat(compat.io())).size);
    var calls = try directory.openFile(compat.io(), "artwork-calls", .{});
    defer calls.close(compat.io());
    try std.testing.expectEqual(@as(u64, 1), (try calls.stat(compat.io())).size);
}

test "background media target holds size while no viewport is visible" {
    var manager: Manager = .{};
    var player: Player = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .settings = .{ .source = .@"youtube-live", .url = "https://youtu.be/abcdefghijk" },
        .identity = "",
        .revision = 0,
        .key = null,
        .manager = &manager,
    };
    defer player.viewports.deinit(alloc);
    defer player.arena.deinit();
    try std.testing.expectEqual(@as(?u32, null), player.target(1920, 1080));
    player.viewport(1, .{ .width = 3840, .height = 2000 }, .cover);
    try std.testing.expectEqual(@as(?u32, 2160), player.target(1920, 1080));
    player.viewport(1, .{ .width = 500, .height = 2000 }, .contain);
    try std.testing.expectEqual(@as(?u32, 282), player.target(1920, 1080));
    player.viewport(2, .{ .width = 500, .height = 2000 }, .cover);
    try std.testing.expectEqual(@as(?u32, 2000), player.target(1920, 1080));
    player.removeViewport(2);
    try std.testing.expectEqual(@as(?u32, 282), player.target(1920, 1080));
    player.viewport(1, .{ .width = 3840, .height = 2000 }, .cover);
    player.viewports.getPtr(1).?.seen -= 2001;
    try std.testing.expectEqual(@as(?u32, null), player.target(1920, 1080));
    player.settings.max_height = 480;
    try std.testing.expectEqual(@as(?u32, 480), player.target(1920, 1080));
}

fn pngFixturePath(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const encoded = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==";
    var decoded: [128]u8 = undefined;
    const size = try std.base64.standard.Decoder.calcSizeForSlice(encoded);
    try std.base64.standard.Decoder.decode(decoded[0..size], encoded);
    try tmp.dir.writeFile(compat.io(), .{ .sub_path = name, .data = decoded[0..size] });
    var real: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = real[0..try tmp.dir.realPathFile(compat.io(), name, &real)];
    return alloc.dupe(u8, path);
}

fn waitForPlaybackFrame(playback: *Playback, viewport_id: usize) !void {
    const deadline = nowMs() + 3000;
    while (nowMs() < deadline) {
        _ = playback.refresh(viewport_id, .{ .width = 64, .height = 64 }, .cover);
        if (playback.frame != null) return;
        sleepMs(10);
    }
    return error.PlaybackFrameTimeout;
}

test "background media network gate matching matrix" {
    var manager: Manager = .{};
    var player: Player = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .settings = .{ .source = .@"youtube-live", .url = "https://youtu.be/abcdefghijk", .network = "Home" },
        .identity = "",
        .revision = 0,
        .key = null,
        .manager = &manager,
    };
    defer player.viewports.deinit(alloc);
    defer player.arena.deinit();

    try std.testing.expect(player.settings.gatesNetwork());
    try std.testing.expect(!player.fetchAllowed());
    try manager.setNetwork("Cafe");
    try std.testing.expect(!player.fetchAllowed());
    try manager.setNetwork("Home");
    try std.testing.expect(player.fetchAllowed());
    try manager.setNetwork("");
    try std.testing.expect(!player.fetchAllowed());

    player.settings.network = null;
    try std.testing.expect(!player.settings.gatesNetwork());
    try std.testing.expect(player.fetchAllowed());
    player.settings.network = "";
    try std.testing.expect(!player.settings.gatesNetwork());
    try std.testing.expect(player.fetchAllowed());
    player.settings.network = "Home";
    player.settings.source = .video;
    try std.testing.expect(!player.settings.gatesNetwork());
    try std.testing.expect(player.fetchAllowed());
    player.settings.source = .holodex;
    try std.testing.expect(player.settings.gatesNetwork());
    try manager.setNetwork("Home");
    try std.testing.expect(player.fetchAllowed());
    manager.deinit();
}

test "background media manager wants network only while gated player exists" {
    var manager: Manager = .{};
    const settings: Settings = .{
        .source = .@"youtube-live",
        .url = "https://youtu.be/abcdefghijk",
        .network = "Home",
        .yt_dlp = "/nonexistent/yt-dlp",
    };
    try std.testing.expect(!manager.wantsNetwork());
    const player = (try manager.acquire(settings)).?;
    try std.testing.expect(manager.wantsNetwork());
    manager.release(player);
    try std.testing.expect(!manager.wantsNetwork());
    manager.deinit();
}

test "background media network block is silent and frameless" {
    var manager: Manager = .{};
    defer manager.deinit();
    try manager.setNetwork("Cafe");
    const player = (try manager.acquire(.{
        .source = .@"youtube-live",
        .url = "https://youtu.be/abcdefghijk",
        .network = "Home",
        .yt_dlp = "/nonexistent/yt-dlp",
        .ffmpeg = "/nonexistent/ffmpeg",
    })).?;
    defer manager.release(player);
    const deadline = nowMs() + 3000;
    while (nowMs() < deadline and !player.isBlocked()) sleepMs(10);
    try std.testing.expect(player.isBlocked());
    try std.testing.expectEqual(@as(?anyerror, null), player.getError());
    const frame = player.snapshot();
    defer if (frame) |value| value.release();
    try std.testing.expectEqual(@as(?*Frame, null), frame);
}

test "background media blocked replacement clears the current frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try pngFixturePath(&tmp, "network-current.png");
    defer alloc.free(path);
    var manager: Manager = .{};
    defer manager.deinit();
    try manager.setNetwork("Cafe");
    var playback: Playback = .{ .manager = &manager };
    defer playback.deinit(95);

    try playback.reset(95, .{ .source = .image, .path = path });
    try waitForPlaybackFrame(&playback, 95);
    try playback.reset(95, .{
        .source = .@"youtube-live",
        .url = "https://youtu.be/abcdefghijk",
        .network = "Home",
        .yt_dlp = "/nonexistent/yt-dlp",
    });
    const replacement = playback.pending.?;
    const deadline = nowMs() + 3000;
    while (nowMs() < deadline) {
        _ = playback.refresh(95, .{ .width = 64, .height = 64 }, .cover);
        if (playback.frame == null) break;
        sleepMs(10);
    }
    try std.testing.expectEqual(@as(?*Frame, null), playback.frame);
    try std.testing.expectEqual(replacement, playback.current.?);
    try std.testing.expectEqual(@as(?*Player, null), playback.pending);
}

test "background media replacement retains current frame until first frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const first_path = try pngFixturePath(&tmp, "first.png");
    defer alloc.free(first_path);
    const second_path = try pngFixturePath(&tmp, "second.png");
    defer alloc.free(second_path);
    var manager: Manager = .{};
    defer manager.deinit();
    var playback: Playback = .{ .manager = &manager };
    defer playback.deinit(91);

    try playback.reset(91, .{ .source = .image, .path = first_path });
    try waitForPlaybackFrame(&playback, 91);
    try std.testing.expect(!playback.needsContinuous());
    const current = playback.current.?;
    const current_frame = playback.frame.?;
    const current_sequence = current_frame.sequence;

    try playback.reset(91, .{ .source = .image, .path = second_path });
    try std.testing.expectEqual(current, playback.current.?);
    try std.testing.expectEqual(current_frame, playback.frame.?);
    const pending = playback.pending.?;
    try std.testing.expect(playback.needsContinuous());

    var promoted = false;
    const deadline = nowMs() + 3000;
    while (nowMs() < deadline) {
        const refresh = playback.refresh(91, .{ .width = 64, .height = 64 }, .cover);
        if (playback.current.? == pending) {
            try std.testing.expect(refresh.redraw);
            promoted = true;
            break;
        }
        try std.testing.expectEqual(current_frame, playback.frame.?);
        sleepMs(10);
    }
    try std.testing.expect(promoted);
    try std.testing.expectEqual(@as(?*Player, null), playback.pending);
    try std.testing.expect(playback.frame.?.sequence != current_sequence);
    try std.testing.expect(!playback.needsContinuous());
}

test "background media same playback identity keeps player and frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try pngFixturePath(&tmp, "same.png");
    defer alloc.free(path);
    var manager: Manager = .{};
    defer manager.deinit();
    var playback: Playback = .{ .manager = &manager };
    defer playback.deinit(92);

    const settings: Settings = .{ .source = .image, .path = path };
    try playback.reset(92, settings);
    try waitForPlaybackFrame(&playback, 92);
    const player = playback.current.?;
    const frame = playback.frame.?;
    var changed = settings;
    changed.opacity = 0.8;
    changed.fit = .contain;
    try playback.reset(92, changed);
    try std.testing.expectEqual(player, playback.current.?);
    try std.testing.expectEqual(frame, playback.frame.?);
    try std.testing.expectEqual(@as(?*Player, null), playback.pending);
}

test "background media none and invalid replacement behavior" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try pngFixturePath(&tmp, "current.png");
    defer alloc.free(path);
    const missing = try std.fs.path.join(alloc, &.{ path[0 .. path.len - "current.png".len], "missing.png" });
    defer alloc.free(missing);
    var manager: Manager = .{};
    defer manager.deinit();
    var playback: Playback = .{ .manager = &manager };
    defer playback.deinit(93);

    const settings: Settings = .{ .source = .image, .path = path };
    try playback.reset(93, settings);
    try waitForPlaybackFrame(&playback, 93);
    const player = playback.current.?;
    const frame = playback.frame.?;

    var invalid = settings;
    invalid.max_fps = 0;
    try std.testing.expectError(error.InvalidMediaLimits, playback.reset(93, invalid));
    try std.testing.expectEqual(player, playback.current.?);
    try std.testing.expectEqual(frame, playback.frame.?);

    try playback.reset(93, .{});
    try std.testing.expectEqual(@as(?*Player, null), playback.current);
    try std.testing.expectEqual(@as(?*Player, null), playback.pending);
    try std.testing.expectEqual(@as(?*Frame, null), playback.frame);

    try playback.reset(93, .{ .source = .image, .path = missing });
    try std.testing.expect(playback.current != null);
    try std.testing.expectError(error.InvalidMediaLimits, playback.reset(93, invalid));
    try std.testing.expectEqual(@as(?*Player, null), playback.current);
    try std.testing.expectEqual(@as(?*Frame, null), playback.frame);
}

test "background media pending failure keeps current frame" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try pngFixturePath(&tmp, "playing.png");
    defer alloc.free(path);
    const missing = try std.fs.path.join(alloc, &.{ path[0 .. path.len - "playing.png".len], "missing.png" });
    defer alloc.free(missing);
    var manager: Manager = .{};
    defer manager.deinit();
    var playback: Playback = .{ .manager = &manager };
    defer playback.deinit(94);

    try playback.reset(94, .{ .source = .image, .path = path });
    try waitForPlaybackFrame(&playback, 94);
    const player = playback.current.?;
    const frame = playback.frame.?;
    try playback.reset(94, .{ .source = .image, .path = missing });
    try std.testing.expectEqual(player, playback.current.?);
    try std.testing.expect(playback.pending != null);

    var notified = false;
    const deadline = nowMs() + 3000;
    while (nowMs() < deadline) {
        const refresh = playback.refresh(94, .{ .width = 64, .height = 64 }, .cover);
        if (refresh.pending_error) |err| {
            try std.testing.expectEqual(error.FileNotFound, err);
            notified = true;
            break;
        }
        sleepMs(10);
    }
    try std.testing.expect(notified);
    try std.testing.expectEqual(player, playback.current.?);
    try std.testing.expectEqual(frame, playback.frame.?);

    const pending = playback.pending.?;
    try playback.reset(94, .{ .source = .image, .path = missing });
    try std.testing.expectEqual(pending, playback.pending.?);
    try std.testing.expectEqual(player, playback.current.?);
    try std.testing.expectEqual(frame, playback.frame.?);

    var invalid: Settings = .{ .source = .image, .path = missing };
    invalid.max_fps = 0;
    try std.testing.expectError(error.InvalidMediaLimits, playback.reset(94, invalid));
    try std.testing.expectEqual(player, playback.current.?);
    try std.testing.expectEqual(frame, playback.frame.?);
    try std.testing.expectEqual(@as(?*Player, null), playback.pending);
}

fn teardownTestWorker(done: *std.atomic.Value(bool)) void {
    sleepMs(200);
    done.store(true, .release);
}

test "background media release is asynchronous and manager waits for teardown" {
    var manager: Manager = .{};
    var done: std.atomic.Value(bool) = .init(false);
    const player = try alloc.create(Player);
    player.* = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .settings = .{},
        .identity = "",
        .revision = 0,
        .key = null,
        .manager = &manager,
    };
    try manager.players.append(alloc, player);
    player.thread = try std.Thread.spawn(.{}, teardownTestWorker, .{&done});
    manager.release(player);
    try std.testing.expectEqual(@as(usize, 1), manager.teardowns.load(.acquire));
    manager.deinit();
    try std.testing.expect(done.load(.acquire));
}

test "background media shares players and shuts down failing processes" {
    var manager: Manager = .{};
    defer manager.deinit();
    const settings: Settings = .{ .source = .video, .path = "/nonexistent/media.mp4", .ffprobe = "/nonexistent/ffprobe" };
    const first = (try manager.acquire(settings)).?;
    const second = (try manager.acquire(settings)).?;
    try std.testing.expectEqual(first, second);
    first.viewport(1, .{ .width = 1920, .height = 1080 }, .cover);
    try std.testing.expectEqual(@as(?u32, 1080), first.target(1920, 1080));
    first.removeViewport(1);
    manager.release(first);
    manager.release(second);
}

// Run with a short video supplied by dist/fork/test-media.sh. Ordinary unit
// tests do not depend on installed external tools or the network.
test "background media real decoder loops and resizes without freezing" {
    const fixture = (compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_VIDEO") catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer alloc.free(fixture);
    var manager: Manager = .{};
    defer manager.deinit();
    const player = (try manager.acquire(.{ .source = .video, .path = fixture, .max_fps = 15, .hardware_acceleration = .off })).?;
    defer manager.release(player);
    const start = nowMs();
    var first_sequence: u64 = 0;
    var last_sequence: u64 = 0;
    var saw_small = false;
    var saw_large = false;
    var last_change = start;
    while (nowMs() - start < 12000) {
        const elapsed = nowMs() - start;
        const height: f32 = if (elapsed < 6500) 64 else 180;
        player.viewport(1, .{ .width = height * 16 / 9, .height = height }, .cover);
        if (player.snapshot()) |frame| {
            defer frame.release();
            if (first_sequence == 0) first_sequence = frame.sequence;
            if (frame.sequence != last_sequence) {
                last_change = nowMs();
                last_sequence = frame.sequence;
            }
            if (frame.height <= 64) saw_small = true;
            if (saw_small and frame.height == 180) saw_large = true;
            try std.testing.expect(frame.nv12);
            try std.testing.expectEqual(@as(usize, frame.width) * frame.height * 3 / 2, frame.data.len);
            // The fixture lasts one second. This verifies continuous looping.
            if (saw_large and frame.timestamp > 7) break;
        }
        if (last_sequence != 0) try std.testing.expect(nowMs() - last_change < 2000);
        sleepMs(20);
    }
    try std.testing.expect(first_sequence != 0 and last_sequence > first_sequence);
    try std.testing.expect(saw_small and saw_large);
}

test "background media switches streamed video to cache and reopens offline" {
    const downloader = (compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_YT_DLP") catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer alloc.free(downloader);
    const decoder = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_FFMPEG")) orelse return error.SkipZigTest;
    defer alloc.free(decoder);
    const root = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_CACHE")) orelse return error.SkipZigTest;
    defer alloc.free(root);
    const calls_path = try std.fs.path.join(alloc, &.{ root, "metadata-calls-abcdefghijk" });
    defer alloc.free(calls_path);
    const cached_playback = try std.fs.path.join(alloc, &.{ root, "cached-abcdefghijk" });
    defer alloc.free(cached_playback);
    var manager: Manager = .{};
    defer manager.deinit();
    const settings: Settings = .{
        .source = .@"youtube-video",
        .url = "https://youtu.be/abcdefghijk",
        .yt_dlp = downloader,
        .ffmpeg = decoder,
        .max_height = 180,
        .hardware_acceleration = .off,
    };
    for (0..2) |iteration| {
        const player = (try manager.acquire(settings)).?;
        defer manager.release(player);
        const deadline = nowMs() + 15000;
        var saw_frame = false;
        var streamed_before_cache = false;
        while (nowMs() < deadline) {
            if (player.snapshot()) |frame| {
                frame.release();
                if (!saw_frame) {
                    saw_frame = true;
                    // The first frames are streamed while the download is
                    // still in progress, before any cached file plays.
                    if (iteration == 0) {
                        if (std.Io.Dir.cwd().access(compat.io(), cached_playback, .{})) |_| {} else |_| streamed_before_cache = true;
                    }
                }
            }
            if (saw_frame) {
                if (std.Io.Dir.cwd().access(compat.io(), cached_playback, .{})) |_| break else |_| {}
            }
            sleepMs(25);
        }
        try std.testing.expect(saw_frame);
        if (iteration == 0) try std.testing.expect(streamed_before_cache);
        try std.Io.Dir.cwd().access(compat.io(), cached_playback, .{});
    }
    var calls = try std.Io.Dir.cwd().openFile(compat.io(), calls_path, .{});
    defer calls.close(compat.io());
    // The second player, and the candidate that switched to cache, never
    // needed the resolver. Both used the completed leased rendition.
    try std.testing.expectEqual(@as(u64, 1), (try calls.stat(compat.io())).size);
}

test "background media live stream stops and resumes with the required network" {
    const downloader = (compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_ARTWORK_YT_DLP") catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer alloc.free(downloader);
    const decoder = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_FFMPEG")) orelse return error.SkipZigTest;
    defer alloc.free(decoder);
    const root = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_ARTWORK_ROOT")) orelse return error.SkipZigTest;
    defer alloc.free(root);
    const marker_path = try std.fs.path.join(alloc, &.{ root, "live-NetworkLive" });
    defer alloc.free(marker_path);
    const marker = try std.Io.Dir.cwd().createFile(compat.io(), marker_path, .{});
    marker.close(compat.io());

    var manager: Manager = .{};
    defer manager.deinit();
    try manager.setNetwork("Home");
    const player = (try manager.acquire(.{
        .source = .@"youtube-live",
        .url = "https://youtu.be/NetworkLive",
        .network = "Home",
        .yt_dlp = downloader,
        .ffmpeg = decoder,
        .max_height = 180,
        .hardware_acceleration = .off,
    })).?;
    defer manager.release(player);

    var deadline = nowMs() + 8000;
    var streaming = false;
    while (nowMs() < deadline) {
        if (player.snapshot()) |frame| {
            defer frame.release();
            if (frame.nv12) {
                streaming = true;
                break;
            }
        }
        sleepMs(20);
    }
    try std.testing.expect(streaming);

    try manager.setNetwork("Cafe");
    deadline = nowMs() + 2000;
    var cleared = false;
    while (nowMs() < deadline) {
        const frame = player.snapshot();
        if (frame) |value| value.release();
        if (player.isBlocked() and frame == null) {
            cleared = true;
            break;
        }
        sleepMs(10);
    }
    try std.testing.expect(cleared);
    try std.testing.expectEqual(@as(?anyerror, null), player.getError());

    try manager.setNetwork("Home");
    deadline = nowMs() + 5000;
    var resumed = false;
    while (nowMs() < deadline) {
        if (player.snapshot()) |frame| {
            defer frame.release();
            if (frame.nv12) {
                resumed = true;
                break;
            }
        }
        sleepMs(20);
    }
    try std.testing.expect(resumed);
}

test "background media cached rendition plays on a mismatched network" {
    const downloader = (compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_YT_DLP") catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer alloc.free(downloader);
    const decoder = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_FFMPEG")) orelse return error.SkipZigTest;
    defer alloc.free(decoder);
    const root = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_CACHE")) orelse return error.SkipZigTest;
    defer alloc.free(root);
    const cached_playback = try std.fs.path.join(alloc, &.{ root, "cached-NetworkVid1" });
    defer alloc.free(cached_playback);
    const calls_path = try std.fs.path.join(alloc, &.{ root, "metadata-calls-NetworkVid1" });
    defer alloc.free(calls_path);
    const uncached_calls_path = try std.fs.path.join(alloc, &.{ root, "metadata-calls-NetworkVid2" });
    defer alloc.free(uncached_calls_path);

    var manager: Manager = .{};
    defer manager.deinit();
    try manager.setNetwork("Home");
    const settings: Settings = .{
        .source = .@"youtube-video",
        .url = "https://youtu.be/NetworkVid1",
        .network = "Home",
        .yt_dlp = downloader,
        .ffmpeg = decoder,
        .max_height = 180,
        .hardware_acceleration = .off,
    };
    const first = (try manager.acquire(settings)).?;
    var deadline = nowMs() + 15000;
    while (nowMs() < deadline) {
        if (std.Io.Dir.cwd().access(compat.io(), cached_playback, .{})) |_| break else |_| {}
        sleepMs(25);
    }
    try std.Io.Dir.cwd().access(compat.io(), cached_playback, .{});
    manager.release(first);
    deadline = nowMs() + 3000;
    while (manager.teardowns.load(.acquire) != 0 and nowMs() < deadline) sleepMs(10);
    try std.testing.expectEqual(@as(usize, 0), manager.teardowns.load(.acquire));

    try manager.setNetwork("Cafe");
    const second = (try manager.acquire(settings)).?;
    defer manager.release(second);
    deadline = nowMs() + 5000;
    var cached_frames = false;
    while (nowMs() < deadline) {
        if (second.snapshot()) |frame| {
            defer frame.release();
            if (frame.nv12) {
                cached_frames = true;
                break;
            }
        }
        sleepMs(20);
    }
    try std.testing.expect(cached_frames);
    try std.testing.expect(!second.isBlocked());
    var calls = try std.Io.Dir.cwd().openFile(compat.io(), calls_path, .{});
    defer calls.close(compat.io());
    try std.testing.expectEqual(@as(u64, 1), (try calls.stat(compat.io())).size);

    const uncached = (try manager.acquire(.{
        .source = .@"youtube-video",
        .url = "https://youtu.be/NetworkVid2",
        .network = "Home",
        .yt_dlp = downloader,
        .ffmpeg = decoder,
        .max_height = 180,
        .hardware_acceleration = .off,
    })).?;
    defer manager.release(uncached);
    deadline = nowMs() + 3000;
    while (nowMs() < deadline and !uncached.isBlocked()) sleepMs(10);
    try std.testing.expect(uncached.isBlocked());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(compat.io(), uncached_calls_path, .{}));
}

test "background media resize keeps the in-progress download" {
    const downloader = (compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_YT_DLP") catch return error.SkipZigTest) orelse return error.SkipZigTest;
    defer alloc.free(downloader);
    const decoder = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_FFMPEG")) orelse return error.SkipZigTest;
    defer alloc.free(decoder);
    const root = (try compat.envVarOwned(alloc, "GHOSTTY_MEDIA_TEST_CACHE")) orelse return error.SkipZigTest;
    defer alloc.free(root);
    var manager: Manager = .{};
    defer manager.deinit();
    const player = (try manager.acquire(.{
        .source = .@"youtube-video",
        .url = "https://youtu.be/ResizeTest1",
        .yt_dlp = downloader,
        .ffmpeg = decoder,
        .hardware_acceleration = .off,
    })).?;
    defer manager.release(player);
    const cached_playback = try std.fs.path.join(alloc, &.{ root, "cached-ResizeTest1" });
    defer alloc.free(cached_playback);
    const deadline = nowMs() + 25000;
    var saw_frame = false;
    var cached = false;
    while (nowMs() < deadline) {
        // A viewport above the 720 default target forces an upgrade candidate
        // that re-resolves to the same format while the download runs.
        player.viewport(1, .{ .width = 1920, .height = 1080 }, .cover);
        if (player.snapshot()) |frame| {
            frame.release();
            saw_frame = true;
        }
        if (saw_frame) {
            if (std.Io.Dir.cwd().access(compat.io(), cached_playback, .{})) |_| {
                cached = true;
                break;
            } else |_| {}
        }
        sleepMs(25);
    }
    try std.testing.expect(saw_frame);
    try std.testing.expect(cached);
    var downloads = try std.Io.Dir.cwd().openFile(compat.io(), try std.fs.path.join(alloc, &.{ root, "download-calls-ResizeTest1" }), .{});
    defer downloads.close(compat.io());
    try std.testing.expectEqual(@as(u64, 1), (try downloads.stat(compat.io())).size);
    var calls = try std.Io.Dir.cwd().openFile(compat.io(), try std.fs.path.join(alloc, &.{ root, "metadata-calls-ResizeTest1" }), .{});
    defer calls.close(compat.io());
    try std.testing.expect((try calls.stat(compat.io())).size >= 2);
}

test "background media loop continues across nonzero seek wrap" {
    const a = std.testing.allocator;
    var tool_stop: std.atomic.Value(bool) = .init(false);
    const ffmpeg_version = Process.output(a, &.{ "ffmpeg", "-hide_banner", "-version" }, &tool_stop) catch return error.SkipZigTest;
    defer a.free(ffmpeg_version);
    const ffprobe_version = Process.output(a, &.{ "ffprobe", "-hide_banner", "-version" }, &tool_stop) catch return error.SkipZigTest;
    defer a.free(ffprobe_version);

    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    const root = try temp.dir.realPathFileAlloc(compat.io(), ".", a);
    defer a.free(root);
    const input = try std.fs.path.join(a, &.{ root, "loop.mp4" });
    defer a.free(input);
    const encoded = Process.output(a, &.{
        "ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=30:duration=4", "-pix_fmt", "yuv420p", "-c:v", "mpeg4", "-y", input,
    }, &tool_stop) catch return error.SkipZigTest;
    defer a.free(encoded);

    var manager: Manager = .{};
    defer manager.deinit();
    var player: Player = .{
        .arena = std.heap.ArenaAllocator.init(alloc),
        .settings = .{ .source = .video, .path = input, .max_height = 180, .hardware_acceleration = .off },
        .identity = "",
        .revision = 0,
        .key = null,
        .manager = &manager,
    };
    defer player.arena.deinit();
    defer if (player.frame) |frame| frame.release();

    const pipeline = try Player.Pipeline.start(&player, 180, nowMs() - 2500, null, false, false);
    defer pipeline.destroy();

    const start = nowMs();
    var last_sequence: u64 = 0;
    var last_timestamp: f64 = 0;
    var last_new_at: i64 = 0;
    var wrap_at: ?i64 = null;
    while (nowMs() - start < 7000) {
        const now = nowMs();
        if (pipeline.snapshot()) |frame| {
            defer frame.release();
            if (frame.sequence != last_sequence) {
                if (last_sequence != 0) try std.testing.expect(frame.timestamp > last_timestamp);
                last_sequence = frame.sequence;
                last_timestamp = frame.timestamp;
                last_new_at = now;
                if (wrap_at == null and frame.timestamp >= 4.0) wrap_at = now;
            }
        }
        if (wrap_at) |wrapped| {
            try std.testing.expect(now - last_new_at <= 500);
            if (now - wrapped >= 2000) break;
        }
        sleepMs(5);
    }
    try std.testing.expect(wrap_at != null);
    try std.testing.expect(nowMs() - wrap_at.? >= 2000);
}

test "background media viewport scales to the drawn surface size" {
    try std.testing.expectEqual(Viewport{ .width = 800, .height = 600, .surface_width = 800, .surface_height = 600 }, (Viewport{}).scaled(800, 600));
    try std.testing.expectEqual(Viewport{ .width = 2000, .height = 1056, .surface_width = 2000, .surface_height = 1056 }, (Viewport{ .width = 2000, .height = 1000, .surface_width = 2000, .surface_height = 1000 }).scaled(2000, 1056));
    try std.testing.expectEqual(Viewport{ .x = 1000, .width = 2000, .height = 1056, .surface_width = 1000, .surface_height = 1056 }, (Viewport{ .x = 1000, .width = 2000, .height = 1000, .surface_width = 1000, .surface_height = 1000 }).scaled(1000, 1056));
}
