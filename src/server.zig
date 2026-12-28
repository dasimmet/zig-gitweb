const std = @import("std");
const app = @import("app.zig");
const config = @import("config.zig");
const gitweb = @import("gitweb.zig");
const html = @import("html.zig");
const shared = @import("shared.zig");

const max_static_file_bytes = 64 * 1024 * 1024;

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 0,
    config_path: ?[]const u8 = null,
    scan_path: ?[]const u8 = null,
    static_dir: []const u8 = "static",
    include_non_bare: bool = false,
    show_help: bool = false,
};

pub const ArgError = error{
    MissingValue,
    InvalidPort,
    UnknownOption,
};

pub const TargetParts = struct {
    path: []const u8,
    query: []const u8,
};

const usage =
    \\Usage: git web [options]
    \\
    \\Options:
    \\  -H, --host <addr>       Listen address (default: 127.0.0.1)
    \\  -p, --port <port>       Listen port (default: 0 for random)
    \\  -c, --config <file>     Path to gitweb.conf
    \\  -s, --scan-path <dir>   Override scan-path directory
    \\      --static-dir <dir>  Static files directory (default: static)
    \\      --include-non-bare  Also discover and serve non-bare repositories
    \\  -h, --help              Show this help message and exit
    \\
;

pub fn parseArgs(args: []const []const u8) ArgError!Options {
    var opts: Options = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            opts.show_help = true;
        } else if (std.mem.eql(u8, arg, "-H") or std.mem.eql(u8, arg, "--host")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.host = args[i];
        } else if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.port = std.fmt.parseInt(u16, args[i], 10) catch return error.InvalidPort;
        } else if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.config_path = args[i];
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--scan-path")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.scan_path = args[i];
        } else if (std.mem.eql(u8, arg, "--static-dir")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            opts.static_dir = args[i];
        } else if (std.mem.eql(u8, arg, "--include-non-bare")) {
            opts.include_non_bare = true;
        } else {
            return error.UnknownOption;
        }
    }
    return opts;
}

pub fn splitTarget(target: []const u8) TargetParts {
    const without_fragment = if (std.mem.indexOfScalar(u8, target, '#')) |hash|
        target[0..hash]
    else
        target;

    if (std.mem.indexOfScalar(u8, without_fragment, '?')) |q| {
        return .{
            .path = without_fragment[0..q],
            .query = without_fragment[q + 1 ..],
        };
    }
    return .{
        .path = without_fragment,
        .query = "",
    };
}

pub fn isSafeStaticPath(rel_path: []const u8) bool {
    if (rel_path.len == 0) return false;
    if (!shared.isPathSafe(rel_path)) return false;
    if (std.mem.indexOfScalar(u8, rel_path, '\\') != null) return false;
    return true;
}

fn statusFromInt(code: u16) std.http.Status {
    return switch (code) {
        200 => .ok,
        201 => .created,
        204 => .no_content,
        301 => .moved_permanently,
        302 => .found,
        303 => .see_other,
        304 => .not_modified,
        400 => .bad_request,
        401 => .unauthorized,
        403 => .forbidden,
        404 => .not_found,
        405 => .method_not_allowed,
        500 => .internal_server_error,
        else => if (code >= 100 and code <= 599) @enumFromInt(code) else .ok,
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var arg_list: std.ArrayList([]const u8) = .empty;
    defer arg_list.deinit(gpa);

    var iter = init.minimal.args.iterate();
    _ = iter.next(); // skip argv[0]
    while (iter.next()) |arg| {
        try arg_list.append(gpa, arg);
    }

    var opts = parseArgs(arg_list.items) catch |err| {
        std.debug.print("Error parsing arguments: {s}\n\n{s}", .{ @errorName(err), usage });
        std.process.exit(1);
    };

    if (opts.show_help) {
        try std.Io.File.stdout().writeStreamingAll(io, usage);
        return;
    }

    app.initGit();
    defer app.deinitGit();
    app.setupEnvironment();

    var resolved_scan_path: ?[:0]u8 = null;
    defer if (resolved_scan_path) |p| gpa.free(p);
    if (opts.scan_path) |sp| {
        resolved_scan_path = try std.Io.Dir.cwd().realPathFileAlloc(io, sp, gpa);
        opts.scan_path = resolved_scan_path.?;
    }

    const address = try std.Io.net.IpAddress.resolve(io, opts.host, opts.port);
    var tcp_server = try address.listen(io, .{ .reuse_address = true });
    defer tcp_server.deinit(io);

    const bound_port = tcp_server.socket.address.getPort();
    std.debug.print("zig-gitweb {s} listening on http://{s}:{d}\n", .{ app.version, opts.host, bound_port });
    if (opts.scan_path) |sp| {
        std.debug.print("Scan path: {s}\n", .{sp});
    }
    if (opts.config_path) |cp| {
        std.debug.print("Config file: {s}\n", .{cp});
    }
    std.debug.print("Static dir: {s}\n", .{opts.static_dir});

    while (true) {
        const stream = tcp_server.accept(io) catch |err| {
            std.debug.print("Accept error: {s}\n", .{@errorName(err)});
            continue;
        };
        defer stream.close(io);

        handleConnection(gpa, io, init.environ_map, stream, opts) catch |err| {
            std.debug.print("Connection error: {s}\n", .{@errorName(err)});
        };
    }
}

fn handleConnection(
    gpa: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    stream: std.Io.net.Stream,
    opts: Options,
) !void {
    var read_buf: [8192]u8 = undefined;
    var write_buf: [8192]u8 = undefined;
    var stream_reader = stream.reader(io, &read_buf);
    var stream_writer = stream.writer(io, &write_buf);

    var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);
    var req = http_server.receiveHead() catch |err| switch (err) {
        error.HttpConnectionClosing => return,
        else => return err,
    };

    const target = req.head.target;
    const method = @tagName(req.head.method);
    const parts = splitTarget(target);

    if (req.head.method == .GET or req.head.method == .HEAD) {
        if (try tryServeStatic(gpa, io, &req, opts.static_dir, parts.path)) {
            std.debug.print("{s} {s} -> 200 (static)\n", .{ method, target });
            return;
        }
    }

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const req_alloc = arena.allocator();

    var ctx = try gitweb.Context.init(req_alloc, io);
    ctx.environ_map = environ_map;
    defer ctx.deinit();

    if (opts.config_path) |cfg_path| {
        config.loadConfigFromFile(&ctx, cfg_path) catch |err| {
            std.debug.print("Config error ({s}): {s}\n", .{ cfg_path, @errorName(err) });
            try req.respond("Internal Server Error: failed to load config\n", .{
                .status = .internal_server_error,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=UTF-8" },
                },
            });
            return;
        };
    } else {
        try config.loadConfig(&ctx);
    }

    if (opts.scan_path) |sp| {
        if (ctx.cfg.scanpath) |old| {
            ctx.allocator.free(old);
        }
        ctx.cfg.scanpath = try ctx.allocator.dupe(u8, sp);
    }

    if (opts.include_non_bare) {
        ctx.cfg.include_non_bare = true;
    }

    ctx.env.query_string = parts.query;
    ctx.env.path_info = parts.path;
    ctx.env.request_method = method;

    ctx.parseRequest(parts.query, parts.path, method) catch |err| {
        if (err == error.RepositoryNotFound) {
            std.debug.print("{s} {s} -> 404\n", .{ method, target });
            try req.respond("Repository not found\n", .{
                .status = .not_found,
                .keep_alive = false,
                .extra_headers = &.{
                    .{ .name = "content-type", .value = "text/plain; charset=UTF-8" },
                },
            });
            return;
        }
        std.debug.print("{s} {s} -> 500 ({s})\n", .{ method, target, @errorName(err) });
        try req.respond("Internal Server Error\n", .{
            .status = .internal_server_error,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/plain; charset=UTF-8" },
            },
        });
        return;
    };

    var content_writer: std.Io.Writer.Allocating = .init(req_alloc);
    defer content_writer.deinit();

    const resp = app.renderResponse(&ctx, &content_writer) catch |err| {
        std.debug.print("{s} {s} -> 500 ({s})\n", .{ method, target, @errorName(err) });
        try req.respond("Internal Server Error\n", .{
            .status = .internal_server_error,
            .keep_alive = false,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/plain; charset=UTF-8" },
            },
        });
        return;
    };

    var headers_buf: [3]std.http.Header = undefined;
    var headers_len: usize = 0;

    headers_buf[headers_len] = .{ .name = "content-type", .value = resp.content_type };
    headers_len += 1;

    headers_buf[headers_len] = .{ .name = "cache-control", .value = resp.cache_control };
    headers_len += 1;

    if (resp.content_disposition) |disposition| {
        headers_buf[headers_len] = .{ .name = "content-disposition", .value = disposition };
        headers_len += 1;
    }

    const status = statusFromInt(resp.status);
    std.debug.print("{s} {s} -> {d}\n", .{ method, target, resp.status });

    try req.respond(resp.body, .{
        .status = status,
        .keep_alive = false,
        .extra_headers = headers_buf[0..headers_len],
    });
}

fn tryServeStatic(
    gpa: std.mem.Allocator,
    io: std.Io,
    req: *std.http.Server.Request,
    static_dir: []const u8,
    raw_path: []const u8,
) !bool {
    if (raw_path.len <= 1 or raw_path[0] != '/') return false;

    const decoded = try html.urlDecode(gpa, raw_path[1..]);
    defer gpa.free(decoded);

    if (!isSafeStaticPath(decoded)) return false;

    var dir = std.Io.Dir.cwd().openDir(io, static_dir, .{}) catch return false;
    defer dir.close(io);

    const file = dir.openFile(io, decoded, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.IsDir => return false,
        else => return err,
    };
    defer file.close(io);

    const stat = file.stat(io) catch return false;
    if (stat.kind != .file) return false;

    var read_buf: [4096]u8 = undefined;
    var file_reader = file.reader(io, &read_buf);
    const body = file_reader.interface.allocRemaining(gpa, .limited(max_static_file_bytes)) catch |err| switch (err) {
        error.StreamTooLong => return false,
        else => return err,
    };
    defer gpa.free(body);

    const mime = shared.getMimeType(decoded);
    try req.respond(body, .{
        .status = .ok,
        .keep_alive = false,
        .extra_headers = &.{
            .{ .name = "content-type", .value = mime },
            .{ .name = "cache-control", .value = "public, max-age=3600" },
        },
    });
    return true;
}

// Tests
const testing = std.testing;

test parseArgs {
    const defaults = try parseArgs(&.{});
    try testing.expectEqualStrings("127.0.0.1", defaults.host);
    try testing.expectEqual(@as(u16, 0), defaults.port);
    try testing.expect(defaults.config_path == null);
    try testing.expect(defaults.scan_path == null);
    try testing.expectEqualStrings("static", defaults.static_dir);
    try testing.expect(!defaults.include_non_bare);
    try testing.expect(!defaults.show_help);

    const custom = try parseArgs(&.{
        "-H",                 "0.0.0.0",
        "--port",             "9090",
        "-c",                 "/tmp/gitweb.conf",
        "--scan-path",        "/srv/git",
        "--static-dir",       "/srv/static",
        "--include-non-bare",
    });
    try testing.expectEqualStrings("0.0.0.0", custom.host);
    try testing.expectEqual(@as(u16, 9090), custom.port);
    try testing.expectEqualStrings("/tmp/gitweb.conf", custom.config_path.?);
    try testing.expectEqualStrings("/srv/git", custom.scan_path.?);
    try testing.expectEqualStrings("/srv/static", custom.static_dir);
    try testing.expect(custom.include_non_bare);

    const help = try parseArgs(&.{"--help"});
    try testing.expect(help.show_help);

    try testing.expectError(error.InvalidPort, parseArgs(&.{ "-p", "notaport" }));
    try testing.expectError(error.MissingValue, parseArgs(&.{"--port"}));
    try testing.expectError(error.UnknownOption, parseArgs(&.{"--bogus"}));
}

test splitTarget {
    const root = splitTarget("/");
    try testing.expectEqualStrings("/", root.path);
    try testing.expectEqualStrings("", root.query);

    const with_query = splitTarget("/?r=demo&cmd=log");
    try testing.expectEqualStrings("/", with_query.path);
    try testing.expectEqualStrings("r=demo&cmd=log", with_query.query);

    const with_frag = splitTarget("/gitweb.css?v=1#top");
    try testing.expectEqualStrings("/gitweb.css", with_frag.path);
    try testing.expectEqualStrings("v=1", with_frag.query);
}

test isSafeStaticPath {
    try testing.expect(isSafeStaticPath("gitweb.css"));
    try testing.expect(isSafeStaticPath("assets/logo.png"));
    try testing.expect(!isSafeStaticPath(""));
    try testing.expect(!isSafeStaticPath("../etc/passwd"));
    try testing.expect(!isSafeStaticPath("/etc/passwd"));
    try testing.expect(!isSafeStaticPath("foo\\bar"));
}

test statusFromInt {
    try testing.expectEqual(std.http.Status.ok, statusFromInt(200));
    try testing.expectEqual(std.http.Status.see_other, statusFromInt(303));
    try testing.expectEqual(std.http.Status.not_found, statusFromInt(404));
    try testing.expectEqual(std.http.Status.ok, statusFromInt(0));
}
