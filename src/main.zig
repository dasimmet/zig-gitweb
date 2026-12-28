const std = @import("std");
const gitweb = @import("gitweb.zig");
const cache = @import("cache.zig");
const cmd = @import("cmd.zig");
const config = @import("config.zig");
const app = @import("app.zig");

pub const version = app.version;

test {
    @import("std").testing.refAllDecls(@This());
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    // Initialize libgit2
    app.initGit();
    defer app.deinitGit();

    // Set up environment similar to cgit's constructor
    app.setupEnvironment();

    // Initialize context
    var ctx = try gitweb.Context.init(allocator, init.io);
    ctx.environ_map = init.environ_map;
    defer ctx.deinit();

    // Parse configuration
    try config.loadConfig(&ctx);

    // Process CGI request
    try processCgiRequest(&ctx);
}

fn processCgiRequest(ctx: *gitweb.Context) !void {
    var stdout_buf: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(ctx.io, &stdout_buf);
    const stdout = &stdout_writer.interface;
    defer stdout.flush() catch {};

    // Parse CGI environment variables
    const query_string = ctx.getEnv("QUERY_STRING") orelse "";
    const path_info = ctx.getEnv("PATH_INFO") orelse "";
    const request_method = ctx.getEnv("REQUEST_METHOD") orelse "GET";

    // Parse request
    try ctx.parseRequest(query_string, path_info, request_method);

    // Check cache if enabled
    if (ctx.cfg.cache_enabled) {
        if (try cache.tryServeFromCache(ctx, stdout)) {
            return;
        }
    }

    // Check if this is a non-HTML content request
    if (app.isNonHtmlCommand(ctx.cmd)) {
        // We need to buffer the content so we can determine MIME type first
        var content_writer: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer content_writer.deinit();

        // Call the handler to set MIME type and generate content
        try cmd.dispatch(ctx, &content_writer.writer);

        // Now output headers with correct MIME type
        try stdout.print("Content-Type: {s}\r\n", .{ctx.page.mimetype});

        // Add Content-Disposition header
        if (try app.getContentDisposition(ctx)) |disposition| {
            defer ctx.allocator.free(disposition);
            try stdout.print("Content-Disposition: {s}\r\n", .{disposition});
        }

        try stdout.writeAll("Cache-Control: no-cache, no-store\r\n");
        try stdout.writeAll("\r\n");

        // Output the content
        try stdout.writeAll(content_writer.written());
        return;
    }

    // Generate HTML response
    // Write HTTP headers directly to stdout
    try stdout.writeAll("Content-Type: text/html; charset=UTF-8\r\n");
    try stdout.writeAll("Cache-Control: no-cache, no-store\r\n");
    try stdout.writeAll("\r\n");

    // If caching is enabled, we need to buffer for cache update
    if (ctx.cfg.cache_enabled) {
        var buffer: std.Io.Writer.Allocating = .init(ctx.allocator);
        defer buffer.deinit();

        // Generate HTML content to buffer
        try app.generateHtmlContent(ctx, &buffer.writer);

        // Write to stdout
        try stdout.writeAll(buffer.written());

        // Update cache
        try cache.updateCache(ctx, buffer.written());
    } else {
        // Stream directly to stdout for best performance
        try app.generateHtmlContent(ctx, stdout);
    }
}
