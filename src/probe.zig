//! Bounded connect for std.http.Client.
//!
//! std.http.Client cannot be given a connect timeout: std.Io.Threaded panics
//! on ConnectOptions.timeout and connectTcpOptions ignores its own timeout
//! field, while HostName.connect waits for every resolved address before it
//! returns. A blackholed route therefore parks the caller for the kernel's
//! full connect timeout. This module probes the resolved addresses with
//! non-blocking connects under one deadline and opens the request on the
//! single address that answered.

const std = @import("std");
const builtin = @import("builtin");

/// Longest address text this probe writes: an IPv6 literal in full form.
pub const probe_text_len = 45;

const PROBE_BATCH_SIZE: usize = 8;

/// Result of a probe batch.
pub const ProbeOutcome = union(enum) {
    /// Text form of an address that accepted a TCP connection inside the
    /// budget. The slice points into the caller-provided buffer.
    address: []const u8,
    /// Short error name for logging.
    failure: []const u8,
};

/// One in-flight non-blocking connect inside a probe batch.
const ProbeSlot = struct {
    fd: std.posix.fd_t = -1,
    ai: ?*std.c.addrinfo = null,
    done: bool = false,
    error_name: []const u8 = "probe-fail",
};

/// True for a loopback literal, which cannot blackhole: connect() either
/// succeeds or is refused at once, so probing it would only open a second
/// connection to the same server.
fn isLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "::1")) return true;
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (!std.mem.startsWith(u8, host, "127.")) return false;
    var it = std.mem.splitScalar(u8, host, '.');
    var parts: usize = 0;
    while (it.next()) |part| {
        if (part.len == 0 or part.len > 3) return false;
        for (part) |c| {
            if (!std.ascii.isDigit(c)) return false;
        }
        parts += 1;
    }
    return parts == 4;
}

/// Text form of ai's address, or null when it cannot be written.
///
/// IPv6 addresses with a non-zero scope id are rejected: their text form needs
/// an interface name, which this probe does not track.
fn addressText(ai: *std.c.addrinfo, out: *[probe_text_len]u8) ?[]const u8 {
    const bytes: [*]const u8 = @ptrCast(ai.addr.?);
    if (ai.family == std.c.AF.INET) {
        return std.fmt.bufPrint(out, "{d}.{d}.{d}.{d}", .{ bytes[4], bytes[5], bytes[6], bytes[7] }) catch null;
    }
    const scope_id = std.mem.readInt(u32, bytes[24..28], .little);
    if (scope_id != 0) return null;
    return std.fmt.bufPrint(out, "{x}:{x}:{x}:{x}:{x}:{x}:{x}:{x}", .{
        std.mem.readInt(u16, bytes[8..10], .big),
        std.mem.readInt(u16, bytes[10..12], .big),
        std.mem.readInt(u16, bytes[12..14], .big),
        std.mem.readInt(u16, bytes[14..16], .big),
        std.mem.readInt(u16, bytes[16..18], .big),
        std.mem.readInt(u16, bytes[18..20], .big),
        std.mem.readInt(u16, bytes[20..22], .big),
        std.mem.readInt(u16, bytes[22..24], .big),
    }) catch null;
}

fn getSocketError(fd: std.posix.fd_t) i32 {
    var err: i32 = 0;
    var len: std.c.socklen_t = @sizeOf(i32);
    const rc = std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, @ptrCast(&err), &len);
    if (rc < 0) return 0;
    return err;
}

fn socketErrorName(err: i32) []const u8 {
    // getsockopt returns a raw errno. Compare integers instead of building a
    // std.c.E value: an errno this build does not know would be illegal
    // behaviour in a safe build.
    const e = std.c.E;
    if (err == @backingInt(e.CONNREFUSED)) return "connect-refused";
    if (err == @backingInt(e.HOSTUNREACH)) return "host-unreachable";
    if (err == @backingInt(e.NETUNREACH)) return "network-unreachable";
    if (err == @backingInt(e.TIMEDOUT)) return "connect-timeout";
    if (err == @backingInt(e.CONNRESET)) return "connect-reset";
    if (err == @backingInt(e.ACCES)) return "access-denied";
    return "connect-fail";
}

/// Index of the first line at or after "from" that carries content.
fn nextSubstantive(lines: []const []const u8, from: usize) ?usize {
    var i = from;
    while (i < lines.len) : (i += 1) {
        const trimmed = std.mem.trim(u8, lines[i], " \r\t");
        if (trimmed.len == 0) continue;
        return i;
    }
    return null;
}

/// Probe host:port and return the text form of an address that accepted a TCP
/// connection inside the budget. Up to PROBE_BATCH_SIZE candidates are tried at
/// once, so a dead route cannot hide a healthy one.
pub fn probeHealthyAddress(
    host: []const u8,
    port: u16,
    timeout_ms: u64,
    out: *[probe_text_len]u8,
) ProbeOutcome {
    const c = std.c;

    // A loopback literal is returned as it is: connect() to it either succeeds
    // or is refused immediately, so a probe would only open a second connection
    // to the same server.
    if (host.len <= probe_text_len and isLoopbackHost(host)) {
        @memcpy(out[0..host.len], host);
        return .{ .address = out[0..host.len] };
    }

    // getaddrinfo wants NUL-terminated node and service strings.
    var host_buf: [256]u8 = undefined;
    if (host.len == 0 or host.len >= host_buf.len) return .{ .failure = "probe-fail" };
    @memcpy(host_buf[0..host.len], host);
    host_buf[host.len] = 0;
    const node_ptr: [*:0]u8 = host_buf[0..host.len :0].ptr;

    var service_buf: [8]u8 = undefined;
    const service = std.mem.printSentinel(&service_buf, "{d}", .{port}, 0) catch return .{ .failure = "probe-fail" };

    var hints: c.addrinfo = .{
        .flags = .{},
        .family = c.AF.UNSPEC,
        .socktype = c.SOCK.STREAM,
        .protocol = 0,
        .addrlen = 0,
        .canonname = null,
        .addr = null,
        .next = null,
    };

    var res: ?*c.addrinfo = null;
    const eai = c.getaddrinfo(node_ptr, service.ptr, &hints, &res);
    if (@backingInt(eai) != 0) {
        if (eai == c.EAI.NONAME) return .{ .failure = "dns-noname" };
        if (eai == c.EAI.NODATA) return .{ .failure = "dns-nodata" };
        return .{ .failure = "dns-fail" };
    }
    defer c.freeaddrinfo(res.?);

    const io = std.Io.Threaded.global_single_threaded.io();
    const start_ts = std.Io.Timestamp.now(io, .real);
    var last_error: ?[]const u8 = null;

    var slots: [PROBE_BATCH_SIZE]ProbeSlot = @splat(.{});
    var pfds: [PROBE_BATCH_SIZE]std.posix.pollfd = @splat(.{
        .fd = -1,
        .events = std.posix.POLL.OUT | std.posix.POLL.ERR,
        .revents = 0,
    });
    var slot_count: usize = 0;
    var healthy: ?[]const u8 = null;

    var node: ?*c.addrinfo = res.?;
    while (node) |ai| : (node = ai.next) {
        if (healthy != null) break;
        if (ai.addr == null) continue;
        const family = ai.family;
        if (family != c.AF.INET and family != c.AF.INET6) continue;
        if (slot_count >= PROBE_BATCH_SIZE) break;

        const fd = c.socket(@intCast(family), c.SOCK.STREAM, 0);
        if (fd < 0) {
            last_error = "socket";
            continue;
        }
        // Non-blocking so connect() returns EINPROGRESS instead of blocking.
        // The flag is 0x800 on Linux and 0x4 on darwin; a hard-coded 0x4 left
        // the Linux socket blocking, so a blackholed route parked connect().
        const O_NONBLOCK: c_int = if (builtin.os.tag == .linux) 0x800 else 0x4;
        const fl = c.fcntl(fd, c.F.GETFL, @as(c_int, 0));
        if (fl < 0 or c.fcntl(fd, c.F.SETFL, @as(c_int, fl | O_NONBLOCK)) < 0) {
            _ = c.close(fd);
            last_error = "fcntl";
            continue;
        }

        // Copy the sockaddr getaddrinfo filled, whole, into a storage buffer
        // large enough for IPv6. The layouts differ (darwin has a leading len
        // byte and a 16-bit family, Linux has only the 16-bit family), so
        // nothing here names a field only one platform has: the bytes go in
        // as they came, and the port is set through the family's own struct,
        // whose offsets are the platform's.
        var sa_storage: c.sockaddr.storage = std.mem.zeroes(c.sockaddr.storage);
        const ai_bytes: []const u8 = @as([*]const u8, @ptrCast(ai.addr.?))[0..ai.addrlen];
        const copy_len = @min(ai_bytes.len, @sizeOf(c.sockaddr.storage));
        @memcpy(@as([*]u8, @ptrCast(&sa_storage))[0..copy_len], ai_bytes[0..copy_len]);
        const sa: *c.sockaddr = @ptrCast(&sa_storage);
        if (family == c.AF.INET) {
            const sin: *c.sockaddr.in = @ptrCast(@alignCast(sa));
            sin.port = std.mem.nativeToBig(u16, port);
        } else {
            const sin6: *c.sockaddr.in6 = @ptrCast(@alignCast(sa));
            sin6.port = std.mem.nativeToBig(u16, port);
        }
        const sa_len: c.socklen_t = @intCast(ai.addrlen);

        // sa is already *c.sockaddr; passing &sa would hand connect() a pointer
        // to the local pointer variable and the kernel would reject it.
        const rc = c.connect(fd, sa, sa_len);
        if (rc == 0) {
            _ = c.close(fd);
            healthy = addressText(ai, out) orelse {
                last_error = "address-text";
                continue;
            };
            break;
        }
        const err = std.posix.errno(rc);
        if (err != .INPROGRESS and err != .AGAIN) {
            _ = c.close(fd);
            last_error = @tagName(err);
            continue;
        }

        slots[slot_count] = .{ .fd = fd, .ai = ai };
        pfds[slot_count].fd = fd;
        slot_count += 1;
    }

    var remaining = slot_count;
    while (healthy == null and remaining > 0) {
        const elapsed_ms = @divFloor(
            std.Io.Timestamp.now(io, .real).nanoseconds - start_ts.nanoseconds,
            std.time.ns_per_ms,
        );
        if (elapsed_ms >= @as(i96, @intCast(timeout_ms))) {
            // Unblock the in-flight connects so the syscalls return and the
            // fds do not leak. SHUT_RD never closes the fd.
            for (slots[0..slot_count]) |*slot| {
                if (!slot.done) _ = c.shutdown(slot.fd, c.SHUT.RD);
            }
            last_error = "timeout";
            break;
        }

        const prc = std.posix.poll(&pfds, 100);
        if (prc) |n| {
            if (n == 0) continue;
            for (slots[0..slot_count], pfds[0..slot_count]) |*slot, *pfd| {
                if (slot.done) continue;
                if (pfd.revents == 0) continue;
                // darwin reports a refused connect as POLLHUP alone, so any of
                // these bits ends the wait and SO_ERROR decides.
                const revents = pfd.revents;
                if (revents & std.posix.POLL.NVAL != 0) {
                    slot.error_name = "socket-invalid";
                } else if (revents & (std.posix.POLL.OUT | std.posix.POLL.ERR | std.posix.POLL.HUP) != 0) {
                    const so_err = getSocketError(slot.fd);
                    if (so_err != 0) {
                        slot.error_name = socketErrorName(so_err);
                    } else if (revents & std.posix.POLL.OUT != 0) {
                        if (addressText(slot.ai.?, out)) |text| {
                            healthy = text;
                            break;
                        }
                        slot.error_name = "address-text";
                    } else {
                        slot.error_name = "connect-hup";
                    }
                } else {
                    slot.error_name = "poll-revents";
                }
                slot.done = true;
                last_error = slot.error_name;
                pfd.fd = -1;
                remaining -= 1;
            }
            if (healthy != null) break;
        } else |perr| {
            last_error = @errorName(perr);
            break;
        }
    }

    for (slots[0..slot_count]) |slot| {
        if (slot.fd >= 0) _ = c.close(slot.fd);
    }
    if (healthy) |text| return .{ .address = text };
    return .{ .failure = last_error orelse "probe-fail" };
}

/// connectTcpOptions builds the TLS connection itself and asserts that
/// client.now is non-null; client.request normally primes the certificate
/// bundle first. Prime it here so a probed connection can be created before
/// the request.
pub fn ensureTlsReady(client: *std.http.Client) !void {
    if (std.http.Client.disable_tls) return;
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

pub const OpenError = std.http.Client.RequestError || error{ProbeFailed};

/// Open a request on a connection the connect probe validated.
///
/// timeout_ms bounds the probe; a route that never answers fails with
/// error.ProbeFailed instead of parking the caller. The caller still has to
/// send the body and read the response, and must call deinit() on the request.
pub fn openProbed(
    client: *std.http.Client,
    method: std.http.Method,
    url: []const u8,
    options: std.http.Client.RequestOptions,
    timeout_ms: u64,
) OpenError!std.http.Client.Request {
    const uri = std.Uri.parse(url) catch return error.UnsupportedUriScheme;
    const tls = std.mem.eql(u8, uri.scheme, "https") or std.mem.eql(u8, uri.scheme, "wss");
    const port: u16 = uri.port orelse if (tls) 443 else 80;

    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host_name = std.Io.net.HostName.fromUri(uri, &host_buf) catch return error.UriMissingHost;

    var probe_text: [probe_text_len]u8 = undefined;
    const ip_text = switch (probeHealthyAddress(host_name.bytes, port, timeout_ms, &probe_text)) {
        .address => |text| text,
        .failure => return error.ProbeFailed,
    };

    if (tls) ensureTlsReady(client) catch return error.CertificateBundleLoadFailure;
    const conn = client.connectTcpOptions(.{
        .host = .{ .bytes = ip_text },
        .port = port,
        .protocol = if (tls) .tls else .plain,
        .proxied_host = host_name,
        .proxied_port = port,
    }) catch |err| return err;

    var opts = options;
    opts.connection = conn;
    return client.request(method, uri, opts);
}

test "probeHealthyAddress picks a listening port and requestProbed reports a closed one" {
    const c = std.c;
    const lfd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try std.testing.expect(lfd >= 0);
    defer _ = c.close(lfd);

    var addr: c.sockaddr.in = std.mem.zeroes(c.sockaddr.in);
    addr.family = c.AF.INET;
    // darwin's sockaddr has a leading len byte; Linux's does not.
    if (comptime @hasField(c.sockaddr.in, "len")) addr.len = @sizeOf(c.sockaddr.in);
    addr.port = 0;
    addr.addr = std.mem.nativeToBig(u32, 0x7f000001);
    try std.testing.expectEqual(@as(c_int, 0), c.bind(lfd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    try std.testing.expectEqual(@as(c_int, 0), c.listen(lfd, 8));

    var bound: c.sockaddr.in = undefined;
    var bound_len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(lfd, @ptrCast(&bound), &bound_len));
    const open_port = std.mem.bigToNative(u16, bound.port);

    var text: [probe_text_len]u8 = undefined;
    switch (probeHealthyAddress("127.0.0.1", open_port, 2_000, &text)) {
        .address => |ip| try std.testing.expectEqualStrings("127.0.0.1", ip),
        .failure => return error.TestUnexpectedResult,
    }

    // Bind a second port and release it, so nothing is listening there.
    const cfd = c.socket(c.AF.INET, c.SOCK.STREAM, 0);
    try std.testing.expect(cfd >= 0);
    try std.testing.expectEqual(@as(c_int, 0), c.bind(cfd, @ptrCast(&addr), @sizeOf(c.sockaddr.in)));
    var closed_bound: c.sockaddr.in = undefined;
    var closed_len: c.socklen_t = @sizeOf(c.sockaddr.in);
    try std.testing.expectEqual(@as(c_int, 0), c.getsockname(cfd, @ptrCast(&closed_bound), &closed_len));
    const closed_port = std.mem.bigToNative(u16, closed_bound.port);
    _ = c.close(cfd);

    // A loopback literal is returned without probing, so the real connect is
    // what reports the closed port — and it does so immediately.
    switch (probeHealthyAddress("127.0.0.1", closed_port, 2_000, &text)) {
        .address => |ip| try std.testing.expectEqualStrings("127.0.0.1", ip),
        .failure => return error.TestUnexpectedResult,
    }

    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
    };
    defer client.deinit();

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/", .{closed_port});
    try std.testing.expectError(
        error.ConnectionRefused,
        openProbed(&client, .GET, url, .{}, 2_000),
    );
}

test "probeHealthyAddress stays inside its budget on a blackholed route" {
    const io = std.Io.Threaded.global_single_threaded.io();
    const t0 = std.Io.Timestamp.now(io, .real).nanoseconds;
    var text: [probe_text_len]u8 = undefined;
    _ = probeHealthyAddress("192.0.2.1", 443, 700, &text);
    const elapsed_ms = @divFloor(std.Io.Timestamp.now(io, .real).nanoseconds - t0, std.time.ns_per_ms);
    try std.testing.expect(elapsed_ms < 3_000);
}

test "ensureTlsReady primes the certificate bundle and stays idempotent" {
    var client: std.http.Client = .{
        .allocator = std.testing.allocator,
        .io = std.Io.Threaded.global_single_threaded.io(),
    };
    defer client.deinit();

    try std.testing.expect(client.now == null);
    try ensureTlsReady(&client);
    try std.testing.expect(client.now != null);

    // The second call must take the fast path and not rescan.
    try ensureTlsReady(&client);
}
