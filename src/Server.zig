const std = @import("std");
const debug = std.debug;
const Io = std.Io;
const linux = std.os.linux;
const math = std.math;
const os = std.os;
const testing = std.testing;
const Thread = std.Thread;
const net = Io.net;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const assert = debug.assert;
const Clock = Io.Clock;
const Duration = Io.Duration;
const BufMap = std.BufMap;
const iovec = std.posix.iovec;
const ArrayList = std.ArrayList;
const builtin = @import("builtin");
const iovec_const = std.posix.iovec_const;

const protocol = @import("protocol.zig");
const response = protocol.response;
const request = protocol.request;
const syscall = @import("syscall.zig");

const Self = @This();

const log = std.log.scoped(.server);

allocator: Allocator,
io: Io,

read_timeout: Duration,
write_timeout: Duration,
idle_timeout: Duration,
grace_period: Duration,

workers: []Worker,
worker_threads: []Thread,
close_efd: i32,
signal_fd: i32,

map: BufMap,

const Worker = struct {
    allocator: Allocator align(std.atomic.cache_line),
    io: Io,

    server: *const Self,

    epoll_fd: i32,

    timer_buf: []Timer,
    timer_mappings: [2][]u32,

    connections: []Connection,
    free_slots: ArrayList(u32),
    listener: Listener,
    timers: TimerHeap,

    /// Buffer of max events processed on epoll loop.
    events: [512]linux.epoll_event,

    stop_efd: i32,
    signal_fd: i32,

    const TimerHeap = struct {
        data: ArrayList(Timer),
        conn_heap_map: []u32,
        heap_conn_map: []u32,

        fn init(buf: []Timer, map_buf: *const [2][]u32) TimerHeap {
            assert(buf.len == map_buf[0].len);
            assert(buf.len == map_buf[1].len);

            return .{
                .data = .initBuffer(buf),
                .conn_heap_map = map_buf[0],
                .heap_conn_map = map_buf[1],
            };
        }

        fn peek(self: TimerHeap) ?Timer {
            if (self.data.items.len == 0) {
                return null;
            }

            return self.data.items[0];
        }

        fn add(self: *TimerHeap, timer: Timer) void {
            self.data.appendAssumeCapacity(timer);
            self.conn_heap_map[timer.conn_idx] = @intCast(self.data.items.len - 1);
            self.heap_conn_map[self.data.items.len - 1] = timer.conn_idx;
            self.siftUp(@intCast(self.data.items.len - 1));
        }

        fn popMin(self: *TimerHeap) ?Timer {
            if (self.data.items.len == 0) {
                return null;
            }

            if (self.data.items.len > 1) {
                self.swap(0, self.data.items.len - 1);
            }
            self.data.items.len -= 1;

            self.siftDown(0);

            return self.data.items.ptr[self.data.items.len];
        }

        fn remove(self: *TimerHeap, conn_idx: u32) void {
            const idx = self.conn_heap_map[conn_idx];

            assert(idx < self.data.items.len);

            if (self.data.items.len == 1 or idx == 0) {
                _ = self.popMin();
                return;
            }

            self.swap(idx, self.data.items.len - 1);
            self.data.items.len -= 1;

            self.siftUp(idx);
            self.siftDown(idx);
        }

        fn siftUp(self: *TimerHeap, idx: u32) void {
            const parent = idx >> 1;
            const s = self.data.items;

            if (idx == 0 or s[parent].timestamp.nanoseconds <= s[idx].timestamp.nanoseconds) {
                return;
            }

            self.swap(parent, idx);
            self.siftUp(parent);
        }

        fn siftDown(self: *TimerHeap, idx: u32) void {
            const s = self.data.items;
            const child_1 = (idx + 1) * 2 - 1;
            const child_2 = child_1 + 1;
            var smallest = idx;

            if (child_1 < s.len and
                s[child_1].timestamp.nanoseconds < s[smallest].timestamp.nanoseconds)
            {
                smallest = child_1;
            }

            if (child_2 < s.len and
                s[child_2].timestamp.nanoseconds < s[smallest].timestamp.nanoseconds)
            {
                smallest = child_2;
            }

            if (smallest == idx) {
                return;
            }

            self.swap(smallest, idx);
            self.siftDown(smallest);
        }

        /// Assumes a and b are within range.
        /// Checks a == b;
        fn swap(self: *TimerHeap, a: usize, b: usize) void {
            if (a == b) {
                return;
            }

            std.mem.swap(Timer, &self.data.items[a], &self.data.items[b]);
            std.mem.swap(
                u32,
                &self.conn_heap_map[self.heap_conn_map[a]],
                &self.conn_heap_map[self.heap_conn_map[b]],
            );
            std.mem.swap(u32, &self.heap_conn_map[a], &self.heap_conn_map[b]);
        }

        test "add and popmin until empty" {
            const n: usize = 10;
            var buf: [n]Timer = undefined;
            var map1: [n]u32 = undefined;
            var map2: [n]u32 = undefined;
            var h: TimerHeap = .init(&buf, &.{ &map1, &map2 });

            var mapping: [n]u32 = std.simd.iota(u32, n);

            var r = std.Random.Xoroshiro128.init(@intCast(testing.random_seed));
            std.Random.shuffle(r.random(), u32, &mapping);

            for (0..10) |i| {
                h.add(.{
                    .conn_idx = @intCast(i),
                    .timestamp = Io.Timestamp.fromNanoseconds(@intCast(mapping[i])),
                });
            }
            for (0..10) |i| {
                var x = h.popMin() orelse unreachable;
                try testing.expectEqual(i, @as(usize, @intCast(x.timestamp.nanoseconds)));
            }
        }

        test "remove random" {
            const n: usize = 10;
            var buf: [n]Timer = undefined;
            var map1: [n]u32 = undefined;
            var map2: [n]u32 = undefined;
            var h: TimerHeap = .init(&buf, &.{ &map1, &map2 });

            var mapping: [n]u32 = .{ 7, 6, 5, 9, 3, 1, 0, 2, 4, 8 };

            for (0..n) |i| {
                h.add(.{
                    .conn_idx = @intCast(i),
                    .timestamp = Io.Timestamp.fromNanoseconds(@intCast(mapping[i])),
                });
            }

            h.remove(0);
            h.remove(5);

            var expected = [8]u32{ 0, 2, 3, 4, 5, 6, 8, 9 };
            for (0..8) |i| {
                var x = h.popMin() orelse unreachable;
                try testing.expectEqual(expected[i], @as(usize, @intCast(x.timestamp.nanoseconds)));
            }
        }

        test "removing a non-existing within range connection is a no-op" {
            const cap: usize = 5;
            const prefill: usize = 5;
            var buf: [cap]Timer = undefined;
            var map1: [cap]u32 = undefined;
            var map2: [cap]u32 = undefined;
            var h: TimerHeap = .init(&buf, &.{ &map1, &map2 });

            var mapping: [prefill]u32 = .{ 7, 6, 5, 9, 3 };

            for (0..prefill) |i| {
                h.add(.{
                    .conn_idx = @intCast(i),
                    .timestamp = Io.Timestamp.fromNanoseconds(@intCast(mapping[i])),
                });
            }

            h.remove(prefill); // out of prefill bounds
        }
    };

    const Timer = struct {
        timestamp: Io.Timestamp,
        conn_idx: u32,
    };

    fn init(
        self: *Worker,
        allocator: Allocator,
        io: Io,
        server: *const Self,
        stop_efd: i32,
        signal_fd: i32,
    ) error{OutOfMemory}!void {
        const max_fd = blk: {
            var rlimit: linux.rlimit = undefined;
            switch (linux.errno(linux.getrlimit(.NOFILE, &rlimit))) {
                else => |e| syscall.errnoBug("getrlimit", e),
            }
            break :blk rlimit.max;
        };

        self.allocator = allocator;
        self.io = io;

        self.server = server;

        self.connections = try allocator.alloc(Connection, max_fd);
        errdefer allocator.free(self.connections);

        {
            const buf = try allocator.alloc(u32, max_fd);
            self.free_slots = .fromOwnedSlice(buf);
        }
        errdefer self.free_slots.deinit(allocator);

        self.timer_mappings[0] = try allocator.alloc(u32, max_fd);
        errdefer allocator.free(self.timer_mappings[0]);

        self.timer_mappings[1] = try allocator.alloc(u32, max_fd);
        errdefer allocator.free(self.timer_mappings[1]);

        self.timer_buf = try allocator.alloc(Timer, max_fd);
        errdefer allocator.free(self.timer_buf);

        self.timers = .init(self.timer_buf, &self.timer_mappings);

        self.stop_efd = stop_efd;
        self.signal_fd = signal_fd;
        self.epoll_fd = -1;
    }

    fn deinit(self: *Worker) !void {
        self.allocator.free(self.connections);
        self.free_slots.deinit(self.allocator);
        self.allocator.free(self.timer_mappings[0]);
        self.allocator.free(self.timer_mappings[1]);
        self.allocator.free(self.timer_buf);
        self.listener.close();
    }

    fn bind(self: *Worker, addr: []const u8) !void {
        try self.listener.bind(addr, .{ .block = .NonBlocking, .reuse_port = true });
    }

    fn run(self: *Worker) error{ SystemResources, ConnectionUnusable }!void {
        // Create the epoll instance.
        {
            const epoll_create_rc = linux.epoll_create();
            switch (linux.errno(epoll_create_rc)) {
                .SUCCESS => {},
                else => |err| {
                    log.err("epoll_create: {t}", .{err});
                    return error.SystemResources;
                },
            }
            self.epoll_fd = @intCast(epoll_create_rc);
        }

        // Set initial epoll state.
        try self.epollAdd(self.listener.sock_fd, linux.EPOLL.IN);
        try self.epollAdd(self.stop_efd, linux.EPOLL.IN);
        try self.epollAdd(self.signal_fd, linux.EPOLL.IN);

        // Main epoll loop
        while (true) {
            const timeout: i32 = blk: {
                const next_timer = self.timers.peek();
                const timeout = if (next_timer) |t|
                    t.timestamp.withClock(.awake).durationFromNow(self.io).raw.toMilliseconds()
                else
                    -1;
                const timeout_i32: i32 = math.cast(i32, timeout) orelse {
                    debug.panic("epoll_wait: tried to timeout for {d}", .{timeout});
                };
                break :blk timeout_i32;
            };

            const n_evs = linux.epoll_wait(
                self.epoll_fd,
                self.events[0..].ptr,
                self.events.len,
                timeout,
            );

            if (n_evs != 0) {
                const result = try self.processEvents(n_evs);
                switch (result) {
                    .done => {
                        publishClosed(self.stop_efd);
                        return;
                    },
                    .@"continue" => {},
                }
            }

            self.cleanTimers();
        }
    }

    fn cleanTimers(self: *Worker) void {
        const t_now = Clock.Timestamp.now(self.io, .awake);

        while (self.timers.peek()) |last| {
            if (t_now.compare(.lt, last.timestamp.withClock(.awake))) {
                break;
            }

            const conn = &self.connections[last.conn_idx];

            conn.timeoutEvent();
            self.removeConnection(last.conn_idx);
        }
    }

    fn processEvents(self: *Worker, n_events: usize) !enum { done, @"continue" } {
        assert(n_events <= self.events.len);

        for (self.events[0..n_events]) |*ev| {
            const fd = ev.data.fd;

            if (fd == self.stop_efd or fd == self.signal_fd) {
                return .done;
            }

            if (fd == self.listener.sock_fd) {
                self.accept() catch |err| switch (err) {
                    error.WouldBlock => log.info("accept would block after poll in", .{}),
                    error.ConnLimit => log.warn("connection limit reached for worker", .{}),
                    else => |e| log.err("accept connection: {t}", .{e}),
                };
            } else {
                const fd_idx: usize = @intCast(ev.data.fd);
                try self.connections[fd_idx].handlePollEvent(self.allocator, ev.*);
            }
        }

        return .@"continue";
    }

    const AcceptError = error{
        ConnLimit,
    } || Listener.AcceptError;

    fn accept(self: *Worker) AcceptError!void {
        const free_slot = self.free_slots.getLastOrNull() orelse return error.ConnLimit;

        self.free_slots.items.len -= 1;
        errdefer self.free_slots.items.len += 1;

        const new_conn_fd = try self.listener.accept();
        self.connections[free_slot].init(new_conn_fd);
        self.timers.add(.{
            .conn_idx = free_slot,
            .timestamp = .addDuration(.now(self.io, .awake), self.server.idle_timeout),
        });
    }

    fn epollAdd(self: *Worker, fd: i32, events: u32) error{SystemResources}!void {
        var listener_event: linux.epoll_event = .{
            .events = events,
            .data = .{ .fd = fd },
        };
        switch (linux.errno(linux.epoll_ctl(
            self.epoll_fd,
            linux.EPOLL.CTL_ADD,
            fd,
            &listener_event,
        ))) {
            .SUCCESS => {},
            .NOMEM, .NOSPC => |err| {
                log.err("epoll_ctl_add: {t}", .{err});
                return error.SystemResources;
            },
            else => |err| syscall.errnoBug("epoll_ctl_add: {t}", err),
        }
    }

    fn removeConnection(self: *Worker, idx: u32) void {
        self.timers.remove(idx);
        self.free_slots.appendAssumeCapacity(idx);
    }
};

const Listener = struct {
    sock_fd: i32 = -1,
    backlog: u32 = 511,

    const BindError = error{
        PermissionDenied,
        TooManyOpenFiles,
        InsufficientMemory,
        InvalidAddress,
        AddressInUse,
    };

    const Options = struct {
        block: syscall.SockBlock,
        reuse_port: bool,
    };

    fn bind(self: *Listener, addr: []const u8, opts: Options) BindError!void {
        const socket_rc = syscall.socket(opts.block);
        switch (linux.errno(socket_rc)) {
            .SUCCESS => self.sock_fd = @intCast(socket_rc),
            .ACCES => return BindError.PermissionDenied,
            .MFILE, .NFILE => return BindError.TooManyOpenFiles,
            .NOBUFS, .NOMEM => return BindError.InsufficientMemory,
            else => |e| syscall.errnoBug("socket", e),
        }

        {
            const optval: c_int = 1;
            const sso_rc = linux.setsockopt(
                self.sock_fd,
                linux.SOL.SOCKET,
                linux.SO.REUSEADDR,
                @ptrCast(&optval),
                @sizeOf(c_int),
            );
            switch (linux.errno(sso_rc)) {
                .SUCCESS => {},
                else => |e| syscall.errnoBug("setsockopt", e),
            }
        }

        if (opts.reuse_port) {
            const optval: c_int = 1;
            const sso_rc = linux.setsockopt(
                self.sock_fd,
                linux.SOL.SOCKET,
                linux.SO.REUSEPORT,
                @ptrCast(&optval),
                @sizeOf(c_int),
            );
            switch (linux.errno(sso_rc)) {
                .SUCCESS => {},
                else => |e| syscall.errnoBug("setsockopt", e),
            }
        }

        const sock_addr = syscall.parse_addr(addr) orelse return BindError.InvalidAddress;
        const bind_rc = linux.bind(
            self.sock_fd,
            @ptrCast(&sock_addr),
            @sizeOf(@TypeOf(sock_addr)),
        );
        switch (linux.errno(bind_rc)) {
            .SUCCESS => {},
            .ACCES, .ADDRNOTAVAIL, .FAULT => return BindError.InvalidAddress,
            .ADDRINUSE => return BindError.AddressInUse,
            .NOMEM => return BindError.InsufficientMemory,
            else => |e| syscall.errnoBug("bind", e),
        }

        const listen_rc = linux.listen(self.sock_fd, self.backlog);
        switch (linux.errno(listen_rc)) {
            .SUCCESS => {},
            .ADDRINUSE => return BindError.AddressInUse,
            else => |e| syscall.errnoBug("listen", e),
        }
    }

    const AcceptError = error{
        SystemResources,
        ConnectionFailed,
        WouldBlock,
    };

    /// Returns a connection fd.
    fn accept(self: *Listener) AcceptError!i32 {
        var peer_addr: linux.sockaddr = undefined;
        var peer_addr_len: linux.socklen_t = @sizeOf(@TypeOf(peer_addr));
        while (true) {
            const accept_rc = linux.accept4(
                self.sock_fd,
                &peer_addr,
                &peer_addr_len,
                linux.SOCK.NONBLOCK,
            );
            const conn_sock_fd: i32 = switch (linux.errno(accept_rc)) {
                .SUCCESS => @intCast(accept_rc),
                .AGAIN => return AcceptError.WouldBlock,
                .INTR => continue,
                .MFILE, .NFILE, .NOBUFS, .NOMEM => |e| {
                    log.warn("accept: {t}", .{e});
                    return AcceptError.SystemResources;
                },
                .PERM, .CONNABORTED => |e| {
                    log.warn("accept: {t}", .{e});
                    return AcceptError.ConnectionFailed;
                },
                .NETDOWN,
                .NOPROTOOPT,
                .HOSTDOWN,
                .NONET,
                .HOSTUNREACH,
                .NETUNREACH,
                => |e| {
                    log.warn("accept: {t}", .{e});
                    continue;
                },
                .BADF,
                .FAULT,
                .INVAL,
                .OPNOTSUPP,
                .PROTO,
                => |e| syscall.errnoBug("accept", e),
                else => |e| {
                    log.err("accept: unexpected error {t}", .{e});
                    continue;
                },
            };
            return conn_sock_fd;
        }
    }

    fn close(self: *Listener) void {
        if (self.sock_fd != -1) {
            const close_rc = linux.close(self.sock_fd);
            switch (linux.errno(close_rc)) {
                .SUCCESS, .INTR => {},
                .BADF => |e| syscall.errnoBug("close", e),
                else => |e| log.err("closing listener: {t}", .{e}),
            }
        }
    }

    const AddrError = error{
        InsufficientMemory,
        InvalidAddr,
    };

    fn localAddr(self: Listener, addr: *linux.sockaddr, len: *u32) AddrError!void {
        const rc = linux.getsockname(self.sock_fd, addr, len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .FAULT, .INVAL => return AddrError.InvalidAddr,
            .NOBUFS => return AddrError.InsufficientMemory,
            else => |e| syscall.errnoBug("getsockname", e),
        }
    }
};

/// Expected to be initialized in non-blocking mode.
const Connection = struct {
    sock_fd: i32 = -1,
    state: State,
    drain_buf: [4096]u8,
    tail_buf: [4096]u8,
    response_buffers: ResponseBuffers,
    request_buffers: RequestBuffers,

    const State = enum {
        idle,
        reading,
        writing,
        closed,
    };

    /// Frame buffer that would be filled for the response and the buffer that is filled with said
    /// frame, plus the response stored in the kv server.
    const ResponseBuffers = struct {
        frame_buf: [protocol.response.frame_size]u8,
        iovec_buf: [2]iovec_const,
    };

    const RwError = error{
        ConnectionUnusable,
        WouldBlock,
    };

    fn init(self: *Connection, fd: i32) void {
        self.sock_fd = fd;
        self.request_buffers.init(&self.tail_buf);
        self.response_buffers = undefined;
        self.drain_buf = undefined;
        self.tail_buf = undefined;
        self.state = .idle;
    }

    fn close(self: *Connection, allocator: Allocator) void {
        const rc = linux.close(self.sock_fd);
        switch (linux.errno(rc)) {
            .SUCCESS, .INTR => {},
            .BADF => |e| syscall.errnoBug("close", e),
            else => |e| log.err("closing connection: {t}", .{e}),
        }
        self.sock_fd = -1;
        self.request_buffers.reset(allocator);
        return;
    }

    // Depending on the current state of the connection, responds with timeout and closes.
    fn timeoutEvent(self: *Connection) void {
        switch (self.state) {
            .idle => unreachable,
            .closed => unreachable,
            .reading => {
                self.writeTimeoutResponse();
                self.shutdown();
            },
            .writing => {
                self.shutdown();
            },
        }
    }

    fn handlePollEvent(
        self: *Connection,
        allocator: Allocator,
        event: linux.epoll_event,
    ) !void {
        _ = event;
        switch (self.state) {
            .idle, .reading => {
                const done = try self.readEvent(allocator);
                if (done) {
                    self.state = .writing;
                } else {
                    self.state = .reading;
                }
            },
            .writing => {
                try self.writeEvent();
            },
            .closed => {},
        }
    }

    fn readEvent(self: *Connection, allocator: Allocator) !bool {
        while (!self.request_buffers.done()) {
            const iovs = self.request_buffers.writeRegion();
            const n_read = self.readv(iovs) catch |err| switch (err) {
                error.WouldBlock => return false,
                else => |e| return e,
            };
            self.request_buffers.commit(allocator, n_read);
        }

        return true;
    }

    fn writeEvent(self: *Connection) !void {
        _ = self;
    }

    /// Shuts down the write side of the socket.
    fn shutdown(self: *Connection) void {
        const shut_rc = linux.shutdown(self.sock_fd, linux.SHUT.WR);
        switch (linux.errno(shut_rc)) {
            .SUCCESS, .NOTCONN => {},
            else => |e| syscall.errnoBug("shutdown", e),
        }
    }

    fn writeTimeoutResponse(self: *Connection) void {
        _ = self;
    }

    const WriteError = error{
        Timeout,
        ConnectionUnusable,
    };

    fn writevAll(
        self: *Connection,
        iovs: []iovec_const,
    ) WriteError!void {
        const deadline = self.makeDeadline(self.write_timeout);
        syscall.sendvAllPoll(self.sock_fd, self.io, iovs, deadline) catch |err| switch (err) {
            error.Timeout => |e| return e,
            error.Unexpected => {
                log.err("write response: unexpected error", .{});
                return error.ConnectionUnusable;
            },
            else => |e| {
                log.info("writev response: {t}", .{e});
                return error.ConnectionUnusable;
            },
        };
    }

    fn readv(self: *Connection, iovs: []iovec) RwError!usize {
        return syscall.recvvRetry(self.sock_fd, iovs) catch |err| switch (err) {
            error.WouldBlock => |e| e,
            error.ConnectionReset => |e| {
                log.info("connection readv: {t}", .{e});
                return RwError.ConnectionUnusable;
            },
            error.OutOfMemory => |e| {
                log.warn("connection readv: {t}", .{e});
                return RwError.ConnectionUnusable;
            },
            error.Unexpected => {
                log.err("connection readv: unexpected error", .{});
                return RwError.ConnectionUnusable;
            },
        };
    }

    fn read(self: *Connection, buf: []u8) RwError!usize {
        return syscall.recvRetry(self.sock_fd, buf) catch |err| switch (err) {
            error.WouldBlock => |e| e,
            error.ConnectionReset => |e| {
                log.info("connection read: {t}", .{e});
                return RwError.ConnectionUnusable;
            },
            error.OutOfMemory => |e| {
                log.warn("connection read: {t}", .{e});
                return RwError.ConnectionUnusable;
            },
            error.Unexpected => {
                log.err("connection read: unexpected error", .{});
                return RwError.ConnectionUnusable;
            },
        };
    }

    fn write(self: *Connection, buf: []const u8) RwError!usize {
        return syscall.sendRetry(self.sock_fd, buf.ptr, buf.len) catch |err| switch (err) {
            error.ConnectionReset, error.Pipe => |e| {
                log.info("connection write: {t}", .{e});
                return RwError.ConnectionUnusable;
            },
            error.OutOfMemory => |e| {
                log.warn("connection write: {t}", .{e});
                return RwError.ConnectionUnusable;
            },
            error.Unexpected => {
                log.err("connection write: unexpected error", .{});
                return RwError.ConnectionUnusable;
            },
            error.WouldBlock => |e| return e,
        };
    }
};

const Request = struct {
    op: protocol.Op,
    key: []u8,
    value: ?[]u8,
};

const RequestBuffers = struct {
    frame_buffer: [request.frame_size]u8 = undefined,
    frame: ArrayList(u8),

    tail: TailBuffer,

    key_buf: ?[]u8 = null,
    key: ?ArrayList(u8),

    value_buf: ?[]u8 = null,
    value: ?ArrayList(u8),

    iovec_buf: [3]iovec = undefined,
    iovecs: ArrayList(iovec),

    stage: enum { frame, kv } = .frame,

    err_reason: ?Diagnostics,

    const Diagnostics = union(enum) {
        parse: request.InvalidFrame,
        oom,
    };

    const TailBuffer = struct {
        r: usize = 0,
        w: usize = 0,
        buf: []u8,

        fn writeRegion(self: *TailBuffer, iovs: *ArrayList(iovec)) error{TailBufferFull}!void {
            const cap = self.buf.len;
            const mask = cap - 1;

            const len = self.unused();

            const wi = self.w & mask;

            const first = @min(len, cap - wi);
            const second = len - first;

            if (first == 0 and second == 0) return error.TailBufferFull;

            if (first > 0) {
                const s = iovs.addOneAssumeCapacity();
                syscall.iovecFromSlice(s, self.buf[wi..][0..first]);
            }

            if (second > 0) {
                const s = iovs.addOneAssumeCapacity();
                syscall.iovecFromSlice(s, self.buf[0..second]);
            }
        }

        fn commit(self: *TailBuffer, n: usize) void {
            self.w +%= n;
        }

        fn unused(self: TailBuffer) usize {
            return self.buf.len - (self.w -% self.r);
        }

        fn read(self: *TailBuffer, b: []u8) usize {
            const cap = self.buf.len;
            const mask = cap - 1;

            const len = self.w -% self.r;
            const to_read = @min(len, b.len);

            const ri = self.r & mask;

            const first = @min(to_read, cap - ri);
            const second = to_read - first;

            @memcpy(b[0..first], self.buf[ri..][0..first]);
            @memcpy(b[first..][0..second], self.buf[0..second]);

            self.r +%= to_read;

            return to_read;
        }

        fn reset(self: *TailBuffer) void {
            self.r = 0;
            self.w = 0;
        }
    };

    fn init(self: *RequestBuffers, tail_buf: []u8) void {
        assert(std.math.isPowerOfTwo(tail_buf.len));
        self.tail = .{ .buf = tail_buf };
        self.frame = .initBuffer(&self.frame_buffer);
        self.iovecs = .initBuffer(&self.iovec_buf);
        self.err_reason = null;
        self.stage = .frame;
        self.key = null;
        self.key_buf = null;
        self.value = null;
        self.value_buf = null;
    }

    fn deinit(self: *RequestBuffers, allocator: Allocator) void {
        if (self.key_buf) |kb| {
            allocator.free(kb);
        }
        self.key = null;
        self.key_buf = null;

        if (self.value_buf) |vb| {
            allocator.free(vb);
        }
        self.value = null;
        self.value_buf = null;
    }

    fn reset(self: *RequestBuffers, allocator: Allocator) void {
        self.deinit(allocator);
        self.frame.items.len = 0;
        self.tail.reset();
        self.iovecs.items.len = 0;
        self.stage = .frame;
        self.err_reason = null;
    }

    fn done(self: *RequestBuffers) bool {
        return self.err_reason != null or
            (full(self.frame) and
                self.key != null and
                full(self.key.?) and
                (self.value == null or full(self.value.?)));
    }

    fn claimRequest(self: *RequestBuffers, allocator: Allocator, diag: ?*Diagnostics) ?Request {
        if (self.err_reason) |r| {
            if (diag) |d| {
                d.* = r;
                return null;
            }
        }

        assert(full(self.frame));
        assert(self.key != null and full(self.key.?));
        assert(self.value == null or full(self.value.?));
        assert(self.stage == .kv);

        const req: Request = .{
            .op = request.frameOp(self.frame_buffer),
            .key = self.key_buf.?,
            .value = self.value_buf,
        };

        self.stage = .frame;
        self.iovecs.items.len = 0;
        self.key_buf = null;
        self.key = null;
        self.value_buf = null;
        self.value = null;
        self.frame.items.len = 0;

        self.frame.items.len += self.tail.read(self.frame.unusedCapacitySlice());

        if (full(self.frame)) {
            _ = self.transitionKvStage(allocator);
        }

        return req;
    }

    fn writeRegion(self: *RequestBuffers) []iovec {
        if (self.iovecs.items.len == 0) {
            switch (self.stage) {
                .frame => self.createFrameStageIovecs(),
                .kv => self.createKvStageIovecs(),
            }
        }
        return self.iovecs.items;
    }

    fn commit(self: *RequestBuffers, allocator: Allocator, n: usize) void {
        var to_commit = n;
        const iovs = self.iovecs.items;
        var remaining: usize = 0;

        for (iovs) |*iov| {
            const len = @min(to_commit, iov.len);
            iov.base += len;
            iov.len -= len;
            to_commit -= len;
            remaining += iov.len;
        }

        assert(to_commit == 0);

        if (self.stage == .frame and iovs[0].len == 0) {
            self.commitFrameStageIovecs();
            _ = self.transitionKvStage(allocator);
        } else if (self.stage == .kv and remaining == 0) {
            self.commitKvStageIovecs();
        }
    }

    fn commitKvStageIovecs(self: *RequestBuffers) void {
        self.key.?.expandToCapacity();
        if (self.value) |*v| {
            v.expandToCapacity();
        }
        self.iovecs.items.len = 0;
    }

    fn commitFrameStageIovecs(self: *RequestBuffers) void {
        self.frame.items.len = self.frame.capacity - self.iovecs.items[0].len;

        var remaining_tail: usize = 0;
        for (self.iovecs.items[1..]) |*iov| {
            remaining_tail += iov.len;
        }

        self.tail.commit(self.tail.unused() - remaining_tail);

        self.iovecs.items.len = 0;
    }

    fn transitionKvStage(self: *RequestBuffers, allocator: Allocator) bool {
        self.stage = .kv;

        var reason: request.InvalidFrame = undefined;
        if (!request.validateFrame(self.frame_buffer, &reason)) {
            self.err_reason = .{ .parse = reason };
            return false;
        }

        const kl = request.frameKeyLen(self.frame_buffer);
        self.key_buf = allocator.alloc(u8, kl) catch {
            self.err_reason = .oom;
            return false;
        };
        self.key = .initBuffer(self.key_buf.?);

        const vl = request.frameValueLen(self.frame_buffer);
        if (vl > 0) {
            self.value_buf = allocator.alloc(u8, vl) catch {
                self.err_reason = .oom;
                return false;
            };
            self.value = .initBuffer(self.value_buf.?);
        }

        self.key.?.items.len += self.tail.read(self.key.?.unusedCapacitySlice());

        if (self.value) |*v| {
            v.items.len += self.tail.read(v.unusedCapacitySlice());
        }

        return true;
    }

    fn createFrameStageIovecs(self: *RequestBuffers) void {
        appendUnused(&self.iovecs, self.frame);
        self.tail.writeRegion(&self.iovecs) catch unreachable;
    }

    fn createKvStageIovecs(self: *RequestBuffers) void {
        appendUnused(&self.iovecs, self.key.?);
        if (self.value) |*v| {
            appendUnused(&self.iovecs, v.*);
        }
    }

    inline fn full(lst: ArrayList(u8)) bool {
        return lst.items.len == lst.capacity;
    }

    inline fn appendUnused(lst: *ArrayList(iovec), s: ArrayList(u8)) void {
        const ptr = lst.addOneAssumeCapacity();
        syscall.iovecFromSlice(ptr, s.unusedCapacitySlice());
    }

    inline fn unusedCapacity(lst: ArrayList(u8)) usize {
        return lst.capacity - lst.items.len;
    }

    // test "parse errors" {
    //     var rb: RequestBuffers = undefined;
    //     var tail_buf: [64]u8 = undefined;
    //     rb.init(&tail_buf);

    //     try testing.expect(!rb.done());

    //     const region = rb.writeRegion();
    //     const n = testWriteIovs(region.?, &[_]u8{0} ** 10);
    //     rb.commit(testing.allocator, n);

    //     try testing.expect(rb.done());
    //     var diag: Diagnostics = undefined;
    //     try testing.expectEqual(null, rb.claimRequest(testing.allocator, &diag));
    //     try testing.expectEqual(request.InvalidFrame.malformed, diag.parse);

    //     rb.reset(testing.allocator);
    //     const region2 = rb.writeRegion();
    //     const n2 = testWriteIovs(region2.?, "\x00\x00\x00\x00\x00\x00\x00\x01\x00");
    //     rb.commit(testing.allocator, n2);
    //     try testing.expect(rb.done());
    // }

    // test "batched request is retained" {
    //     var arena = std.heap.ArenaAllocator.init(testing.allocator);
    //     defer arena.deinit();

    //     var rb: RequestBuffers = undefined;
    //     var tail_buf: [64]u8 = undefined;
    //     rb.init(&tail_buf);

    //     try testing.expect(!rb.done());

    //     const msg = try request.encodeAlloc(.get, "hello", "", arena.allocator());
    //     const msg2 = try request.encodeAlloc(.get, "hola", "", arena.allocator());
    //     const merged = try std.mem.concat(arena.allocator(), u8, &.{ msg, msg2 });

    //     const region = rb.writeRegion();
    //     const n = testWriteIovs(region.?, merged);
    //     rb.commit(testing.allocator, n);

    //     try testing.expect(rb.done());
    //     const req = rb.claimRequest(testing.allocator, null).?;
    //     defer testing.allocator.free(req.key);
    //     try testing.expectEqualSlices(u8, "hello", req.key);

    //     try testing.expect(rb.done());
    //     const req2 = rb.claimRequest(testing.allocator, null).?;
    //     defer testing.allocator.free(req2.key);
    //     try testing.expectEqualSlices(u8, "hola", req2.key);

    //     try testing.expect(!rb.done());
    // }

    fn testWriteIovs(iovs: []iovec, buf: []const u8) usize {
        var i: usize = 0;
        for (iovs) |*iov| {
            const len = @min(iov.len, buf.len - i);
            @memcpy(iov.base, buf[i..][0..len]);
            i += len;
            if (i == buf.len) break;
        }

        return i;
    }
};

pub const ServerOpts = struct {
    n_workers: usize,
    read_timeout: Duration = .fromSeconds(6),
    write_timeout: Duration = .fromSeconds(6),
    idle_timeout: Duration = .fromSeconds(10),
    grace_period: Duration = .fromSeconds(2),
    read_buf_size: usize = 1024 * 4,
    max_drain: usize = 1024 * 4,
};

// const Action = enum {
//     first_read,
//     subsequent_reads,
//     write,
//     encode,
//     handler,

//     fn description(self: Action) []const u8 {
//         return switch (self) {
//             .first_read => "reading request after idle",
//             .subsequent_reads => "reading remaining request",
//             .write => "writing response",
//             .encode => "encoding response",
//             .handler => "handling request",
//         };
//     }
// };

const RetryState = struct {
    const max_backoff: i32 = 1600;
    const initial_backoff: i32 = 200;

    backoff: i32 = initial_backoff,

    fn wait(self: *RetryState, io: Io) void {
        debug.print("backing off for {}ms\n", .{self.backoff});
        io.sleep(.fromMilliseconds(self.backoff), .awake) catch debug.panic("can't sleep", .{});
        if (self.backoff < max_backoff) self.backoff *= 2;
    }

    fn resetBackoff(self: *RetryState) void {
        self.backoff = initial_backoff;
    }
};

pub fn init(self: *Self, allocator: Allocator, io: Io, opts: ServerOpts) error{SystemResources}!void {
    const efd_rc = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    const efd: i32 = switch (linux.errno(efd_rc)) {
        .SUCCESS => @intCast(efd_rc),
        .MFILE, .NFILE, .NOMEM => |e| {
            log.err("eventfd: {t}", .{e});
            return error.SystemResources;
        },
        else => |e| syscall.errnoBug("eventfd", e),
    };
    errdefer closeWarn(efd, "event fd");

    var oldmask: linux.sigset_t = undefined;
    const signal_fd = try signalFd(&oldmask);
    errdefer {
        syscall.sigprocmask(linux.SIG.SETMASK, &oldmask, null);
        closeWarn(signal_fd, "signal fd");
    }

    const workers = allocator.alloc(Worker, opts.n_workers) catch |err| {
        log.err("alloc: {t}", .{err});
        return error.SystemResources;
    };
    errdefer allocator.free(workers);

    const threads = allocator.alloc(Thread, opts.n_workers) catch |err| {
        log.err("alloc: {t}", .{err});
        return error.SystemResources;
    };
    errdefer allocator.free(threads);

    self.* = .{
        .allocator = allocator,
        .io = io,
        .read_timeout = opts.read_timeout,
        .grace_period = opts.grace_period,
        .write_timeout = opts.write_timeout,
        .idle_timeout = opts.idle_timeout,
        .workers = workers,
        .worker_threads = threads,
        .close_efd = efd,
        .signal_fd = signal_fd,
        .map = BufMap.init(allocator),
    };

    for (self.workers, 0..) |*w, i| {
        w.init(allocator, self.io, self, efd, signal_fd) catch |err| {
            log.err("worker init: {t}", .{err});
            for (0..i) |k| {
                try self.workers[k].deinit();
            }
            return error.SystemResources;
        };
    }
}

pub fn close(self: *Self) void {
    self.map.deinit();
    closeWarn(self.close_efd, "event fd");
    var mask: linux.sigset_t = linux.sigemptyset();
    linux.sigaddset(&mask, linux.SIG.TERM);
    linux.sigaddset(&mask, linux.SIG.INT);
    syscall.sigprocmask(linux.SIG.UNBLOCK, &mask, null);
    closeWarn(self.signal_fd, "signal fd");
    self.allocator.free(self.workers);
    self.allocator.free(self.worker_threads);
}

fn signalFd(oldmask: *linux.sigset_t) error{SystemResources}!i32 {
    var mask = linux.sigemptyset();
    linux.sigaddset(&mask, .TERM);
    linux.sigaddset(&mask, .INT);

    const signal_fd_rc = linux.signalfd(-1, &mask, linux.SFD.CLOEXEC | linux.SFD.NONBLOCK);
    const signal_fd: i32 = switch (linux.errno(signal_fd_rc)) {
        .SUCCESS => @intCast(signal_fd_rc),
        .NOMEM, .MFILE, .NFILE => |e| {
            log.err("signalfd: {t}", .{e});
            return error.SystemResources;
        },
        else => |e| syscall.errnoBug("signalfd", e),
    };
    errdefer closeWarn(signal_fd);

    syscall.sigprocmask(linux.SIG.BLOCK, &mask, oldmask);

    return signal_fd;
}

pub fn bind(self: *Self, addr: []const u8) Listener.BindError!void {
    for (self.workers) |*w| {
        try w.bind(addr);
    }
}

pub fn serve(self: *Self) !void {
    for (self.workers, self.worker_threads, 0..) |*w, *tid, i| {
        tid.* = Thread.spawn(.{}, Worker.run, .{w}) catch |err| {
            log.err("spawning workers: {t}", .{err});
            publishClosed(self.close_efd);
            for (self.worker_threads[0..i]) |t| {
                t.join();
            }
            return err;
        };
    }

    for (self.worker_threads) |t| {
        t.join();
    }
}

fn publishClosed(close_fd: i32) void {
    const one: u64 = 1;
    switch (linux.errno(linux.write(close_fd, @ptrCast(&one), @sizeOf(u64)))) {
        .SUCCESS => {},
        else => |err| syscall.errnoBug("write", err),
    }
}

// pub fn init(self: *Self, allocator: Allocator, io: Io, opts: ServerOpts) error{OutOfMemory}!void {
//     self.io = io;
//     self.allocator = allocator;

//     self.listener = .{};

//     self.retry_state = .{};

//     // Allocate buffers from one block.
//     const mem_size = allocSize(opts.read_buf_size, opts.max_drain);
//     self.mem_buf = try allocator.alignedAlloc(
//         u8,
//         .fromByteUnits(std.atomic.cache_line),
//         mem_size.size,
//     );
//     self.request_bufs.init(self.mem_buf[0..mem_size.split]);
//     self.drain_buf = self.mem_buf[mem_size.split..];

//     self.read_timeout = opts.read_timeout;
//     self.write_timeout = opts.write_timeout;
//     self.idle_timeout = opts.idle_timeout;
//     self.grace_period = opts.grace_period;

//     self.map = BufMap.init(allocator);

//     installSigHandler();
// }

// pub fn listenAndServe(
//     self: *Self,
//     addr: []const u8,
// ) void {
//     self.bind(addr) catch |e| {
//         debug.print("failed to bind to address {s}: {s}\n", .{ addr, @errorName(e) });
//         return;
//     };

//     var localaddr: linux.sockaddr.in = undefined;
//     self.localAddr(&localaddr) catch |e| {
//         debug.print("failed to get local address: {s}\n", .{@errorName(e)});
//         return;
//     };

//     const addr_str = formatAddr(localaddr);
//     debug.print("Listening and serving on {s}\n", .{std.mem.span(addr_str[0..].ptr)});

//     self.serve();
// }

// fn listenAndServeOne(self: *Self) Listener.AcceptError!void {
//     var conn: Connection = undefined;
//     const fd = try self.listener.accept();
//     conn.init(fd);
//     defer conn.close(self.allocator);
//     try self.handleConnection(&conn);
// }

// pub fn serve(self: *Self) void {
//     var conn: Connection = undefined;

//     while (true) {
//         const fd = self.listener.accept() catch |err| switch (err) {
//             error.Stop => {
//                 log.info("stopping the server", .{});
//                 return;
//             },
//             error.ConnectionFailed => {
//                 self.retry_state.resetBackoff();
//                 continue;
//             },
//             error.SystemResources => {
//                 self.retry_state.wait(self.io);
//                 continue;
//             },
//         };

//         self.retry_state.resetBackoff();

//         conn.init(fd);
//         // // const result = self.handleConnection(&conn);
//         // conn.close(self.allocator);

//         // result catch |e| {
//         //     switch (e) {
//         //         error.Stop => {
//         //             log.info("stopping the server", .{});
//         //             return;
//         //         },
//         //     }
//         // };
//     }
// }

// fn handleConnection(self: *Self, conn: *Connection) error{Stop}!void {
//     defer self.request_bufs.reset(self.allocator);
//     var should_continue = true;

//     while (should_continue) {

//         // should_continue = try self.handleRequest(conn);
//     }
// }

// fn handleRequest(self: *Request, conn: *Connection) error{Stop}!bool {
//     var frame_buf: [response.frame_size]u8 = undefined;
//     var iovec_buf: [2]iovec_const = undefined;

//     const resp = self.handleRequestBeforeWrite(
//         conn,
//         &frame_buf,
//         &iovec_buf,
//     ) catch |err| switch (err) {
//         error.Stop => |e| return e,
//         error.Finished => return false,
//         error.ConnectionUnusable => {
//             log.info("connection: unusable", .{});
//             return false;
//         },
//         else => |respond_err| {
//             log.info("connection: {t}", .{respond_err});
//             const err_response = switch (respond_err) {
//                 error.SystemResources => response.internal,
//                 error.BadRequest => response.invalid,
//                 error.Timeout => response.timeout,
//             };
//             self.writeDrain(conn, err_response);
//             return false;
//         },
//     };

//     self.writevAll(conn, resp) catch |err| switch (err) {
//         error.ConnectionUnusable => {
//             log.info("connection: unusable", .{});
//             return false;
//         },
//         error.Timeout => {
//             log.info("connection: write timeout", .{});
//             return false;
//         },
//     };

//     return true;
// }

// const BeforeWriteError = error{
//     Timeout,
//     SystemResources,
//     Stop,
//     ConnectionUnusable,
//     BadRequest,
//     Finished,
// };

// fn handleRequestBeforeWrite(
//     self: *Worker,
//     conn: *Connection,
//     frame_buf: *[response.frame_size]u8,
//     iovec_buf: *[2]iovec_const,
// ) BeforeWriteError![]iovec_const {
//     const req = try self.readRequest(conn);

//     return self.handler(frame_buf, iovec_buf, req) catch |e| {
//         log.warn("request handler: {t}", .{e});
//         return error.SystemResources;
//     };
// }

// fn handler(
//     self: *Self,
//     frame_buf: *[response.frame_size]u8,
//     iovec_buf: *[2]iovec_const,
//     req: Request,
// ) error{OutOfMemory}![]iovec_const {
//     switch (req.op) {
//         .get => {
//             defer self.allocator.free(req.key);

//             if (self.map.get(req.key)) |v| {
//                 return response.valueV(iovec_buf, frame_buf, v);
//             } else {
//                 return response.iov(iovec_buf[0..1], response.not_found);
//             }
//         },
//         .del => {
//             defer self.allocator.free(req.key);

//             if (self.map.hash_map.fetchRemove(req.key)) |kv| {
//                 self.map.hash_map.allocator.free(kv.key);
//                 self.map.hash_map.allocator.free(kv.value);
//                 return response.iov(iovec_buf[0..1], response.ok);
//             } else {
//                 return response.iov(iovec_buf[0..1], response.not_found);
//             }
//         },
//         .set => {
//             if (self.map.putMove(req.key, req.value.?)) |_| {
//                 return response.iov(iovec_buf[0..1], response.ok);
//             } else |e| {
//                 self.allocator.free(req.key);
//                 self.allocator.free(req.value.?);
//                 return e;
//             }
//         },
//     }
// }

// const ReadRequestError = error{
//     ConnectionUnusable,
//     SystemResources,
//     BadRequest,
//     Timeout,
//     Stop,
//     Finished,
// };

// fn readRequest(
//     self: *Worker,
//     conn: *Connection,
// ) ReadRequestError!Request {
//     const idle_deadline = self.makeDeadline(self.idle_timeout);
//     var fds: [1]linux.pollfd = .{syscall.pollfd(conn.sock_fd, linux.POLL.IN)};

//     if (!self.request_bufs.done()) {
//         const n_read = self.readConnection(
//             conn,
//             &fds,
//             idle_deadline,
//             .stoppable,
//         ) catch |err| switch (err) {
//             error.Timeout => |e| {
//                 log.info("read request: idle connection timeout", .{});
//                 return e;
//             },
//             else => |e| return e,
//         };

//         if (n_read == 0) {
//             return error.Finished;
//         }

//         self.request_bufs.commit(self.allocator, n_read);
//     }

//     const read_deadline = self.makeDeadline(self.read_timeout);

//     while (!self.request_bufs.done()) {
//         const n_read = self.readConnection(
//             conn,
//             &fds,
//             read_deadline,
//             .non_stoppable,
//         ) catch |err| switch (err) {
//             error.Timeout => |e| {
//                 log.info("read request: read timeout", .{});
//                 return e;
//             },
//             else => |e| return e,
//         };

//         if (n_read == 0) {
//             log.debug("read request: unexpected end of file", .{});
//             return error.BadRequest;
//         }

//         self.request_bufs.commit(self.allocator, n_read);
//     }

//     var rb_diag: RequestBuffers.Diagnostics = undefined;
//     return self.request_bufs.claimRequest(self.allocator, &rb_diag) orelse {
//         const err = switch (rb_diag) {
//             .oom => blk: {
//                 log.warn("parse request: out of memory", .{});
//                 break :blk error.SystemResources;
//             },
//             .parse => |v| blk: {
//                 log.debug("parse request: {t}", .{v});
//                 break :blk error.BadRequest;
//             },
//         };
//         return err;
//     };
// }

// const ReadConnectionError = error{
//     ConnectionUnusable,
//     SystemResources,
//     Timeout,
//     Stop,
// };

// const Stoppable = enum {
//     stoppable,
//     non_stoppable,
// };

// fn readConnection(
//     self: *Worker,
//     conn: *Connection,
//     fds: *[1]linux.pollfd,
//     deadline: Clock.Timestamp,
//     stoppable: Stoppable,
// ) ReadConnectionError!usize {
//     return while (true) {
//         const iovs = self.request_bufs.writeRegion().?;
//         const read_result = conn.readv(iovs);

//         if (read_result) |n| break n else |err| switch (err) {
//             error.WouldBlock => {},
//             else => |e| return e,
//         }

//         while (true) {
//             if (stoppable == .stoppable and stop.load(.monotonic)) return error.Stop;
//             _ = syscall.poll(
//                 self.io,
//                 fds,
//                 deadline,
//             ) catch |err| switch (err) {
//                 error.Intr => continue,
//                 error.OutOfMemory, error.TooManyPollFds => |e| {
//                     log.warn("poll: {t}", .{e});
//                     return error.SystemResources;
//                 },
//                 error.Unexpected => return error.ConnectionUnusable,
//                 else => |e| return e,
//             };
//             break;
//         }
//     };
// }

// /// Shuts down the write side of the connection. Caller must close after calling this.
// fn writeDrain(self: *Self, conn: *Connection, buf: []const u8) void {
//     self.writeAll(conn, buf) catch return;
//     conn.shutdown();
//     self.drain(conn);
// }

// fn drain(self: *Self, conn: *Connection) void {
//     const deadline = self.makeDeadline(self.grace_period);
//     var pollfd = syscall.pollfd(conn.sock_fd, linux.POLL.IN);
//     var i: usize = 0;
//     while (i < self.drain_buf.len) {
//         _ = syscall.pollRetry(
//             self.io,
//             @as(*[1]linux.pollfd, &pollfd),
//             deadline,
//         ) catch |e| switch (e) {
//             error.Timeout, error.Unexpected => return,
//             error.TooManyPollFds => syscall.zerrnoBug("poll", e),
//             error.OutOfMemory => log_deprecated("OutOfMemory when draining request\n", .{}),
//         };

//         const n = conn.read(self.drain_buf[i..]) catch return;
//         if (n == 0) return;
//         i += n;
//     }
// }

// fn writevAll(
//     self: *Self,
//     conn: *Connection,
//     iovs: []iovec_const,
// ) WriteError!void {
//     const deadline = self.makeDeadline(self.write_timeout);
//     syscall.sendvAllPoll(conn.sock_fd, self.io, iovs, deadline) catch |err| switch (err) {
//         error.Timeout => |e| return e,
//         error.Unexpected => {
//             log.err("write response: unexpected error", .{});
//             return error.ConnectionUnusable;
//         },
//         else => |e| {
//             log.info("writev response: {t}", .{e});
//             return error.ConnectionUnusable;
//         },
//     };
// }

// fn writeAll(
//     self: *Self,
//     conn: *Connection,
//     buf: []const u8,
// ) WriteError!void {
//     const deadline = self.makeDeadline(self.write_timeout);
//     try self.writeAllPoll(conn, buf, deadline);
// }

// fn writeAllPoll(
//     self: *Self,
//     conn: *Connection,
//     buf: []const u8,
//     deadline: Clock.Timestamp,
// ) WriteError!void {
//     syscall.sendAllPoll(
//         conn.sock_fd,
//         buf,
//         deadline,
//         self.io,
//     ) catch |err| switch (err) {
//         error.Timeout => |e| return e,
//         error.Unexpected => {
//             log.err("write response: unexpected error", .{});
//             return error.ConnectionUnusable;
//         },
//         error.ConnectionReset, error.OutOfMemory => |e| {
//             log.warn("write response: {t}", .{e});
//             return error.ConnectionUnusable;
//         },
//         else => |e| syscall.zerrnoBug("send | poll", e),
//     };
// }

fn localAddr(self: Self, addr: *linux.sockaddr.in) Listener.AddrError!void {
    var len: u32 = @sizeOf(@TypeOf(addr));
    try self.listener.localAddr(@ptrCast(addr), &len);
}

fn formatAddr(localaddr: linux.sockaddr.in) [22:0]u8 {
    var addr_buf: [22:0]u8 = undefined;
    const bytes: *const [4]u8 = @ptrCast(&localaddr.addr);
    const printed = std.fmt.bufPrint(&addr_buf, "{}.{}.{}.{}:{}", .{
        bytes[0],
        bytes[1],
        bytes[2],
        bytes[3],
        @byteSwap(localaddr.port),
    }) catch unreachable;
    addr_buf[printed.len] = 0;
    return addr_buf;
}

// /// Determines the alloc size for a read buffer and a drain buffer, rounded up to cache line size.
// fn allocSize(req_read_buf: usize, req_drain_buf: usize) struct { size: usize, split: usize } {
//     const cache_line = std.atomic.cache_line;
//     const mask: usize = cache_line - 1;
//     const read_buf: usize = if (req_read_buf & mask > 0)
//         (req_read_buf & ~mask) + cache_line
//     else
//         req_read_buf & ~mask;
//     return .{ .size = read_buf + req_drain_buf, .split = read_buf };
// }

/// Expects a non-negative duration. Fails if duration is too long.
fn toTimeval(duration: Duration) ?linux.timeval {
    assert(duration.nanoseconds >= 0);
    const us: i64 = @intCast(@divTrunc(@rem(duration.nanoseconds, 1_000_000_000), 1000));
    const s = math.cast(isize, duration.toSeconds()) orelse return null;
    return .{ .sec = s, .usec = us };
}

fn makeDeadline(self: Self, duration: Duration) Clock.Timestamp {
    return Clock.Timestamp.fromNow(
        self.io,
        Io.Clock.Duration{ .raw = duration, .clock = .awake },
    );
}

fn closeWarn(fd: i32, comptime fd_name: []const u8) void {
    switch (linux.errno(linux.close(fd))) {
        .SUCCESS => {},
        else => |e| log.warn("closing " ++ fd_name ++ " {}: {t}", .{ fd, e }),
    }
}

test {
    testing.refAllDecls(@This());
    _ = Worker.TimerHeap;
}

// test "bind to a connection and read happy" {
//     var t: Tester = undefined;

//     try t.init(.{});

//     var response_buf: [5]u8 = undefined;
//     try t.write_request(
//         &[_]u8{ 0, 0, 0, 4, 0, 0, 0, 4, @intFromEnum(protocol.Op.get), 'h', 'o', 'l', 'a' },
//         &response_buf,
//     );

//     try testing.expectEqualSlices(
//         u8,
//         &[_]u8{ @intFromEnum(response.Code.NotFound), 0, 0, 0, 0 },
//         &response_buf,
//     );

//     try t.close();
// }

// test "slow writing client gets read timeout" {
//     var t: Tester = undefined;
//     try t.init(.{ .read_timeout = .fromMilliseconds(400) });
//     var w = t.client_writer();
//     const n_written = try w.interface.write(&[_]u8{0});
//     try testing.expectEqual(1, n_written);
//     try w.interface.flush();
//     var resp: [5]u8 = undefined;
//     var r = t.client_reader();
//     try r.interface.readSliceAll(&resp);
//     try testing.expectEqualSlices(
//         u8,
//         &[_]u8{ @intFromEnum(response.Code.Timeout), 0, 0, 0, 0 },
//         &resp,
//     );
//     try t.close();
// }

// test "slow reading client gets write timeout" {
//     var t: Tester = undefined;
//     try t.init(.{ .write_timeout = .fromMilliseconds(400) });
//     const value = try testing.allocator.alloc(u8, 15 * 1024 * 1024);
//     defer testing.allocator.free(value);
//     try t.server.map.put("ale", value);
//     var w = t.client_writer();
//     try w.interface.writeAll(
//         &[_]u8{ 0, 0, 0, 3, 0, 0, 0, 3, 0, 'a', 'l', 'e' },
//     );
//     try w.interface.flush();
//     var resp: [20]u8 = undefined;
//     var r = t.client_reader();
//     try r.interface.readSliceAll(&resp);
//     try testing.io.sleep(.fromMilliseconds(400), .awake);
//     try t.close();
// }

// test "large invalid request gets rst" {
//     var t: Tester = undefined;
//     try t.init(.{});
//     var w = t.client_writer();
//     const large = try testing.allocator.alloc(u8, 18 * 1024 * 1024);
//     defer testing.allocator.free(large);
//     @memset(large, 128);
//     try testing.expectError(error.WriteFailed, w.interface.writeAll(large));
//     try testing.expectEqual(error.SocketUnconnected, w.err.?);
//     try t.close();
// }

// test "a small invalid request closes gracefully" {
//     var t: Tester = undefined;
//     try t.init(.{ .max_drain = 2048 });
//     const small_invalid = try testing.allocator.alloc(u8, 2000);
//     defer testing.allocator.free(small_invalid);
//     var w = t.client_writer();
//     try w.interface.writeAll(small_invalid);
//     try w.interface.flush();
//     var buf: [5]u8 = undefined;
//     var r = t.client_reader();
//     try r.interface.readSliceAll(&buf);
//     var eofbuf: [1]u8 = undefined;
//     try testing.expectError(error.EndOfStream, r.interface.readSliceAll(&eofbuf));
//     try t.close();
// }

// test "many requests on the same connection" {
//     var t: Tester = undefined;
//     try t.init(.{});
//     var set = [_]u8{ 0, 0, 0, 6, 0, 0, 0, 3, 1, 1, 2, 3, 4, 5, 6 };
//     var get = [_]u8{ 0, 0, 0, 3, 0, 0, 0, 3, 0, 1, 2, 3 };
//     var del = [_]u8{ 0, 0, 0, 3, 0, 0, 0, 3, 2, 1, 2, 3 };

//     var w = t.client_writer();
//     var r = t.client_reader();

//     var resp1: [5]u8 = undefined;
//     try w.interface.writeAll(&set);
//     try w.interface.flush();
//     try r.interface.readSliceAll(&resp1);
//     try testing.expectEqualSlices(u8, response.ok, &resp1);

//     var resp2: [8]u8 = undefined;
//     try w.interface.writeAll(&get);
//     try w.interface.flush();
//     try r.interface.readSliceAll(&resp2);
//     try testing.expectEqualSlices(u8, &[_]u8{ 0, 0, 0, 0, 3, 4, 5, 6 }, &resp2);

//     var resp3: [5]u8 = undefined;
//     try w.interface.writeAll(&del);
//     try w.interface.flush();
//     try r.interface.readSliceAll(&resp3);
//     try testing.expectEqualSlices(u8, response.ok, &resp3);

//     var resp4: [5]u8 = undefined;
//     try w.interface.writeAll(&get);
//     try w.interface.flush();
//     try r.interface.readSliceAll(&resp4);
//     try testing.expectEqualSlices(u8, response.not_found, &resp4);

//     try t.close();
// }

// test "idle connection timeout" {
//     var t: Tester = undefined;
//     try t.init(.{ .idle_timeout = .fromMilliseconds(200), .grace_period = .fromMilliseconds(50) });
//     var w = t.client_writer();
//     var r = t.client_reader();
//     var buf: [5]u8 = undefined;

//     try w.interface.writeAll(&[_]u8{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 1 });
//     try w.interface.flush();
//     try r.interface.readSliceAll(&buf);
//     try testing.expectEqualSlices(u8, response.not_found, &buf);

//     try testing.io.sleep(.fromMilliseconds(180), .awake);

//     try w.interface.writeAll(&[_]u8{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 1 });
//     try w.interface.flush();
//     try r.interface.readSliceAll(&buf);
//     try testing.expectEqualSlices(u8, response.not_found, &buf);

//     try testing.io.sleep(.fromMilliseconds(300), .awake);

//     try w.interface.writeAll(&[_]u8{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 1 });
//     try w.interface.flush();
//     _ = try w.interface.write(&[_]u8{0});
//     try testing.expectError(error.WriteFailed, w.interface.flush());
//     try testing.expectEqual(error.SocketUnconnected, w.err.?);

//     try t.close();
// }

// test "data doesn't leak into next connection" {
//     var t: Tester = undefined;
//     try t.init(.{});

//     var w = t.client_writer();
//     var r = t.client_reader();

//     try w.interface.writeAll(
//         &[_]u8{ 0, 0, 0, 6, 0, 0, 0, 3, 1, 1, 2, 3, 4, 5, 6, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 },
//     );
//     try w.interface.flush();

//     var buf: [5]u8 = undefined;
//     try r.interface.readSliceAll(&buf);
//     try testing.expectEqualSlices(u8, response.ok, &buf);
//     const result = t.close_connection();
//     errdefer debug.print("\n{any}\n", .{result});

//     try t.new_connection();

//     w = t.client_writer();
//     r = t.client_reader();

//     try w.interface.writeAll(&[_]u8{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 1 });
//     try w.interface.flush();
//     try r.interface.readSliceAll(&buf);
//     try testing.expectEqualSlices(u8, response.not_found, &buf);

//     try t.close();
// }

const Tester = struct {
    server: Self,
    client: net.Stream,
    result: anyerror!void,
    thread_handle: ?Thread,
    io: Io,
    allocator: Allocator,
    client_w_buf: [512]u8,
    client_r_buf: [512]u8,

    fn init(self: *Tester, opts: ServerOpts) !void {
        self.io = testing.io;
        self.allocator = testing.allocator;

        try self.server.init(self.allocator, self.io, opts);
        try self.server.bind("127.0.0.1:0");

        self.thread_handle = try Thread.spawn(
            .{},
            server_thread,
            .{ &self.server, &self.result },
        );

        var addr: linux.sockaddr.in = undefined;
        try self.server.localAddr(&addr);
        const ip4 = net.IpAddress{ .ip4 = net.Ip4Address{
            .bytes = @bitCast(addr.addr),
            .port = @byteSwap(addr.port),
        } };
        self.client = try ip4.connect(self.io, .{
            .mode = .stream,
        });
    }

    fn join(self: *Tester) anyerror!void {
        if (self.thread_handle) |h| {
            self.thread_handle = null;
            h.join();
        }
        return self.result;
    }

    fn client_writer(self: *Tester) net.Stream.Writer {
        return self.client.writer(self.io, &self.client_w_buf);
    }

    fn client_reader(self: *Tester) net.Stream.Reader {
        return self.client.reader(self.io, &self.client_r_buf);
    }

    const WriteRequestError = error{
        ReadTimeout,
        WriteTimeout,
    } || Io.Reader.Error || Io.Writer.Error;

    fn write_request(self: *Tester, bytes: []const u8, response_buf: []u8) !void {
        const timeout = Duration.fromSeconds(1);

        var wbuf: [512]u8 = undefined;
        var w = self.client.writer(self.io, &wbuf);
        try try self.with_timeout(write_request_writeflush, .{ &w.interface, bytes }, timeout);

        var rbuf: [512]u8 = undefined;
        var r = self.client.reader(self.io, &rbuf);
        try try self.with_timeout(Io.Reader.readSliceAll, .{ &r.interface, response_buf }, timeout);
    }

    fn with_timeout(
        self: Tester,
        comptime func: anytype,
        args: std.meta.ArgsTuple(@TypeOf(func)),
        timeout: Duration,
    ) error{Timeout}!ReturnType(func) {
        const T: type = ReturnType(func);
        const Result = union(enum) {
            io: T,
            timeout: Io.Cancelable!void,
        };
        var results: [2]Result = undefined;
        var sel: Io.Select(Result) = .init(self.io, &results);
        defer sel.cancelDiscard();
        sel.concurrent(.io, func, args) catch @panic("");
        sel.concurrent(.timeout, Io.sleep, .{ sel.io, timeout, .awake }) catch @panic("");
        return switch (sel.await() catch @panic("")) {
            .io => |res| res,
            .timeout => error.Timeout,
        };
    }

    fn ReturnType(comptime func: anytype) type {
        return @typeInfo(@TypeOf(func)).@"fn".return_type.?;
    }

    fn write_request_writeflush(w: *Io.Writer, bytes: []const u8) Io.Writer.Error!void {
        try w.writeAll(bytes);
        try w.flush();
    }

    /// Closes the connection without closing the server.
    fn close_connection(self: *Tester) anyerror!void {
        self.client.close(self.io);
        const r = self.join();
        return r;
    }

    /// Opens a new connection.
    fn new_connection(self: *Tester) !void {
        self.thread_handle = try Thread.spawn(
            .{},
            server_thread,
            .{ &self.server, &self.result },
        );

        var addr: linux.sockaddr.in = undefined;
        try self.server.localAddr(&addr);
        const ip4 = net.IpAddress{ .ip4 = net.Ip4Address{
            .bytes = @bitCast(addr.addr),
            .port = @byteSwap(addr.port),
        } };
        self.client = try ip4.connect(self.io, .{
            .mode = .stream,
        });
    }

    /// Close the connection, the client, the server, and return the result of the connection.
    fn close(self: *Tester) anyerror!void {
        self.client.close(self.io);
        const r = self.join();
        self.server.close();
        return r;
    }

    fn server_thread(server: *Self, result: *anyerror!void) void {
        result.* = server.listenAndServeOne();
    }
};
