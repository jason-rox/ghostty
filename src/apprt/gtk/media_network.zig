const std = @import("std");
const gio = @import("gio");
const glib = @import("glib");
const global = @import("../../global.zig");
const Application = @import("class/application.zig").Application;

const log = std.log.scoped(.media_network);
const alloc = std.heap.c_allocator;

var stop_flag: std.atomic.Value(bool) = .init(false);
var worker_thread: ?std.Thread = null;

pub fn start(app: *Application) void {
    if (worker_thread != null) return;
    stop_flag.store(false, .release);
    worker_thread = std.Thread.spawn(.{}, worker, .{app}) catch null;
}

pub fn stop() void {
    stop_flag.store(true, .release);
    if (worker_thread) |thread| thread.join();
    worker_thread = null;
}

fn worker(app: *Application) void {
    var connection: ?*gio.DBusConnection = null;
    defer if (connection) |value| value.unref();
    var last: ?[]u8 = null;
    defer if (last) |value| alloc.free(value);
    var pushed = false;
    var warned = false;

    while (!stop_flag.load(.acquire)) {
        if (app.core().media.wantsNetwork()) {
            if (connection == null) {
                var err: ?*glib.Error = null;
                connection = gio.busGetSync(.system, null, &err);
                if (err) |value| value.free();
            }
            if (connection) |bus| {
                if (query(bus)) |value| {
                    warned = false;
                    if (!pushed or !optionalStringEql(last, value)) {
                        app.core().media.setNetwork(value) catch {
                            app.core().media.setNetwork(null) catch {};
                        };
                        if (last) |old| alloc.free(old);
                        last = value;
                    } else if (value) |current| alloc.free(current);
                    pushed = true;
                } else |_| {
                    if (!warned) {
                        warned = true;
                        log.warn("unable to query NetworkManager primary connection", .{});
                    }
                    app.core().media.setNetwork(null) catch {};
                    if (last) |old| alloc.free(old);
                    last = null;
                    pushed = true;
                }
            } else {
                if (!warned) {
                    warned = true;
                    log.warn("unable to connect to the system bus for NetworkManager", .{});
                }
                app.core().media.setNetwork(null) catch {};
                pushed = true;
            }
        } else {
            pushed = false;
            if (last) |old| alloc.free(old);
            last = null;
        }

        for (0..20) |_| {
            if (stop_flag.load(.acquire)) break;
            std.Io.sleep(global.io(), .fromMilliseconds(100), .awake) catch {};
        }
    }
}

fn query(connection: *gio.DBusConnection) !?[]u8 {
    const primary_variant = try property(connection, "/org/freedesktop/NetworkManager", "org.freedesktop.NetworkManager", "PrimaryConnection");
    defer primary_variant.unref();
    try expectVariantType(primary_variant, "o");
    const primary = std.mem.span(primary_variant.getString(null));
    if (std.mem.eql(u8, primary, "/")) return null;
    const primary_path = try alloc.dupeZ(u8, primary);
    defer alloc.free(primary_path);

    const type_variant = try property(connection, primary_path, "org.freedesktop.NetworkManager.Connection.Active", "Type");
    defer type_variant.unref();
    try expectVariantType(type_variant, "s");
    const connection_type = std.mem.span(type_variant.getString(null));
    const id_variant = try property(connection, primary_path, "org.freedesktop.NetworkManager.Connection.Active", "Id");
    defer id_variant.unref();
    try expectVariantType(id_variant, "s");

    if (std.mem.eql(u8, connection_type, "802-11-wireless")) {
        const specific_variant = try property(connection, primary_path, "org.freedesktop.NetworkManager.Connection.Active", "SpecificObject");
        defer specific_variant.unref();
        try expectVariantType(specific_variant, "o");
        const specific = std.mem.span(specific_variant.getString(null));
        if (!std.mem.eql(u8, specific, "/")) {
            const specific_path = try alloc.dupeZ(u8, specific);
            defer alloc.free(specific_path);
            const ssid_variant = try property(connection, specific_path, "org.freedesktop.NetworkManager.AccessPoint", "Ssid");
            defer ssid_variant.unref();
            try expectVariantType(ssid_variant, "ay");
            var len: usize = 0;
            const bytes: [*]const u8 = @ptrCast(ssid_variant.getFixedArray(&len, 1));
            if (len != 0) return try alloc.dupe(u8, bytes[0..len]);
        }
    }

    const id = std.mem.span(id_variant.getString(null));
    if (id.len == 0) return null;
    return try alloc.dupe(u8, id);
}

fn property(connection: *gio.DBusConnection, path: [*:0]const u8, interface: [*:0]const u8, name: [*:0]const u8) !*glib.Variant {
    const children = [_]*glib.Variant{
        glib.Variant.newString(interface),
        glib.Variant.newString(name),
    };
    const parameters = glib.Variant.newTuple(children[0..].ptr, children.len);
    var err: ?*glib.Error = null;
    const reply = connection.callSync(
        "org.freedesktop.NetworkManager",
        path,
        "org.freedesktop.DBus.Properties",
        "Get",
        parameters,
        null,
        .{},
        1000,
        null,
        &err,
    ) orelse {
        if (err) |value| value.free();
        return error.DBusQueryFailed;
    };
    defer reply.unref();
    const child = reply.getChildValue(0);
    defer child.unref();
    return child.getVariant();
}

fn expectVariantType(value: *glib.Variant, expected: []const u8) !void {
    if (!std.mem.eql(u8, std.mem.span(value.getTypeString()), expected)) return error.DBusQueryFailed;
}

fn optionalStringEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a) |value| return if (b) |other| std.mem.eql(u8, value, other) else false;
    return b == null;
}
