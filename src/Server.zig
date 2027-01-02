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

const fd_overhead = 100;

const Worker = struct {
    allocator: Allocator align(std.atomic.cache_line),
    io: Io,

    server: *const Self,

    epoll_fd: i32,

    timer_buf: []Timer,
    timer_mappings: [2][]u32,

    connections: []Connection,

    /// A stack of slots. When the worker accepts a new fd, it takes a slot from the stack and pairs
    /// the new fd to the slot. When the connection is finished, the slot is put back into the stack
    /// and the fd is unpaired from the slot.
    ///
    /// The slots are initialized with ints in reverse order, so the stack can be used from the
    /// bottom.
    ///
    /// The last numbers of the slot range are reserved for special fds. This is needed to discern
    /// among regular connections and other signaling mechanisms.
    free_slots: ArrayList(u32),
    listener: Listener,
    timers: TimerHeap,

    /// Buffer of max events processed on epoll loop.
    events: [512]linux.epoll_event,

    stop_efd: i32,
    signal_fd: i32,

    const slots = struct {
        /// These are reserved for control fds at the end of the int range.
        const n_reserved = 64;

        const reserved = struct {
            const stop_efd = std.math.maxInt(u32);
            const signal_fd = std.math.maxInt(u32) - 1;
            const listener = std.math.maxInt(u32) - 2;
        };

        fn initFreeStack(stack: *ArrayList(u32), allocator: Allocator, length: usize) !void {
            const buf = try allocator.alloc(u32, length);
            for (0..buf.len) |i| {
                buf[i] = @intCast(buf.len - 1 - i);
            }
            stack.* = .fromOwnedSlice(buf);
        }

        fn stackPop(stack: *ArrayList(u32)) error{OutOfSlots}!u32 {
            return stack.pop() orelse error.OutOfSlots;
        }
    };

    const TimerHeap = struct {
        data: ArrayList(Timer),
        slot_heap_map: []u32,
        heap_slot_map: []u32,

        const tombstone = math.maxInt(u32);

        fn init(buf: []Timer, map_buf: *const [2][]u32) TimerHeap {
            assert(buf.len == map_buf[0].len);
            assert(buf.len == map_buf[1].len);

            @memset(map_buf[1], tombstone);

            return .{
                .data = .initBuffer(buf),
                .slot_heap_map = map_buf[0],
                .heap_slot_map = map_buf[1],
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

            const heap_idx = self.data.items.len - 1;

            self.slot_heap_map[timer.slot] = @intCast(heap_idx);
            self.heap_slot_map[heap_idx] = timer.slot;
            self.siftUp(@intCast(heap_idx));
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

            self.slot_heap_map[self.data.items.ptr[self.data.items.len].slot] = tombstone;

            return self.data.items.ptr[self.data.items.len];
        }

        fn remove(self: *TimerHeap, slot: u32) void {
            const idx = self.slot_heap_map[slot];

            if (idx == tombstone) {
                return;
            }

            if (self.data.items.len == 1 or idx == 0) {
                _ = self.popMin();
                return;
            }

            self.swap(idx, self.data.items.len - 1);
            self.data.items.len -= 1;

            self.siftUp(idx);
            self.siftDown(idx);

            self.slot_heap_map[slot] = tombstone;
        }

        fn siftUp(self: *TimerHeap, idx: u32) void {
            if (idx == 0) {
                return;
            }

            const parent = (idx - 1) >> 1;
            const s = self.data.items;

            if (idx == 0 or s[parent].timestamp.nanoseconds <= s[idx].timestamp.nanoseconds) {
                return;
            }

            self.swap(parent, idx);
            self.siftUp(parent);
        }

        fn siftDown(self: *TimerHeap, idx: u32) void {
            const s = self.data.items;
            const child_1 = idx * 2 + 1;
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
                &self.slot_heap_map[self.heap_slot_map[a]],
                &self.slot_heap_map[self.heap_slot_map[b]],
            );
            std.mem.swap(u32, &self.heap_slot_map[a], &self.heap_slot_map[b]);
        }

        test "add and popmin until empty" {
            const n: usize = 10;
            var buf: [n]Timer = undefined;
            var map1: [n]u32 = undefined;
            var map2: [n]u32 = undefined;
            var h: TimerHeap = .init(&buf, &.{ &map1, &map2 });

            var timestamps: [n]u32 = std.simd.iota(u32, n);

            var r = std.Random.Xoroshiro128.init(@intCast(testing.random_seed));
            std.Random.shuffle(r.random(), u32, &timestamps);

            for (0..10) |i| {
                h.add(.{
                    .slot = @intCast(i),
                    .timestamp = Io.Timestamp.fromNanoseconds(@intCast(timestamps[i])),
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
                    .slot = @intCast(i),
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
    };

    const Timer = struct {
        timestamp: Io.Timestamp,
        slot: u32,
    };

    fn init(
        self: *Worker,
        allocator: Allocator,
        io: Io,
        server: *const Self,
        stop_efd: i32,
        signal_fd: i32,
        n_slots: usize,
    ) (error{OutOfMemory} || Listener.InitError)!void {
        self.allocator = allocator;
        self.io = io;

        self.server = server;

        try self.listener.init(.{ .block = .NonBlocking, .reuse_port = true });
        errdefer self.listener.close();

        self.connections = try allocator.alloc(Connection, n_slots);
        errdefer allocator.free(self.connections);

        try slots.initFreeStack(&self.free_slots, allocator, n_slots);
        errdefer self.free_slots.deinit(allocator);

        self.timer_mappings[0] = try allocator.alloc(u32, n_slots);
        errdefer allocator.free(self.timer_mappings[0]);

        self.timer_mappings[1] = try allocator.alloc(u32, n_slots);
        errdefer allocator.free(self.timer_mappings[1]);

        self.timer_buf = try allocator.alloc(Timer, n_slots);
        errdefer allocator.free(self.timer_buf);

        self.timers = .init(self.timer_buf, &self.timer_mappings);

        self.stop_efd = stop_efd;
        self.signal_fd = signal_fd;
        self.epoll_fd = -1;
    }

    fn deinit(self: *Worker) void {
        self.allocator.free(self.connections);
        self.free_slots.deinit(self.allocator);
        self.allocator.free(self.timer_mappings[0]);
        self.allocator.free(self.timer_mappings[1]);
        self.allocator.free(self.timer_buf);
        self.listener.close();
    }

    fn bind(self: *Worker, addr: *const linux.sockaddr.in) !void {
        try self.listener.bind(addr);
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
        defer closeWarn(self.epoll_fd, "epoll fd");

        // Set initial epoll state.
        try epollCtl(
            self.epoll_fd,
            self.listener.sock_fd,
            slots.reserved.listener,
            linux.EPOLL.IN,
            linux.EPOLL.CTL_ADD,
        );
        try epollCtl(
            self.epoll_fd,
            self.stop_efd,
            slots.reserved.stop_efd,
            linux.EPOLL.IN,
            linux.EPOLL.CTL_ADD,
        );
        try epollCtl(
            self.epoll_fd,
            self.signal_fd,
            slots.reserved.signal_fd,
            linux.EPOLL.IN,
            linux.EPOLL.CTL_ADD,
        );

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
                    .stop => {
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

            const conn = &self.connections[last.slot];

            conn.timeoutEvent();
            self.removeConnection(last.slot);
        }
    }

    fn processEvents(self: *Worker, n_events: usize) !enum { stop, @"continue" } {
        assert(n_events <= self.events.len);

        for (self.events[0..n_events]) |*ev| {
            const slot = ev.data.u32;

            switch (slot) {
                slots.reserved.signal_fd, slots.reserved.stop_efd => {
                    return .stop;
                },
                slots.reserved.listener => {
                    self.accept() catch |err| switch (err) {
                        error.WouldBlock => log.info("accept would block after poll in", .{}),
                        error.OutOfSlots => log.warn("connection limit reached for worker", .{}),
                        else => |e| log.err("accept connection: {t}", .{e}),
                    };
                },
                else => {
                    const result = self.handleConnEvent(ev.*, slot) catch |err| switch (err) {
                        error.ReadError => @panic("unimplemented"),
                        error.ConnectionUnusable => @panic("unimplemented"),
                    };

                    switch (result) {
                        .@"continue" => {},
                        .closed => self.removeConnection(slot),
                    }
                },
            }
        }

        return .@"continue";
    }

    fn handleConnEvent(
        self: *Worker,
        event: linux.epoll_event,
        slot: u32,
    ) error{ ReadError, ConnectionUnusable }!enum { @"continue", closed } {
        const conn: *Connection = &self.connections[slot];

        transition: switch (conn.state) {
            .idle => {
                if (event.events & linux.EPOLL.IN == 0) {
                    return .@"continue";
                }

                const result = try conn.readEvent(self.allocator);
                self.timers.remove(slot);
                switch (result) {
                    .done => {
                        self.timers.add(.{
                            .slot = slot,
                            .timestamp = .addDuration(
                                .now(self.io, .awake),
                                self.server.write_timeout,
                            ),
                        });
                        conn.state = .writing;
                        continue :transition conn.state;
                    },
                    .would_block => {
                        self.timers.add(.{
                            .slot = slot,
                            .timestamp = .addDuration(
                                .now(self.io, .awake),
                                self.server.read_timeout,
                            ),
                        });
                        return .@"continue";
                    },
                    .closed => {
                        conn.state = .closed;
                        continue :transition conn.state;
                    },
                }
            },
            .reading => {
                if (event.events & linux.EPOLL.IN == 0) {
                    return .@"continue";
                }

                const result = try conn.readEvent(self.allocator);
                switch (result) {
                    .done => {
                        self.timers.remove(slot);
                        self.timers.add(.{
                            .slot = slot,
                            .timestamp = .addDuration(
                                .now(self.io, .awake),
                                self.server.write_timeout,
                            ),
                        });
                        conn.state = .writing;
                        continue :transition conn.state;
                    },
                    .would_block => return .@"continue",
                    .closed => unreachable,
                }
            },
            .writing => {
                if (event.events & linux.EPOLL.OUT == 0) {
                    return .@"continue";
                }

                const result = try conn.writeEvent();
                switch (result) {
                    .done => {
                        self.timers.remove(slot);
                        self.timers.add(.{
                            .slot = slot,
                            .timestamp = .addDuration(
                                .now(self.io, .awake),
                                self.server.idle_timeout,
                            ),
                        });
                        conn.state = .idle;
                        continue :transition conn.state;
                    },
                    .would_block => return .@"continue",
                    .closed => unreachable,
                }
            },
            .closed => return .closed,
        }
    }

    const AcceptError = error{
        OutOfSlots,
    } || Listener.AcceptError;

    fn accept(self: *Worker) AcceptError!void {
        const free_slot = try slots.stackPop(&self.free_slots);
        errdefer self.free_slots.appendAssumeCapacity(free_slot);

        const new_conn_fd = try self.listener.accept();
        self.connections[free_slot].init(new_conn_fd);
        self.timers.add(.{
            .slot = free_slot,
            .timestamp = .addDuration(.now(self.io, .awake), self.server.idle_timeout),
        });
        errdefer self.timers.remove(free_slot);
        try epollCtl(self.epoll_fd, new_conn_fd, free_slot, linux.EPOLL.IN, linux.EPOLL.CTL_ADD);
    }

    fn epollCtl(epoll_fd: i32, fd: i32, slot: u32, events: u32, op: u32) error{SystemResources}!void {
        var event: linux.epoll_event = .{
            .events = events,
            .data = .{ .u32 = slot },
        };
        switch (linux.errno(linux.epoll_ctl(epoll_fd, op, fd, &event))) {
            .SUCCESS => {},
            .NOMEM, .NOSPC => |err| {
                log.err("epoll_ctl: op={} err={t}", .{ op, err });
                return error.SystemResources;
            },
            else => |err| syscall.errnoBug("epoll_ctl_add: {t}", err),
        }
    }

    fn removeConnection(self: *Worker, slot: u32) void {
        self.timers.remove(slot);
        self.free_slots.appendAssumeCapacity(slot);
        self.connections[slot].close(self.allocator);
    }
};

const Listener = struct {
    sock_fd: i32 = -1,
    backlog: u32 = 511,

    const Options = struct {
        block: syscall.SockBlock,
        reuse_port: bool,
    };

    const InitError = error{
        PermissionDenied,
        TooManyOpenFiles,
        OutOfMemory,
    };

    fn init(self: *Listener, opts: Options) Listener.InitError!void {
        const socket_rc = syscall.socket(opts.block);
        switch (linux.errno(socket_rc)) {
            .SUCCESS => self.sock_fd = @intCast(socket_rc),
            .ACCES => return error.PermissionDenied,
            .MFILE, .NFILE => return error.TooManyOpenFiles,
            .NOBUFS, .NOMEM => return error.OutOfMemory,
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
    }

    const BindError = error{
        AddressInUse,
        InvalidAddress,
        OutOfMemory,
    };

    fn bind(self: *Listener, addr: *const linux.sockaddr.in) BindError!void {
        const bind_rc = linux.bind(
            self.sock_fd,
            @ptrCast(addr),
            @sizeOf(@TypeOf(addr.*)),
        );
        switch (linux.errno(bind_rc)) {
            .SUCCESS => {},
            .ACCES, .ADDRNOTAVAIL, .FAULT => return BindError.InvalidAddress,
            .ADDRINUSE => return BindError.AddressInUse,
            .NOMEM => return BindError.OutOfMemory,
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
        OutOfMemory,
        InvalidAddress,
    };

    fn localAddr(self: Listener) AddrError!Addr {
        var laddr: linux.sockaddr.storage = undefined;
        var len: u32 = @sizeOf(@TypeOf(laddr));
        const rc = linux.getsockname(self.sock_fd, @ptrCast(&laddr), &len);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .FAULT, .INVAL => return AddrError.InvalidAddress,
            .NOBUFS => return AddrError.OutOfMemory,
            else => |e| syscall.errnoBug("getsockname", e),
        }

        const addr: Addr = switch (laddr.family) {
            linux.AF.INET => .{ .ipv4 = @as(*linux.sockaddr.in, @ptrCast(&laddr)).* },
            linux.AF.INET6 => .{ .ipv6 = @as(*linux.sockaddr.in6, @ptrCast(&laddr)).* },
            else => unreachable,
        };

        return addr;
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

    const ConnEventResult = enum {
        done,
        closed,
        would_block,
    };

    fn readEvent(self: *Connection, allocator: Allocator) error{ ReadError, ConnectionUnusable }!ConnEventResult {
        var first_read = true;

        while (!self.request_buffers.done()) {
            const iovs = self.request_buffers.writeRegion();
            const n_read = self.readv(iovs) catch |err| switch (err) {
                error.WouldBlock => return .would_block,
                else => |e| return e,
            };

            if (n_read == 0 and first_read and self.state == .idle) {
                return .closed;
            }
            if (n_read == 0) {
                log.err("read connection: fd=\"{}\" err=\"unexpected eof\"", .{self.sock_fd});
                return error.ReadError;
            }

            self.request_buffers.commit(allocator, n_read);

            first_read = false;
        }

        return .done;
    }

    fn writeEvent(self: *Connection) !ConnEventResult {
        _ = self;
        @panic("unimplemented");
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

    test "parse errors" {
        var rb: RequestBuffers = undefined;
        var tail_buf: [64]u8 = undefined;
        rb.init(&tail_buf);

        try testing.expect(!rb.done());

        const region = rb.writeRegion();
        const n = testWriteIovs(region, &[_]u8{0} ** 10);
        rb.commit(testing.allocator, n);

        try testing.expect(rb.done());
        var diag: Diagnostics = undefined;
        try testing.expectEqual(null, rb.claimRequest(testing.allocator, &diag));
        try testing.expectEqual(request.InvalidFrame.malformed, diag.parse);

        rb.reset(testing.allocator);
        const region2 = rb.writeRegion();
        const n2 = testWriteIovs(region2, "\x00\x00\x00\x00\x00\x00\x00\x01\x00");
        rb.commit(testing.allocator, n2);
        try testing.expect(rb.done());
    }

    test "batched request is retained" {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var rb: RequestBuffers = undefined;
        var tail_buf: [64]u8 = undefined;
        rb.init(&tail_buf);

        try testing.expect(!rb.done());

        const msg = try request.encodeAlloc(.get, "hello", "", arena.allocator());
        const msg2 = try request.encodeAlloc(.get, "hola", "", arena.allocator());
        const merged = try std.mem.concat(arena.allocator(), u8, &.{ msg, msg2 });

        const region = rb.writeRegion();
        const n = testWriteIovs(region, merged);
        rb.commit(testing.allocator, n);

        try testing.expect(rb.done());
        const req = rb.claimRequest(testing.allocator, null).?;
        defer testing.allocator.free(req.key);
        try testing.expectEqualSlices(u8, "hello", req.key);

        try testing.expect(rb.done());
        const req2 = rb.claimRequest(testing.allocator, null).?;
        defer testing.allocator.free(req2.key);
        try testing.expectEqualSlices(u8, "hola", req2.key);

        try testing.expect(!rb.done());
    }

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
    /// Set to default or null to use as many workers as cores.
    n_workers: ?usize = null,

    /// Set to null or default to handle as close as posible to fd soft limit. The max number
    /// allowed is worker_connections * n_workers + Server.fd_overhead <= max fd soft limit.
    worker_connections: ?usize = null,
    read_timeout: Duration = .fromSeconds(6),
    write_timeout: Duration = .fromSeconds(6),
    idle_timeout: Duration = .fromSeconds(10),
    grace_period: Duration = .fromSeconds(2),
    read_buf_size: usize = 1024 * 4,
    max_drain: usize = 1024 * 4,
};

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

const InitError = error{
    SystemResources,
    SystemConfig,
    ServerConfig,
    Unexpected,
};

pub fn init(self: *Self, allocator: Allocator, io: Io, opts: ServerOpts) InitError!void {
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

    const n_workers: usize = opts.n_workers orelse blk: {
        var cpuset: linux.cpu_set_t = undefined;
        const gaf_rc = linux.sched_getaffinity(0, @sizeOf(@TypeOf(cpuset)), &cpuset);
        switch (linux.errno(gaf_rc)) {
            .SUCCESS => {},
            .PERM => {
                log.err("server init: permission denied to get thread affinity for n_workers", .{});
                return error.SystemConfig;
            },
            else => |e| syscall.errnoBug("sched_getaffinity", e),
        }
        break :blk @intCast(linux.CPU_COUNT(cpuset));
    };

    if (n_workers == 0) {
        log.err("server init: worker count must be > 0", .{});
        return error.ServerConfig;
    }

    const workers = allocator.alloc(Worker, n_workers) catch |err| {
        log.err("alloc: {t}", .{err});
        return error.SystemResources;
    };
    errdefer allocator.free(workers);

    const threads = allocator.alloc(Thread, n_workers) catch |err| {
        log.err("alloc: {t}", .{err});
        return error.SystemResources;
    };
    errdefer allocator.free(threads);

    const fd_soft_limit = blk: {
        var rlimit: linux.rlimit = undefined;
        switch (linux.errno(linux.getrlimit(.NOFILE, &rlimit))) {
            .SUCCESS => {},
            else => |e| syscall.errnoBug("getrlimit", e),
        }
        break :blk rlimit.cur;
    };

    const worker_connections: usize = opts.worker_connections orelse blk: {
        break :blk (fd_soft_limit - fd_overhead) / n_workers;
    };

    if (worker_connections == 0) {
        log.warn("server init: worker connections must be > 0", .{});
        return error.ServerConfig;
    }

    if (worker_connections * n_workers + fd_overhead > fd_soft_limit) {
        log.warn(
            "server init: worker connections * workers + overhead go over the fd soft limit",
            .{},
        );
        return error.SystemConfig;
    }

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
        w.init(
            allocator,
            self.io,
            self,
            efd,
            signal_fd,
            worker_connections,
        ) catch |err| {
            log.err("worker init: {t}", .{err});
            for (0..i) |k| {
                self.workers[k].deinit();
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
    for (self.workers) |*w| {
        w.deinit();
    }
    self.allocator.free(self.workers);
    self.allocator.free(self.worker_threads);
}

const Addr = union(enum) {
    ipv4: linux.sockaddr.in,
    ipv6: linux.sockaddr.in6,
};

pub fn localAddr(self: *Self) !?Addr {
    if (self.workers.len == 0) {
        return null;
    }

    const addr = try self.workers[0].listener.localAddr();
    const port = switch (addr) {
        .ipv4 => |v| v.port,
        .ipv6 => |v| v.port,
    };
    if (port == 0) {
        return null;
    }

    return addr;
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
    if (self.workers.len == 0) {
        return;
    }

    const addrin: linux.sockaddr.in = syscall.parseAddr(addr) orelse
        return Listener.BindError.InvalidAddress;

    try self.workers[0].bind(@ptrCast(&addrin));

    const local_addr = try self.workers[0].listener.localAddr();

    for (self.workers[1..]) |*w| {
        try w.bind(@ptrCast(&local_addr.ipv4));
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

pub fn stop(self: *Self) void {
    publishClosed(self.close_efd);
}

fn publishClosed(close_fd: i32) void {
    const one: u64 = 1;
    switch (linux.errno(linux.write(close_fd, @ptrCast(&one), @sizeOf(u64)))) {
        .SUCCESS => {},
        else => |err| syscall.errnoBug("write", err),
    }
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

test "server starts and binds" {
    const allocator = testing.allocator;
    const io = testing.io;

    var s: Self = undefined;
    try s.init(allocator, io, .{ .n_workers = 2 });
    defer s.close();

    try s.bind("127.0.0.1:0");
}

test "server starts and closes without bind" {
    const allocator = testing.allocator;
    const io = testing.io;

    var s: Self = undefined;
    try s.init(allocator, io, .{ .n_workers = 3 });
    s.close();
}

test "binding to port 0 reuses same port for all workers" {
    var s: Self = undefined;
    try tests.initServer(&s, 2);
    defer s.close();

    try s.bind("127.0.0.1:0");

    const first_addr = (try s.workers[0].listener.localAddr()).ipv4;

    for (s.workers[1..]) |*w| {
        const other_addr = (try w.listener.localAddr()).ipv4;
        try testing.expectEqualDeep(first_addr, other_addr);
    }
}

test "serve and stop" {
    const io = testing.io;

    var s: Self = undefined;
    try tests.initServer(&s, 2);
    defer s.close();

    try s.bind("127.0.0.1:0");

    var state: tests.ServeState = .{};
    var t = try Thread.spawn(.{}, tests.serveFunc, .{ &s, &state });

    try io.sleep(.fromMilliseconds(100), .awake);

    s.stop();

    const result: error{Canceled}!void = try tests.withTimeout(
        io,
        Io.Event.wait,
        .{ &state.done_event, io },
        .fromMilliseconds(100),
    ) catch debug.panic("timeout while stopping server", .{});

    result catch debug.panic("sleep canceled while stopping server", .{});

    t.join();
}

test "serve connect and stop" {
    const io = testing.io;
    var state: tests.ServeState = .{};
    var s: Self = undefined;

    try tests.initServer(&s, 1);
    defer s.close();

    try s.bind("127.0.0.1:0");

    const ip: net.IpAddress = blk: {
        var local_addr = try s.localAddr() orelse return error.TestUnexpectedResult;

        break :blk switch (local_addr) {
            .ipv6 => return error.TestUnexpectedResult,
            .ipv4 => |*in| net.IpAddress{ .ip4 = .{
                .bytes = @bitCast(in.addr),
                .port = std.mem.toNative(u16, in.port, .big),
            } },
        };
    };

    const t = try tests.spawnServe(io, &s, &state);
    errdefer tests.serveJoin(io, &s, &state, t);

    var stream = try ip.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    tests.serveJoin(io, &s, &state, t);
}

test "max connections do not go over soft fd limit" {
    const io = testing.io;
    const allocator = testing.allocator;
    var s: Self = undefined;

    var fd_limit: linux.rlimit = undefined;
    {
        const limit_rc = linux.getrlimit(.NOFILE, &fd_limit);
        switch (linux.errno(limit_rc)) {
            .SUCCESS => {},
            else => |e| syscall.errnoBug("getrlimit", e),
        }
    }

    try testing.expectError(
        error.SystemConfig,
        s.init(allocator, io, .{
            .worker_connections = fd_limit.cur - Self.fd_overhead + 1,
            .n_workers = 1,
        }),
    );

    {
        const n_workers = 2;
        const max_worker_connections = (fd_limit.cur - Self.fd_overhead) / n_workers;

        try testing.expectError(
            error.SystemConfig,
            s.init(allocator, io, .{
                .worker_connections = max_worker_connections + 1,
                .n_workers = n_workers,
            }),
        );
    }
}

test "server for k concurrent connections handles k+1 non-concurrent connections" {
    const io = testing.io;
    const allocator = testing.allocator;
    var s: Self = undefined;
    const n_worker_connections = 3;

    try s.init(allocator, io, .{ .n_workers = 1, .worker_connections = n_worker_connections });
    defer s.close();

    try s.bind("127.0.0.1:0");

    var serveState: tests.ServeState = .{};
    const t = try tests.spawnServe(io, &s, &serveState);
    defer tests.serveJoin(io, &s, &serveState, t);

    const addr = try s.localAddr() orelse return error.TestUnexpectedResult;

    const ip = net.IpAddress{ .ip4 = .{
        .bytes = @bitCast(addr.ipv4.addr),
        .port = std.mem.toNative(u16, addr.ipv4.port, .big),
    } };

    var r_buf: [256]u8 = undefined;
    for (0..n_worker_connections + 1) |_| {
        const stream = try ip.connect(io, .{ .mode = .stream });
        defer stream.close(io);

        try stream.shutdown(io, .send);
        var r = stream.reader(io, &r_buf);
        _ = try r.interface.discardRemaining();
    }
}

const tests = struct {
    const ServeState = struct {
        done_event: Io.Event = .unset,
        result: anyerror!void = undefined,
    };

    fn spawnServe(io: Io, s: *Self, state: *ServeState) !Thread {
        const t = try Thread.spawn(.{}, tests.serveFunc, .{ s, state });
        errdefer {
            s.stop();
            t.join();
        }

        try io.sleep(.fromMilliseconds(100), .awake);

        return t;
    }

    fn serveJoin(io: Io, s: *Self, state: *ServeState, t: Thread) void {
        s.stop();

        const result: error{Canceled}!void = tests.withTimeout(
            io,
            Io.Event.wait,
            .{ &state.done_event, io },
            .fromMilliseconds(100),
        ) catch debug.panic("timeout while stopping server", .{});

        result catch debug.panic("sleep canceled while stopping server", .{});

        t.join();
    }

    fn serveFunc(s: *Self, state: *ServeState) void {
        state.result = s.serve();
        state.done_event.set(testing.io);
    }

    fn initServer(s: *Self, n_workers: usize) !void {
        const allocator = testing.allocator;
        const io = testing.io;

        try s.init(allocator, io, .{ .n_workers = n_workers });
    }

    fn TimeoutFuncReturn(comptime func: anytype) type {
        return @typeInfo(@TypeOf(func)).@"fn".return_type.?;
    }

    fn withTimeout(
        io: Io,
        comptime func: anytype,
        args: std.meta.ArgsTuple(@TypeOf(func)),
        timeout: Duration,
    ) error{Timeout}!TimeoutFuncReturn(func) {
        const T: type = TimeoutFuncReturn(func);
        const Result = union(enum) {
            io: T,
            timeout: Io.Cancelable!void,
        };
        var results: [2]Result = undefined;
        var sel: Io.Select(Result) = .init(io, &results);
        defer sel.cancelDiscard();
        sel.concurrent(.io, func, args) catch @panic("");
        sel.concurrent(.timeout, Io.sleep, .{ sel.io, timeout, .awake }) catch @panic("");
        return switch (sel.await() catch @panic("")) {
            .io => |res| res,
            .timeout => error.Timeout,
        };
    }
};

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
