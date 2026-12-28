const std = @import("std");
const gitweb = @import("gitweb.zig");
const cache = @import("cache.zig");
const cmd = @import("cmd.zig");
const html = @import("html.zig");
const git = @import("git.zig");

pub const version = "v0.1.0";

extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

pub fn initGit() void {
    _ = git.c.git_libgit2_init();

    // Set safe.directory to allow access to all repositories
    // This is needed when running as a different user (e.g., www-data)
    var git_config: ?*git.c.git_config = null;
    if (git.c.git_config_open_default(&git_config) == 0) {
        defer git.c.git_config_free(git_config);
        _ = git.c.git_config_set_string(git_config, "safe.directory", "*");
    }
}

pub fn deinitGit() void {
    _ = git.c.git_libgit2_shutdown();
}

pub fn setupEnvironment() void {
    _ = setenv("GIT_CONFIG_NOSYSTEM", "1", 1);
    _ = setenv("GIT_ATTR_NOSYSTEM", "1", 1);
    // Note: In Zig we don't unset HOME/XDG_CONFIG_HOME for safety
}

pub fn isNonHtmlCommand(cmd_name: []const u8) bool {
    return std.mem.eql(u8, cmd_name, "plain") or
        std.mem.eql(u8, cmd_name, "snapshot") or
        std.mem.eql(u8, cmd_name, "patch") or
        std.mem.eql(u8, cmd_name, "atom") or
        std.mem.eql(u8, cmd_name, "rawdiff") or
        std.mem.eql(u8, cmd_name, "clone");
}

pub fn getContentDisposition(ctx: *const gitweb.Context) !?[]const u8 {
    const filename = ctx.page.filename orelse return null;
    if (filename.len == 0) return null;

    // Use inline for images and PDFs (viewable in browser), attachment for others
    const disposition = if (std.mem.startsWith(u8, ctx.page.mimetype, "image/") or
        std.mem.eql(u8, ctx.page.mimetype, "application/pdf") or
        std.mem.eql(u8, ctx.page.mimetype, "text/plain") or
        std.mem.eql(u8, ctx.page.mimetype, "text/html"))
        "inline"
    else
        "attachment";

    return try std.fmt.allocPrint(ctx.allocator, "{s}; filename=\"{s}\"", .{ disposition, filename });
}

pub fn generateHtmlContent(ctx: *gitweb.Context, writer: anytype) !void {
    try html.writeHeader(ctx, writer);
    try cmd.dispatch(ctx, writer);
    try html.writeFooter(ctx, writer);
}

pub const RenderedResponse = struct {
    status: u16,
    content_type: []const u8,
    content_disposition: ?[]const u8 = null,
    cache_control: []const u8 = "no-cache, no-store",
    body: []const u8,
};

pub fn renderResponse(ctx: *gitweb.Context, buffer: *std.Io.Writer.Allocating) !RenderedResponse {
    if (isNonHtmlCommand(ctx.cmd)) {
        try cmd.dispatch(ctx, &buffer.writer);
        const content_disposition = try getContentDisposition(ctx);
        return .{
            .status = ctx.page.status,
            .content_type = ctx.page.mimetype,
            .content_disposition = content_disposition,
            .cache_control = ctx.page.cache_control orelse "no-cache, no-store",
            .body = buffer.written(),
        };
    }

    try generateHtmlContent(ctx, &buffer.writer);
    const body = buffer.written();

    if (ctx.cfg.cache_enabled) {
        try cache.updateCache(ctx, body);
    }

    return .{
        .status = ctx.page.status,
        .content_type = "text/html; charset=UTF-8",
        .cache_control = ctx.page.cache_control orelse "no-cache, no-store",
        .body = body,
    };
}
