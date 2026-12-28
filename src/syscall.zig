const std = @import("std");
const Io = std.Io;
const math = std.math;
const linux = std.os.linux;
const testing = std.testing;
const debug = std.debug;
const errno = linux.errno;
const builtin = @import("builtin");
const Clock = std.Io.Clock;
const iovec = std.posix.iovec;
const log = std.log.scoped(.syscall);
const iovec_const = std.posix.iovec_const;

pub const SockBlock = enum {
    Blocking,
    NonBlocking,
};

pub fn socket(mode: SockBlock) usize {
    const sock_type = linux.SOCK.STREAM | @as(u32, switch (mode) {
        .Blocking => 0,
        .NonBlocking => linux.SOCK.NONBLOCK,
    });
    return linux.socket(linux.AF.INET, sock_type, 0);
}

pub fn parse_addr(addr: []const u8) ?linux.sockaddr.in {
    var addr_u: u32 = 0;
    var octet: u32 = 0;
    var i: usize = 0;
    var pos: i32 = 0;
    var is_zero = false;

    for (0..4) |n_octet| {
        octet = 0;
        pos = 0;
        is_zero = false;

        while (i < addr.len and pos < 3 and addr[i] >= '0' and addr[i] <= '9') {
            if (pos == 0 and addr[i] == '0') is_zero = true;
            if (pos == 1 and is_zero) return null;

            octet *= 10;
            octet += addr[i] - '0';

            pos += 1;
            i += 1;
        }
        if (i == addr.len or
            pos == 0 or
            (n_octet == 3 and addr[i] != ':') or
            (n_octet < 3 and addr[i] != '.') or
            octet > math.maxInt(u8))
        {
            return null;
        }

        addr_u <<= 8;
        addr_u |= octet;
        i += 1;
    }

    var port: u32 = 0;
    const port_start = i;
    is_zero = false;
    while (i < addr.len and port <= math.maxInt(u16) and addr[i] >= '0' and addr[i] <= '9') {
        if (i == port_start and addr[i] == '0') is_zero = true;
        if (i == port_start + 1 and is_zero) return null;
        port *= 10;
        port += addr[i] - '0';

        i += 1;
    }
    if (i < addr.len or i == port_start or port > math.maxInt(u16)) {
        return null;
    }

    return switch (builtin.target.cpu.arch.endian()) {
        .big => .{ .addr = addr_u, .port = @truncate(port) },
        .little => .{ .addr = @byteSwap(addr_u), .port = @byteSwap(@as(u16, @truncate(port))) },
    };
}

pub const PollError = error{
    TooManyPollFds,
    OutOfMemory,
    Timeout,
    Unexpected,
};

pub fn pollRetry(
    io: Io,
    fds: []linux.pollfd,
    deadline: Clock.Timestamp,
) PollError!usize {
    while (true) {
        return poll(io, fds, deadline) catch |err| switch (err) {
            error.Intr => continue,
            else => |e| e,
        };
    }
}

pub fn poll(
    io: Io,
    fds: []linux.pollfd,
    deadline: Clock.Timestamp,
) (error{Intr} || PollError)!usize {
    const timeout = timeoutRemainingMs(io, deadline) orelse return error.Timeout;
    const poll_rc = linux.poll(fds.ptr, fds.len, timeout);
    return switch (linux.errno(poll_rc)) {
        .SUCCESS => if (poll_rc == 0) error.Timeout else poll_rc,
        .INTR => error.Intr,
        .INVAL => error.TooManyPollFds,
        .FAULT => |e| errnoBug("poll", e),
        else => |e| {
            logUnexpectedErr("poll", e);
            return error.Unexpected;
        },
    };
}

pub fn pollfd(fd: i32, events: i16) linux.pollfd {
    return .{ .events = events, .fd = fd, .revents = 0 };
}

fn timeoutRemainingMs(io: Io, deadline: Clock.Timestamp) ?i32 {
    const timeout = deadline.durationFromNow(io).raw.toMilliseconds();
    return if (timeout > 0) @intCast(timeout) else null;
}

pub const RecvAllError = error{
    UnexpectedEof,
    ConnectionReset,
    Unexpected,
    Timeout,
    OutOfMemory,
};

pub fn recvAllPoll(
    io: Io,
    fd: i32,
    buf: []u8,
    deadline: Clock.Timestamp,
) RecvAllError!void {
    var i: usize = 0;
    var fds = pollfd(fd, linux.POLL.IN);

    while (true) {
        const n = if (recvRetry(fd, buf[i..])) |n| switch (n) {
            0 => return RecvAllError.UnexpectedEof,
            else => n,
        } else |err| switch (err) {
            error.WouldBlock => 0,
            else => |e| return e,
        };

        i += n;

        if (i == buf.len) {
            return;
        }

        if (deadline.compare(.lte, .now(io, .awake))) {
            return error.Timeout;
        }

        _ = pollRetry(io, @as(*[1]linux.pollfd, &fds), deadline) catch |e| switch (e) {
            error.TooManyPollFds => unreachable,
            else => |e| return e,
        };
    }
}

pub const RecvError = error{
    WouldBlock,
    ConnectionReset,
    Unexpected,
    OutOfMemory,
};

pub fn recvRetry(fd: i32, buf: []u8) RecvError!usize {
    while (true) {
        const read_rc = linux.read(fd, buf.ptr, buf.len);
        return switch (errno(read_rc)) {
            .SUCCESS => read_rc,
            .INTR => continue,
            .AGAIN => error.WouldBlock,
            .CONNRESET => error.ConnectionReset,
            .NOMEM => error.OutOfMemory,
            .CONNREFUSED, .BADF, .FAULT, .NOTCONN, .NOTSOCK, .INVAL => |e| errnoBug("read", e),
            else => |e| {
                logUnexpectedErr("read", e);
                return error.Unexpected;
            },
        };
    }
}

pub fn recvvRetry(fd: i32, iovs: []iovec) RecvError!usize {
    while (true) {
        const readv_rc = linux.readv(fd, iovs.ptr, iovs.len);
        switch (linux.errno(readv_rc)) {
            .SUCCESS => return readv_rc,
            .INTR => continue,
            .AGAIN => return RecvError.WouldBlock,
            .NOMEM => return RecvError.OutOfMemory,
            .BADF,
            .FAULT,
            .NOTSOCK,
            .INVAL,
            .NOTCONN,
            => |e| errnoBug("readv", e),
            .CONNRESET => return RecvError.ConnectionReset,
            else => |e| {
                logUnexpectedErr("readv", e);
                return RecvError.Unexpected;
            },
        }
    }
}
pub const SendAllError = error{
    Timeout,
    ConnectionReset,
    Pipe,
    OutOfMemory,
    NotConnected,
    Unexpected,
};

/// Send a message through a connection oriented socket writing and waiting no longer than deadline
/// when it would block.
pub fn sendAllPoll(
    fd: i32,
    buf: []const u8,
    deadline: Io.Clock.Timestamp,
    io: Io,
) SendAllError!void {
    var i: usize = 0;
    var pfd = pollfd(fd, linux.POLL.OUT);

    while (true) {
        i += sendRetry(fd, buf[i..]) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => |e| return e,
        };

        if (i == buf.len) {
            return;
        }

        if (deadline.compare(.lte, .now(io, .awake))) {
            return error.Timeout;
        }

        _ = pollRetry(io, @as(*[1]linux.pollfd, &pfd), deadline) catch |e| switch (e) {
            error.OutOfMemory, error.Timeout, error.Unexpected => |e| return e,
            else => |e| zerrnoBug("poll", e),
        };
    }
}

pub const SendError = error{
    ConnectionReset,
    Pipe,
    OutOfMemory,
    Unexpected,
    WouldBlock,
};

/// Send to a socket while performing inner retry on EINTR.
pub fn sendRetry(fd: i32, buf: []const u8) SendError!usize {
    while (true) {
        const write_rc = linux.write(fd, buf.ptr, buf.len);
        return switch (errno(write_rc)) {
            .SUCCESS => write_rc,
            .INTR => continue,
            .CONNRESET => SendError.ConnectionReset,
            .NOMEM => SendError.OutOfMemory,
            .NOTCONN, .PIPE => SendError.Pipe,
            .AGAIN => SendError.WouldBlock,
            .NOTSOCK,
            .ACCES,
            .ALREADY,
            .DESTADDRREQ,
            .ISCONN,
            .MSGSIZE,
            .OPNOTSUPP,
            .BADF,
            => |e| errnoBug("write", e),
            else => |e| {
                logUnexpectedErr("write", e);
                return error.Unexpected;
            },
        };
    }
}

pub fn sendvAllPoll(fd: i32, io: Io, iovs: []iovec_const, deadline: Clock.Timestamp) SendAllError!void {
    var poll_fd = pollfd(fd, linux.POLL.IN);
    var i: usize = 0;

    while (true) {
        var n = sendvRetry(fd, iovs) catch |err| switch (err) {
            error.WouldBlock => 0,
            else => |e| return e,
        };

        for (iovs[i..]) |*iov| {
            if (n == 0) break;
            const len = @min(iov.len, n);
            n -= len;
            iov.base += len;
            iov.len -= len;
            i += @intFromBool(iov.len == 0);
        }

        if (i == iovs.len) {
            return;
        }

        _ = pollRetry(io, @as(*[1]linux.pollfd, &poll_fd), deadline) catch |err| switch (err) {
            error.TooManyPollFds => |e| zerrnoBug("poll", e),
            else => |e| return e,
        };
    }
}

pub fn sendvRetry(fd: i32, iovs: []iovec_const) SendError!usize {
    while (true) {
        const writev_rc = linux.writev(fd, iovs.ptr, iovs.len);
        return switch (errno(writev_rc)) {
            .SUCCESS => writev_rc,
            .INTR => continue,
            .AGAIN => SendError.WouldBlock,
            .CONNRESET => SendError.ConnectionReset,
            .NOMEM => SendError.OutOfMemory,
            .NOTCONN, .PIPE => SendError.Pipe,
            .NOTSOCK,
            .BADF,
            .ACCES,
            .ALREADY,
            .DESTADDRREQ,
            .ISCONN,
            .MSGSIZE,
            .OPNOTSUPP,
            => |e| errnoBug("writev", e),
            else => |e| {
                log.err("writev: unexpected error {t}", .{e});
                return SendError.Unexpected;
            },
        };
    }
}

pub fn sigprocmask(how: u32, mask: ?*const linux.sigset_t, oldset: ?*linux.sigset_t) void {
    switch (linux.errno(linux.sigprocmask(how, mask, oldset))) {
        .SUCCESS => {},
        else => |e| errnoBug("sigprocmask", e),
    }
}

pub fn errnoBug(syscall_name: []const u8, e: linux.E) noreturn {
    debug.panic("bug: unexpected error on {s} call: {t}\n", .{ syscall_name, e });
}

pub fn zerrnoBug(syscall_name: []const u8, e: anyerror) noreturn {
    debug.panic("bug: unexpected error on {s} call: {t}\n", .{ syscall_name, e });
}

pub fn logUnexpectedErr(comptime syscall_name: []const u8, e: anytype) void {
    log.err(syscall_name ++ ": unexpected error {t}", .{e});
}

pub fn iovecFromSlice(iov: *iovec, slice: []u8) void {
    iov.base = slice.ptr;
    iov.len = slice.len;
}

pub fn iovec_constFromSlice(iov: *iovec_const, slice: []const u8) void {
    iov.base = slice.ptr;
    iov.len = slice.len;
}

test "octet parser" {
    const addr: linux.sockaddr.in = parse_addr("192.168.1.1:8080") orelse .{ .addr = 0, .port = 0 };
    switch (builtin.target.cpu.arch.endian()) {
        .big => {
            try testing.expectEqual(0xc0a80101, addr.addr);
            try testing.expectEqual(0x1f90, addr.port);
        },
        .little => {
            try testing.expectEqual(0x0101a8c0, addr.addr);
            try testing.expectEqual(0x901f, addr.port);
        },
    }
}

test "fuzz the address parse function" {
    try testing.fuzz({}, fuzzAddrParseFn, .{});
}

fn fuzzAddrParseFn(context: void, smith: *testing.Smith) !void {
    _ = context;
    var addr_buf: [40]u8 = undefined;

    while (!smith.eos()) {
        const addr = gen_str_addr(smith, &addr_buf);
        const full_addr = gen_full_addr(smith, &addr_buf, addr.len);

        const result = parse_addr(full_addr);
        const resok = if (result) |_| true else false;

        const sep_ix = std.mem.findScalar(u8, full_addr, ':');
        const is_correct_sep = sep_ix != null;

        const port_slice = if (sep_ix) |i| full_addr[i + 1 ..] else null;

        const port_has_no_leading_zero = if (sep_ix) |i|
            full_addr.len < i + 3 or full_addr[i + 1] != '0'
        else
            true;

        const port_parse_is_ok = if (port_slice) |s|
            if (std.fmt.parseUnsigned(u16, s, 10)) |_| true else |_| false
        else
            false;

        const port_is_ascii = if (port_slice) |s| for (s) |c| {
            if (c < '0' or c > '9') break false;
        } else blk: {
            break :blk true;
        } else false;

        const has_port = if (port_slice) |s| s.len > 0 else false;

        const std_addr = if (sep_ix) |i| full_addr[0..i] else full_addr;

        const std_result = Io.net.Ip4Address.parse(std_addr, 0);

        const stdok = if (std_result) |_| true else |_| false;

        errdefer debug.print(
            \\
            \\Address: |{s}|,
            \\Address s: |{x}|,
            \\
            \\stdok: {},
            \\is_correct_sep: {},
            \\port_is_ascii: {},
            \\port_has_no_leading_zero: {},
            \\post_parse_is_ok: {},
            \\has_port: {},
            \\
            \\resok: {},
            \\
        ,
            .{
                full_addr,
                full_addr,
                stdok,
                is_correct_sep,
                port_is_ascii,
                port_has_no_leading_zero,
                port_parse_is_ok,
                has_port,
                resok,
            },
        );

        try testing.expectEqual(
            stdok and is_correct_sep and port_is_ascii and port_has_no_leading_zero and port_parse_is_ok and has_port,
            resok,
        );
        if (std_result) |stdres| {
            if (result) |res| {
                const stdresu32addr = std.mem.readInt(u32, &stdres.bytes, .big);
                try testing.expectEqual(@byteSwap(stdresu32addr), res.addr);
            }
        } else |_| {}
    }
}

fn gen_full_addr(s: *testing.Smith, addr_buf: *[40]u8, addr_len: usize) []u8 {
    addr_buf[addr_len] = s.valueWeighted(u8, &[_]testing.Smith.Weight{
        .rangeLessThan(u8, 0, ':', 1),
        .value(u8, ':', 254 * 9),
        .rangeAtMost(u8, ':' + 1, 255, 1),
    });
    const port_buf = addr_buf[addr_len + 1 .. addr_len + 1 + 6];
    const port_len = s.sliceWeightedBytes(port_buf, &[_]testing.Smith.Weight{
        .rangeLessThan(u8, 0, '9', 1),
        .rangeAtMost(u8, '0', '9', 72),
        .rangeAtMost(u8, '9' + 1, 255, 1),
    });
    return addr_buf[0 .. addr_len + 1 + port_len];
}

fn gen_str_addr(s: *testing.Smith, addr_buf: *[40]u8) []u8 {
    const n_octets = s.valueRangeAtMost(u32, 0, 5);
    var addr_index: usize = 0;
    for (0..n_octets) |i| {
        if (i != 0) {
            addr_buf[addr_index] = s.valueWeighted(u8, &[_]testing.Smith.Weight{
                .rangeLessThan(u8, 0, '.', 1),
                .value(u8, '.', 254 * 9),
                .rangeAtMost(u8, '.' + 1, 255, 1),
            });
            addr_index += 1;
        }
        const byte_len = gen_str_byte(s, addr_buf[addr_index .. addr_index + 5]);
        addr_index += byte_len;
    }

    return addr_buf[0..addr_index];
}

fn gen_str_byte(s: *testing.Smith, buf: []u8) usize {
    return s.sliceWeightedBytes(buf, &[_]testing.Smith.Weight{
        .rangeLessThan(u8, 0, '0', 1),
        .rangeAtMost(u8, '0', '9', 254 * 9),
        .rangeAtMost(u8, '9' + 1, 255, 1),
    });
}
