// Bounded, unauthenticated downloads for Wick's upstream artifacts.
// RFC 9110 sections 10.2.2 and 15.4. Resolve each Location before connecting
// so even an intermediate redirect cannot downgrade the transport.
const std = @import("std");
const Io = std.Io;
const Str = []const u8;

pub fn get(io: Io, url: Str, buffer: []u8, timeout_seconds: u32) !Str {
    const Result = union(enum) { download: anyerror!Str, timer: Io.Cancelable!void };
    var results: [2]Result = undefined;
    var pending = Io.Select(Result).init(io, &results);
    // Join the losing operation before the caller can reuse its buffer.
    defer pending.cancelDiscard();
    try pending.concurrent(.timer, Io.sleep, .{ io, .fromSeconds(timeout_seconds), .awake });
    try pending.concurrent(.download, download, .{ io, url, buffer });
    switch (try pending.await()) {
        .download => |result| return result,
        .timer => |result| {
            try result;
            return error.DownloadTimeout;
        },
    }
}

fn download(io: Io, url: Str, buffer: []u8) anyerror!Str {
    var client = std.http.Client{
        .io = io,
        .allocator = std.heap.page_allocator,
        // GitHub's signed release URLs can exceed the default request buffer.
        .write_buffer_size = 16 * 1024,
    };
    defer client.deinit();
    var storage: [32 * 1024]u8 = undefined;
    var redirects: []u8 = &storage;
    var uri = try std.Uri.parse(url);
    for (0..6) |_| {
        if (!std.ascii.eqlIgnoreCase(uri.scheme, "https") or uri.user != null)
            return error.ExpectedHttps;
        var request = try client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{ .accept_encoding = .{ .override = "identity" } },
        });
        defer request.deinit();
        try request.sendBodiless();
        var response = try request.receiveHead(&.{});
        const head = &response.head;
        switch (head.status) {
            .ok => {
                if (head.content_encoding != .identity) return error.UnexpectedEncoding;
                return readBody(response.reader(&.{}), buffer, head.content_length);
            },
            .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                const location = head.location orelse return error.MissingLocation;
                if (location.len > redirects.len) return error.RedirectTooLong;
                @memcpy(redirects[0..location.len], location);
                uri = try uri.resolveInPlace(location.len, &redirects);
            },
            else => {
                std.log.err("Download failed with HTTP {d}", .{@backingInt(head.status)});
                return error.DownloadFailed;
            },
        }
    }
    return error.TooManyRedirects;
}

fn readBody(reader: *Io.Reader, buffer: []u8, length: ?u64) !Str {
    if (length) |size| if (size > buffer.len) return error.StreamTooLong;
    const size = try reader.readSliceShort(buffer);
    if (length) |expected| if (expected != size) return error.TruncatedDownload;
    if (size == buffer.len) {
        var extra: [1]u8 = undefined;
        if (try reader.readSliceShort(&extra) != 0) return error.StreamTooLong;
    }
    return buffer[0..size];
}

test "download limits include chunked bodies and allow exact fits" {
    var buffer: [3]u8 = undefined;
    var body = Io.Reader.fixed("123");
    try std.testing.expectEqualStrings("123", try readBody(&body, &buffer, null));
    body = .fixed("1234");
    try std.testing.expectError(error.StreamTooLong, readBody(&body, &buffer, 4));
    try std.testing.expectError(error.StreamTooLong, readBody(&body, &buffer, null));
    body = .fixed("12");
    try std.testing.expectError(error.TruncatedDownload, readBody(&body, &buffer, 3));
}

test "reject plaintext before opening a connection" {
    var buffer: [1]u8 = undefined;
    const result = get(std.testing.io, "http://example.org", &buffer, 30);
    try std.testing.expectError(error.ExpectedHttps, result);
}
