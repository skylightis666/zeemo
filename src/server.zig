//! io_uring HTTP/1.1 server core. Forks one worker per allowed CPU, each
//! running an independent io_uring loop with multishot accept; per-
//! connection state is allocated dynamically through `std.heap.page_allocator`
//! and indexed by fd. Pipelined responses batch into an inline 4 KiB write
//! buffer; oversize responses (set via `Response.useBigBuf` or detected by
//! path prefix) borrow a 16 KiB slot from a per-worker pool.
//!
//! This module is purely transport + dispatch. Routing and request/response
//! semantics live in `router.zig`, `request.zig`, `response.zig`.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const IoUring = linux.IoUring;

const http = @import("http.zig");
const router_mod = @import("router.zig");
const Router = router_mod.Router;
const Request = @import("request.zig").Request;
const Response = @import("response.zig").Response;
const middleware = @import("middleware.zig");
const tls_mod = @import("tls.zig");

pub const Config = struct {
    port: u16 = 8080,
    /// Highest fd we accept. Indexes a `[MAX_FD]?*Slot` lookup table;
    /// Linux assigns lowest-free fds so this stays sparse under steady load.
    max_fd: u32 = 4096,
    /// Sizing for the per-worker pool of 16 KiB response buffers used by
    /// handlers whose path triggers the big-buffer code path (default:
    /// "/json/" prefix).
    big_pool_size: u32 = 128,
    /// Per-worker io_uring submission queue depth.
    ring_entries: u16 = 4096,
    listen_backlog: u32 = 1024,
    /// If non-null, restrict workers to this CPU count (defaults to the
    /// container's CPU affinity mask).
    worker_count: ?u32 = null,
    /// Per-connection HTTP request-line + headers buffer. Sized to fit the
    /// largest pipelined burst the server expects (defaults work for the
    /// HttpArena 16-deep `pipelined` batch with headroom).
    parser_header_buf: u32 = 2048,
    /// Per-connection body buffer. Increase for upload-style endpoints
    /// (e.g. 20 MiB for HttpArena's `upload` profile).
    parser_body_buf: u32 = 512,
    /// Inline write buffer per connection. Pipelined small-response
    /// batches concatenate here. JSON responses (oversize) use big_buf.
    write_inline_bytes: u32 = 4 * 1024,
    /// "Use the big buffer when path starts with this prefix" hook. The
    /// engine entry uses "/json/"; users can change or set to empty to
    /// disable.
    big_buf_path_prefix: []const u8 = "/json/",
    /// When set, the server also opens a TLS listener on `tls.port`. The
    /// same router serves both — handlers are unaware of the transport.
    /// See `zeemo.tls.Config` for cert/key/ALPN.
    tls: ?tls_mod.Config = null,
};

const BIG_BUF_SIZE = 16 * 1024;
const MAX_FD: usize = 4096;
const BIG_POOL_SIZE: u32 = 128;

const Op = enum(u8) { accept = 1, recv = 2, send = 3, close = 4, accept_tls = 5 };

inline fn ud(op: Op, fd: linux.fd_t) u64 {
    return (@as(u64, @intFromEnum(op)) << 32) | @as(u64, @as(u32, @bitCast(fd)));
}
inline fn udOp(u: u64) Op {
    return @enumFromInt(@as(u8, @intCast(u >> 32)));
}
inline fn udFd(u: u64) linux.fd_t {
    return @as(linux.fd_t, @bitCast(@as(u32, @truncate(u))));
}

const Slot = struct {
    fd: linux.fd_t,
    parser: http.Parser,
    write_inline: []u8,
    big_idx: ?u32 = null,
    send_ptr: [*]const u8 = undefined,
    send_len: u32 = 0,
    send_off: u32 = 0,
    close_after_send: bool = false,
    /// Non-null for TLS-accepted connections. Holds the SSL* + memBIOs +
    /// ciphertext landing/staging buffers. The recv buffer for TLS slots
    /// is `tls.cipher_in`; for plain slots it's `parser.recv_slot()`.
    tls: ?*tls_mod.Conn = null,
};

/// Per-worker globals. Held in BSS so children inherit zero-init via COW.
var slot_table: [MAX_FD]?*Slot = .{null} ** MAX_FD;
var big_pool: [BIG_POOL_SIZE][BIG_BUF_SIZE]u8 = undefined;
var big_used: [BIG_POOL_SIZE]bool = undefined;
const slot_allocator = std.heap.page_allocator;

/// SIGTERM / SIGINT writes `true` here; each worker checks once per CQE
/// batch and exits its loop. Used by the drain path in `workerMain`.
var should_stop: bool = false;

fn signalStop(_: linux.SIG) callconv(.c) void {
    @atomicStore(bool, &should_stop, true, .seq_cst);
}

fn bigAcquire() ?u32 {
    var i: u32 = 0;
    while (i < BIG_POOL_SIZE) : (i += 1) {
        if (!big_used[i]) {
            big_used[i] = true;
            return i;
        }
    }
    return null;
}
fn bigRelease(idx: u32) void {
    big_used[idx] = false;
}
fn bigSlice(idx: u32) []u8 {
    return &big_pool[idx];
}

fn getSlot(fd: linux.fd_t) ?*Slot {
    const u: usize = @intCast(fd);
    if (u >= MAX_FD) return null;
    return slot_table[u];
}

fn allocSlotFor(server: *const Server, fd: linux.fd_t) ?*Slot {
    const u: usize = @intCast(fd);
    if (u >= MAX_FD) return null;
    const cfg = &server.config;
    const slot = slot_allocator.create(Slot) catch return null;
    const header_buf = slot_allocator.alloc(u8, cfg.parser_header_buf) catch {
        slot_allocator.destroy(slot);
        return null;
    };
    const body_buf = slot_allocator.alloc(u8, cfg.parser_body_buf) catch {
        slot_allocator.free(header_buf);
        slot_allocator.destroy(slot);
        return null;
    };
    const write_buf = slot_allocator.alloc(u8, cfg.write_inline_bytes) catch {
        slot_allocator.free(body_buf);
        slot_allocator.free(header_buf);
        slot_allocator.destroy(slot);
        return null;
    };
    slot.* = .{
        .fd = fd,
        .parser = .{ .buf = header_buf, .body = body_buf },
        .write_inline = write_buf,
    };
    slot_table[u] = slot;
    return slot;
}

/// Attach a TLS connection to an existing slot. Called from the TLS-accept
/// path right after allocSlotFor. Returns false on allocation failure, in
/// which case the caller must free the slot and close the fd.
fn attachTlsConn(slot: *Slot, ctx: *tls_mod.Context) bool {
    const conn = tls_mod.Conn.init(slot_allocator, ctx) catch return false;
    slot.tls = conn;
    return true;
}

fn freeSlotFor(fd: linux.fd_t) void {
    const u: usize = @intCast(fd);
    if (u >= MAX_FD) return;
    if (slot_table[u]) |slot| {
        if (slot.big_idx) |b| bigRelease(b);
        if (slot.tls) |conn| conn.deinit(slot_allocator);
        slot_allocator.free(slot.parser.buf);
        slot_allocator.free(slot.parser.body);
        slot_allocator.free(slot.write_inline);
        slot_allocator.destroy(slot);
        slot_table[u] = null;
    }
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    config: Config,
    router: Router,
    middlewares: std.ArrayList(middleware.MiddlewareFn) = .empty,
    /// Catches errors propagated up from middlewares or the route handler
    /// and renders a response. Defaults to a 500 problem+json.
    error_handler: middleware.ErrorHandlerFn = middleware.defaultErrorHandler,
    /// Threshold above which inline batching flushes before the next
    /// pipelined response. Leaves room for one more small response.
    inline_flush_at: u32,

    pub fn init(allocator: std.mem.Allocator, config: Config) Server {
        return .{
            .allocator = allocator,
            .config = config,
            .router = Router.init(allocator),
            .inline_flush_at = if (config.write_inline_bytes > 256)
                config.write_inline_bytes - 256
            else
                config.write_inline_bytes / 2,
        };
    }

    pub fn deinit(self: *Server) void {
        self.middlewares.deinit(self.allocator);
        self.router.deinit();
    }

    /// Register a middleware. Middlewares run in registration order around
    /// the route handler; see `middleware.zig` for the contract.
    pub fn use(self: *Server, mw: middleware.MiddlewareFn) !void {
        try self.middlewares.append(self.allocator, mw);
    }

    /// Override the server-level error handler. Receives any error a
    /// middleware or handler propagates up — the chain stops there and the
    /// error handler's response is what the client sees.
    pub fn onError(self: *Server, handler: middleware.ErrorHandlerFn) void {
        self.error_handler = handler;
    }

    pub fn get(self: *Server, pattern: []const u8, handler: router_mod.HandlerFn) !void {
        try self.router.get(pattern, handler);
    }

    pub fn post(self: *Server, pattern: []const u8, handler: router_mod.HandlerFn) !void {
        try self.router.post(pattern, handler);
    }

    pub fn put(self: *Server, pattern: []const u8, handler: router_mod.HandlerFn) !void {
        try self.router.put(pattern, handler);
    }

    pub fn delete_(self: *Server, pattern: []const u8, handler: router_mod.HandlerFn) !void {
        try self.router.delete_(pattern, handler);
    }

    pub fn patch(self: *Server, pattern: []const u8, handler: router_mod.HandlerFn) !void {
        try self.router.patch(pattern, handler);
    }

    pub fn staticMount(self: *Server, url_prefix: []const u8, fs_root: []const u8, handler: router_mod.HandlerFn) !void {
        try self.router.staticMount(url_prefix, fs_root, handler);
    }

    /// Fork one worker per allowed CPU, run io_uring loops. Returns when
    /// SIGTERM or SIGINT triggers a graceful shutdown.
    pub fn run(self: *Server) !void {
        if (builtin.os.tag != .linux) @panic("zeemo only runs on Linux");

        // SIGPIPE: ignore — `send()` will surface peer-close as -EPIPE on
        // its CQE instead of killing the process.
        var sa_ign: linux.Sigaction = .{
            .handler = .{ .handler = linux.SIG.IGN },
            .mask = std.mem.zeroes(linux.sigset_t),
            .flags = 0,
        };
        _ = linux.sigaction(linux.SIG.PIPE, &sa_ign, null);

        // SIGTERM / SIGINT: signal workers to drain and exit. The handler
        // only flips an atomic; the actual shutdown happens in the worker
        // loop's CQE pass between batches.
        var sa_stop: linux.Sigaction = .{
            .handler = .{ .handler = signalStop },
            .mask = std.mem.zeroes(linux.sigset_t),
            .flags = 0,
        };
        _ = linux.sigaction(linux.SIG.TERM, &sa_stop, null);
        _ = linux.sigaction(linux.SIG.INT, &sa_stop, null);

        var cpu_set: linux.cpu_set_t = undefined;
        if (linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), &cpu_set) != 0)
            return error.SchedGetAffinityFailed;
        var cpu_list: [256]u32 = undefined;
        const n_workers = if (self.config.worker_count) |n|
            @min(n, collectCpus(&cpu_set, &cpu_list))
        else
            collectCpus(&cpu_set, &cpu_list);
        if (n_workers == 0) return error.NoAllowedCpus;
        std.log.info("zeemo: spawning {d} worker(s)", .{n_workers});

        var i: u32 = 1;
        while (i < n_workers) : (i += 1) {
            const r = linux.fork();
            switch (linux.errno(r)) {
                .SUCCESS => {
                    if (r == 0) {
                        // If the parent dies (Docker SIGKILL, crash, etc), the
                        // kernel sends SIGTERM to this child so it exits its
                        // io_uring loop via the same drain path as a normal
                        // signal — no zombie workers.
                        _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.TERM), 0, 0, 0);
                        pinToCpu(cpu_list[i]);
                        self.workerMain(i) catch |err| {
                            std.log.err("zeemo worker {d}: {t}", .{ i, err });
                            std.process.exit(1);
                        };
                        std.process.exit(0);
                    }
                },
                else => return error.ForkFailed,
            }
        }
        pinToCpu(cpu_list[0]);
        try self.workerMain(0);
    }

    fn workerMain(self: *const Server, worker_id: u32) !void {
        const listen_fd = try makeListener(self.config.port, self.config.listen_backlog);
        defer _ = linux.close(listen_fd);
        std.log.info("zeemo: worker {d} listening on :{d}", .{ worker_id, self.config.port });

        // Optional TLS listener + per-worker SSL_CTX. The context is created
        // post-fork so each worker has its own session cache and counters
        // (no cross-worker contention). `tls_ctx` lives in the worker
        // stack frame because the OpenSSL ALPN callback retains a pointer
        // into it for the lifetime of the SSL_CTX.
        var tls_listen_fd: linux.fd_t = -1;
        var tls_ctx_storage: tls_mod.Context = undefined;
        var tls_have_ctx = false;
        if (self.config.tls) |tls_cfg| {
            tls_listen_fd = try makeListener(tls_cfg.port, self.config.listen_backlog);
            try tls_mod.Context.init(&tls_ctx_storage, tls_cfg);
            tls_have_ctx = true;
            std.log.info("zeemo: worker {d} TLS listening on :{d} (ALPN={s})", .{ worker_id, tls_cfg.port, tls_cfg.alpn });
        }
        defer {
            if (tls_listen_fd >= 0) _ = linux.close(tls_listen_fd);
            if (tls_have_ctx) tls_ctx_storage.deinit();
        }

        var ring = try IoUring.init(self.config.ring_entries, 0);
        defer ring.deinit();

        _ = try ring.accept_multishot(ud(.accept, 0), listen_fd, null, null, 0);
        if (tls_listen_fd >= 0) {
            _ = try ring.accept_multishot(ud(.accept_tls, 0), tls_listen_fd, null, null, 0);
        }

        const tls_ctx_ptr: ?*tls_mod.Context = if (tls_have_ctx) &tls_ctx_storage else null;

        var cqes: [256]linux.io_uring_cqe = undefined;
        while (!@atomicLoad(bool, &should_stop, .seq_cst)) {
            _ = ring.submit_and_wait(1) catch |err| switch (err) {
                error.SignalInterrupt => continue,
                else => return err,
            };
            const n = try ring.copy_cqes(&cqes, 0);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                self.handleCqe(&ring, listen_fd, tls_listen_fd, tls_ctx_ptr, &cqes[k]) catch |err| {
                    std.log.warn("zeemo cqe: {t}", .{err});
                };
            }
        }
        std.log.info("zeemo: worker {d} draining for shutdown", .{worker_id});
        // Close the listener(s) so the kernel rejects new SYNs while we drain
        // in-flight connections.
        _ = linux.close(listen_fd);
        if (tls_listen_fd >= 0) _ = linux.close(tls_listen_fd);
        try drainPending(self, &ring, listen_fd, tls_listen_fd, tls_ctx_ptr, &cqes);
    }

    /// Run a bounded drain pass after the shutdown flag flips. We process
    /// queued CQEs (so any pending `send` / `close` ops complete cleanly)
    /// and then close every open connection. Sized to bound total drain
    /// time — for a benchmark workload this is well under a second.
    fn drainPending(
        self: *const Server,
        ring: *IoUring,
        listen_fd: linux.fd_t,
        tls_listen_fd: linux.fd_t,
        tls_ctx: ?*tls_mod.Context,
        cqes: []linux.io_uring_cqe,
    ) !void {
        // Close every still-open connection.
        var i: usize = 0;
        while (i < MAX_FD) : (i += 1) {
            if (slot_table[i]) |slot| {
                _ = ring.close(ud(.close, slot.fd), slot.fd) catch break;
            }
        }
        // Cap drain at 64 batches of submit-then-poll so a stuck peer
        // doesn't keep us alive forever.
        var iter: u32 = 0;
        while (iter < 64) : (iter += 1) {
            _ = ring.submit() catch break;
            const n = ring.copy_cqes(cqes, 0) catch break;
            if (n == 0) break;
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                self.handleCqe(ring, listen_fd, tls_listen_fd, tls_ctx, &cqes[k]) catch {};
            }
        }
    }

    fn handleCqe(
        self: *const Server,
        ring: *IoUring,
        listen_fd: linux.fd_t,
        tls_listen_fd: linux.fd_t,
        tls_ctx: ?*tls_mod.Context,
        cqe: *linux.io_uring_cqe,
    ) !void {
        switch (udOp(cqe.user_data)) {
            .accept => try self.handleAccept(ring, listen_fd, cqe, null),
            .accept_tls => try self.handleAccept(ring, tls_listen_fd, cqe, tls_ctx),
            .recv => try self.handleRecv(ring, cqe),
            .send => try self.handleSend(ring, cqe),
            .close => freeSlotFor(udFd(cqe.user_data)),
        }
    }

    fn handleAccept(
        self: *const Server,
        ring: *IoUring,
        listen_fd: linux.fd_t,
        cqe: *linux.io_uring_cqe,
        tls_ctx: ?*tls_mod.Context,
    ) !void {
        const more = (cqe.flags & linux.IORING_CQE_F_MORE) != 0;
        const accept_op: Op = if (tls_ctx != null) .accept_tls else .accept;
        if (cqe.res < 0) {
            if (!more) _ = try ring.accept_multishot(ud(accept_op, 0), listen_fd, null, null, 0);
            return;
        }
        const fd: linux.fd_t = @intCast(cqe.res);
        const slot = allocSlotFor(self, fd) orelse {
            _ = linux.close(fd);
            if (!more) _ = try ring.accept_multishot(ud(accept_op, 0), listen_fd, null, null, 0);
            return;
        };
        if (tls_ctx) |ctx| {
            if (!attachTlsConn(slot, ctx)) {
                _ = linux.close(fd);
                freeSlotFor(fd);
                if (!more) _ = try ring.accept_multishot(ud(accept_op, 0), listen_fd, null, null, 0);
                return;
            }
        }
        // Post the first recv on the correct buffer (cipher_in for TLS,
        // parser.recv_slot for plain).
        const buf: []u8 = if (slot.tls) |conn| conn.cipher_in else slot.parser.recv_slot();
        _ = try ring.recv(ud(.recv, fd), fd, .{ .buffer = buf }, 0);
        if (!more) _ = try ring.accept_multishot(ud(accept_op, 0), listen_fd, null, null, 0);
    }

    fn handleRecv(self: *const Server, ring: *IoUring, cqe: *linux.io_uring_cqe) !void {
        const fd = udFd(cqe.user_data);
        const slot = getSlot(fd) orelse return;
        if (cqe.res <= 0) {
            _ = try ring.close(ud(.close, fd), fd);
            return;
        }
        const n: u32 = @intCast(cqe.res);
        if (slot.tls) |_| {
            try self.tlsDrive(ring, slot, n);
        } else {
            try self.drainAndSend(ring, slot, n);
        }
    }

    fn handleSend(self: *const Server, ring: *IoUring, cqe: *linux.io_uring_cqe) !void {
        const fd = udFd(cqe.user_data);
        const slot = getSlot(fd) orelse return;
        if (cqe.res <= 0) {
            _ = try ring.close(ud(.close, fd), fd);
            return;
        }
        const n: u32 = @intCast(cqe.res);
        slot.send_off += n;
        if (slot.send_off < slot.send_len) {
            const tail = slot.send_ptr[slot.send_off..slot.send_len];
            _ = try ring.send(ud(.send, fd), fd, tail, linux.MSG.NOSIGNAL);
            return;
        }
        // Send fully drained.
        if (slot.tls) |conn| conn.resetCipherOut();
        if (slot.close_after_send) {
            _ = try ring.close(ud(.close, fd), fd);
            return;
        }
        if (slot.tls) |_| {
            // Re-enter the TLS driver with no new ciphertext; if the parser
            // already has buffered pipelined plaintext we'll dispatch it,
            // otherwise the driver posts a fresh recv.
            try self.tlsDrive(ring, slot, 0);
        } else {
            try self.drainAndSend(ring, slot, 0);
        }
    }

    /// TLS request/response pump. Called from handleRecv (with new cipher
    /// bytes) and handleSend (with 0 to drain any buffered plaintext).
    ///
    /// Phases:
    ///   1. BIO_write the newly arrived ciphertext into rbio (if any).
    ///   2. If handshake not done: SSL_do_handshake. Drain wbio → ring.send
    ///      any handshake bytes; await more ciphertext if WANT_READ.
    ///   3. Decrypt loop: SSL_read into parser.recv_slot, feed parser,
    ///      dispatch handlers. Inline-batch responses in write_inline
    ///      exactly like the plain path, then SSL_write the batch and
    ///      drain wbio → cipher_out → ring.send.
    fn tlsDrive(self: *const Server, ring: *IoUring, slot: *Slot, new_cipher_n: u32) !void {
        const conn = slot.tls.?;
        if (new_cipher_n > 0) {
            try conn.feedCipher(conn.cipher_in[0..new_cipher_n]);
        }
        if (!conn.handshake_done) {
            switch (try conn.runHandshake()) {
                .done => {},
                .want_read => {
                    try flushTlsSend(ring, slot, conn, false);
                    if (conn.cipher_out_len == 0) try postTlsRecv(ring, slot, conn);
                    return;
                },
            }
        }
        // Handshake done — feed plaintext through the parser. We mirror the
        // plain drainAndSend control flow: inline-batch small responses,
        // big-buf JSON, close-after for Connection: close.
        var inline_pos: u32 = 0;
        var close_after = false;
        while (true) {
            // Pull as many plaintext bytes as the parser can accept into
            // its recv_slot, then call feed once. We do *one* SSL_read per
            // outer iteration; if feed says need_more we'll loop and read
            // again — that keeps the existing parser semantics intact.
            const slot_buf = slot.parser.recv_slot();
            var fed: u32 = 0;
            if (slot_buf.len > 0) {
                const dec = try conn.decrypt(slot_buf);
                switch (dec.state) {
                    .ok => fed = dec.n,
                    .want_read => {
                        // No more plaintext available. Flush any inline
                        // batch first, then either send pending cipher or
                        // post a fresh recv.
                        if (inline_pos > 0) {
                            try submitInlineTls(ring, slot, conn, inline_pos, close_after);
                            return;
                        }
                        try flushTlsSend(ring, slot, conn, close_after);
                        if (conn.cipher_out_len == 0) try postTlsRecv(ring, slot, conn);
                        return;
                    },
                    .closed => {
                        _ = try ring.close(ud(.close, slot.fd), slot.fd);
                        return;
                    },
                }
            }
            switch (slot.parser.feed(fed)) {
                .protocol_error => {
                    if (inline_pos > 0) {
                        submitInlineTls(ring, slot, conn, inline_pos, true) catch {};
                    } else _ = try ring.close(ud(.close, slot.fd), slot.fd);
                    return;
                },
                .need_more => {
                    // Parser wants more plaintext; loop and do another
                    // SSL_read. If the SSL buffer is also drained we'll
                    // hit want_read and exit.
                    if (fed == 0) {
                        if (inline_pos > 0) {
                            try submitInlineTls(ring, slot, conn, inline_pos, close_after);
                            return;
                        }
                        try flushTlsSend(ring, slot, conn, close_after);
                        if (conn.cipher_out_len == 0) try postTlsRecv(ring, slot, conn);
                        return;
                    }
                },
                .ready => |parsed| {
                    const needs_big = self.config.big_buf_path_prefix.len > 0 and
                        std.mem.startsWith(u8, parsed.path, self.config.big_buf_path_prefix);
                    if (needs_big) {
                        if (inline_pos > 0) {
                            try submitInlineTls(ring, slot, conn, inline_pos, false);
                            return;
                        }
                        if (slot.big_idx == null) {
                            slot.big_idx = bigAcquire() orelse {
                                _ = try ring.close(ud(.close, slot.fd), slot.fd);
                                return;
                            };
                        }
                        const big = bigSlice(slot.big_idx.?);
                        const out_bytes = try dispatchHandler(self, parsed, big);
                        slot.parser.reset(slot.parser.consumed());
                        try submitBigTls(ring, slot, conn, @intCast(out_bytes.len), parsed.close);
                        return;
                    }
                    const out = slot.write_inline[inline_pos..];
                    const out_bytes = try dispatchHandler(self, parsed, out);
                    if (!ptrInsideSlice(out_bytes.ptr, slot.write_inline)) {
                        // sendPreBaked path — encrypt the external bytes
                        // straight into cipher_out and send.
                        if (inline_pos > 0) {
                            try submitInlineTls(ring, slot, conn, inline_pos, false);
                            return;
                        }
                        slot.parser.reset(slot.parser.consumed());
                        try submitExternalTls(ring, slot, conn, out_bytes, parsed.close);
                        return;
                    }
                    inline_pos += @intCast(out_bytes.len);
                    slot.parser.reset(slot.parser.consumed());
                    if (parsed.close) {
                        close_after = true;
                        try submitInlineTls(ring, slot, conn, inline_pos, true);
                        return;
                    }
                    if (inline_pos > self.inline_flush_at) {
                        try submitInlineTls(ring, slot, conn, inline_pos, false);
                        return;
                    }
                },
            }
        }
    }

    fn drainAndSend(self: *const Server, ring: *IoUring, slot: *Slot, initial_n: u32) !void {
        var inline_pos: u32 = 0;
        var feed_n = initial_n;
        while (true) {
            switch (slot.parser.feed(feed_n)) {
                .protocol_error => {
                    if (inline_pos > 0) {
                        submitInline(ring, slot, inline_pos, true) catch {};
                    } else _ = try ring.close(ud(.close, slot.fd), slot.fd);
                    return;
                },
                .need_more => {
                    if (inline_pos > 0) {
                        try submitInline(ring, slot, inline_pos, false);
                        return;
                    }
                    const buf = slot.parser.recv_slot();
                    if (buf.len == 0) {
                        _ = try ring.close(ud(.close, slot.fd), slot.fd);
                        return;
                    }
                    _ = try ring.recv(ud(.recv, slot.fd), slot.fd, .{ .buffer = buf }, 0);
                    return;
                },
                .ready => |parsed| {
                    feed_n = 0;
                    const needs_big = self.config.big_buf_path_prefix.len > 0 and
                        std.mem.startsWith(u8, parsed.path, self.config.big_buf_path_prefix);
                    if (needs_big) {
                        if (inline_pos > 0) {
                            // Defer big-buf dispatch: flush inline batch first;
                            // parser is left pointing at this request because
                            // we have not yet reset.
                            try submitInline(ring, slot, inline_pos, false);
                            return;
                        }
                        if (slot.big_idx == null) {
                            slot.big_idx = bigAcquire() orelse {
                                _ = try ring.close(ud(.close, slot.fd), slot.fd);
                                return;
                            };
                        }
                        const big = bigSlice(slot.big_idx.?);
                        const out_bytes = try dispatchHandler(self, parsed, big);
                        slot.parser.reset(slot.parser.consumed());
                        try submitBig(ring, slot, @intCast(out_bytes.len), parsed.close);
                        return;
                    }
                    const out = slot.write_inline[inline_pos..];
                    const out_bytes = try dispatchHandler(self, parsed, out);
                    if (!ptrInsideSlice(out_bytes.ptr, slot.write_inline)) {
                        // Handler called Response.sendPreBaked — bytes live
                        // outside the inline buffer (mmap'd / arena). Flush
                        // queued inline first (don't reset parser yet; the
                        // pre-baked request re-yields on the next drain
                        // pass), or if inline is empty, ship the external
                        // bytes directly.
                        if (inline_pos > 0) {
                            try submitInline(ring, slot, inline_pos, false);
                            return;
                        }
                        slot.parser.reset(slot.parser.consumed());
                        try submitExternal(ring, slot, out_bytes, parsed.close);
                        return;
                    }
                    inline_pos += @intCast(out_bytes.len);
                    slot.parser.reset(slot.parser.consumed());
                    if (parsed.close) {
                        try submitInline(ring, slot, inline_pos, true);
                        return;
                    }
                    if (inline_pos > self.inline_flush_at) {
                        try submitInline(ring, slot, inline_pos, false);
                        return;
                    }
                },
            }
        }
    }

    /// Run the user handler matching `parsed`, returning the finalized HTTP
    /// response bytes written into `out`. On router miss falls through to a
    /// canned 404.
    fn dispatchHandler(self: *const Server, parsed: http.Request, out: []u8) ![]const u8 {
        const match = self.router.match(parsed.method, parsed.path) orelse {
            return notFound(out, parsed.close);
        };
        const req = Request{
            .method = parsed.method,
            .path = parsed.path,
            .raw_query = parsed.query,
            .body = parsed.body,
            .close = parsed.close,
            .accepts_br = parsed.accepts_br,
            .accepts_gzip = parsed.accepts_gzip,
            .raw_headers = parsed.raw_headers,
            .params = match.params,
        };
        var res = Response.init(out, parsed.close);
        var chain: middleware.Chain = .{
            .middlewares = self.middlewares.items,
            .handler = match.handler,
        };
        chain.next(&req, &res) catch |err| {
            // Discard any partial body the failing handler wrote: start a
            // fresh response in the same buffer and let the error handler
            // render from scratch. If the error handler itself errors, fall
            // through to the canned 500.
            var err_res = Response.init(out, parsed.close);
            self.error_handler(&req, &err_res, err) catch {
                return internalError(out, parsed.close);
            };
            return err_res.finalize();
        };
        return res.finalize();
    }
};

fn submitInline(ring: *IoUring, slot: *Slot, len: u32, close_after: bool) !void {
    slot.send_ptr = slot.write_inline.ptr;
    slot.send_len = len;
    slot.send_off = 0;
    slot.close_after_send = close_after;
    _ = try ring.send(ud(.send, slot.fd), slot.fd, slot.write_inline[0..len], linux.MSG.NOSIGNAL);
}

fn submitBig(ring: *IoUring, slot: *Slot, len: u32, close_after: bool) !void {
    const buf = bigSlice(slot.big_idx.?);
    slot.send_ptr = buf.ptr;
    slot.send_len = len;
    slot.send_off = 0;
    slot.close_after_send = close_after;
    _ = try ring.send(ud(.send, slot.fd), slot.fd, buf[0..len], linux.MSG.NOSIGNAL);
}

fn submitExternal(ring: *IoUring, slot: *Slot, bytes: []const u8, close_after: bool) !void {
    slot.send_ptr = bytes.ptr;
    slot.send_len = @intCast(bytes.len);
    slot.send_off = 0;
    slot.close_after_send = close_after;
    _ = try ring.send(ud(.send, slot.fd), slot.fd, bytes, linux.MSG.NOSIGNAL);
}

/// Post a fresh recv into the slot's TLS ciphertext-in buffer.
fn postTlsRecv(ring: *IoUring, slot: *Slot, conn: *tls_mod.Conn) !void {
    _ = try ring.recv(ud(.recv, slot.fd), slot.fd, .{ .buffer = conn.cipher_in }, 0);
}

/// Drain any pending ciphertext from wbio into cipher_out and submit it.
/// Used during handshake (no plaintext to encrypt — just network-level
/// TLS messages) and as the post-batch sender when no plaintext is queued.
/// No-ops if wbio is empty and cipher_out is empty.
fn flushTlsSend(ring: *IoUring, slot: *Slot, conn: *tls_mod.Conn, close_after: bool) !void {
    _ = try conn.drainCipher();
    if (conn.cipher_out_len == 0) return;
    slot.send_ptr = conn.cipher_out.ptr;
    slot.send_len = conn.cipher_out_len;
    slot.send_off = 0;
    slot.close_after_send = close_after;
    _ = try ring.send(ud(.send, slot.fd), slot.fd, conn.cipher_out[0..conn.cipher_out_len], linux.MSG.NOSIGNAL);
}

/// Encrypt the inline plaintext batch and ship it. The plaintext lives in
/// `slot.write_inline[0..len]`; SSL_write produces ciphertext into wbio
/// which we drain into cipher_out and hand to io_uring send.
fn submitInlineTls(ring: *IoUring, slot: *Slot, conn: *tls_mod.Conn, len: u32, close_after: bool) !void {
    if (len > 0) _ = try conn.encrypt(slot.write_inline[0..len]);
    try flushTlsSend(ring, slot, conn, close_after);
}

fn submitBigTls(ring: *IoUring, slot: *Slot, conn: *tls_mod.Conn, len: u32, close_after: bool) !void {
    const buf = bigSlice(slot.big_idx.?);
    if (len > 0) _ = try conn.encrypt(buf[0..len]);
    try flushTlsSend(ring, slot, conn, close_after);
}

fn submitExternalTls(ring: *IoUring, slot: *Slot, conn: *tls_mod.Conn, bytes: []const u8, close_after: bool) !void {
    if (bytes.len > 0) _ = try conn.encrypt(bytes);
    try flushTlsSend(ring, slot, conn, close_after);
}

fn ptrInsideSlice(ptr: [*]const u8, slice: []const u8) bool {
    const start = @intFromPtr(slice.ptr);
    const ptr_addr = @intFromPtr(ptr);
    return ptr_addr >= start and ptr_addr < start + slice.len;
}

fn notFound(out: []u8, close: bool) []const u8 {
    var res = Response.init(out, close);
    res.status(404);
    res.text("Not Found") catch return out[0..0];
    return res.finalize();
}

fn internalError(out: []u8, close: bool) []const u8 {
    var res = Response.init(out, close);
    res.status(500);
    res.text("Internal Server Error") catch return out[0..0];
    return res.finalize();
}

fn collectCpus(set: *const linux.cpu_set_t, list: []u32) u32 {
    var n: u32 = 0;
    for (set, 0..) |word, word_idx| {
        var w = word;
        while (w != 0) : (w &= w - 1) {
            const cpu: u32 = @intCast(word_idx * @bitSizeOf(usize) + @ctz(w));
            if (n >= list.len) return n;
            list[n] = cpu;
            n += 1;
        }
    }
    return n;
}

fn pinToCpu(cpu: u32) void {
    var set: linux.cpu_set_t = std.mem.zeroes(linux.cpu_set_t);
    const wi = cpu / @bitSizeOf(usize);
    const bi: u6 = @intCast(cpu % @bitSizeOf(usize));
    set[wi] |= @as(usize, 1) << bi;
    linux.sched_setaffinity(0, &set) catch {};
}

fn makeListener(port: u16, backlog: u32) !linux.fd_t {
    const fd = try syscallResult(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0));
    errdefer _ = linux.close(@intCast(fd));
    const one: c_int = 1;
    const one_bytes = std.mem.asBytes(&one);
    try std.posix.setsockopt(@intCast(fd), linux.SOL.SOCKET, linux.SO.REUSEADDR, one_bytes);
    try std.posix.setsockopt(@intCast(fd), linux.SOL.SOCKET, linux.SO.REUSEPORT, one_bytes);
    try std.posix.setsockopt(@intCast(fd), linux.IPPROTO.TCP, linux.TCP.NODELAY, one_bytes);
    var addr: linux.sockaddr.in = .{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, port),
        .addr = 0,
        .zero = [_]u8{0} ** 8,
    };
    try syscallVoid(linux.bind(@intCast(fd), @ptrCast(&addr), @sizeOf(@TypeOf(addr))));
    try syscallVoid(linux.listen(@intCast(fd), backlog));
    return @intCast(fd);
}

fn syscallResult(r: usize) !usize {
    return switch (linux.errno(r)) {
        .SUCCESS => r,
        else => |e| switch (e) {
            .ACCES => error.AccessDenied,
            .ADDRINUSE => error.AddressInUse,
            .ADDRNOTAVAIL => error.AddressNotAvailable,
            .INVAL => error.InvalidArgument,
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOBUFS => error.SystemResources,
            else => error.UnexpectedSyscallError,
        },
    };
}

fn syscallVoid(r: usize) !void {
    _ = try syscallResult(r);
}

// ─── Tests ─────────────────────────────────────────────────────────────
//
// Exercise the request → middleware → handler → response pipeline without
// the io_uring transport — dispatchHandler is pure logic over a parsed
// http.Request and an out buffer.

const testing = std.testing;

fn TH_text(_: *const Request, res: *Response) !void {
    try res.text("hi");
}
fn TH_throws(_: *const Request, _: *Response) !void {
    return error.TestBoom;
}
fn TH_mwTag(req: *const Request, res: *Response, ch: *middleware.Chain) !void {
    try ch.next(req, res);
    // append a marker so we can assert middleware ran after the handler
    try res.text(" [mw]");
}
fn TH_customError(_: *const Request, res: *Response, err: anyerror) !void {
    var buf: [64]u8 = undefined;
    const detail = std.fmt.bufPrint(&buf, "{t}", .{err}) catch "?";
    try res.problemJson(422, "handler failed", detail);
}

fn makeParsed(method: http.Method, path: []const u8) http.Request {
    return .{
        .method = method,
        .path = path,
        .query = "",
        .body = "",
        .close = false,
        .accepts_br = false,
        .accepts_gzip = false,
    };
}

test "dispatchHandler returns the route handler's response" {
    var server = Server.init(testing.allocator, .{});
    defer server.deinit();
    try server.get("/hello", TH_text);

    var out: [1024]u8 = undefined;
    const bytes = try server.dispatchHandler(makeParsed(.GET, "/hello"), &out);
    try testing.expect(std.mem.indexOf(u8, bytes, "HTTP/1.1 200") != null);
    try testing.expect(std.mem.endsWith(u8, bytes, "\r\n\r\nhi"));
}

test "dispatchHandler returns 404 for unmatched route" {
    var server = Server.init(testing.allocator, .{});
    defer server.deinit();
    try server.get("/known", TH_text);

    var out: [1024]u8 = undefined;
    const bytes = try server.dispatchHandler(makeParsed(.GET, "/missing"), &out);
    try testing.expect(std.mem.indexOf(u8, bytes, "HTTP/1.1 404") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "Not Found") != null);
}

test "dispatchHandler runs middleware then handler in order" {
    var server = Server.init(testing.allocator, .{});
    defer server.deinit();
    try server.use(TH_mwTag);
    try server.get("/hello", TH_text);

    var out: [1024]u8 = undefined;
    const bytes = try server.dispatchHandler(makeParsed(.GET, "/hello"), &out);
    // body should be "hi [mw]" — handler ran first writing "hi", then
    // middleware's post-`chain.next` block appended " [mw]"
    try testing.expect(std.mem.endsWith(u8, bytes, "\r\n\r\nhi [mw]"));
}

test "dispatchHandler routes errors through onError" {
    var server = Server.init(testing.allocator, .{});
    defer server.deinit();
    server.onError(TH_customError);
    try server.get("/boom", TH_throws);

    var out: [1024]u8 = undefined;
    const bytes = try server.dispatchHandler(makeParsed(.GET, "/boom"), &out);
    try testing.expect(std.mem.indexOf(u8, bytes, "HTTP/1.1 422") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "application/problem+json") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"detail\":\"TestBoom\"") != null);
}

test "dispatchHandler honors PUT and DELETE routes" {
    var server = Server.init(testing.allocator, .{});
    defer server.deinit();
    try server.put("/r/:id", TH_text);
    try server.delete_("/r/:id", TH_text);

    var out: [1024]u8 = undefined;
    var bytes = try server.dispatchHandler(makeParsed(.PUT, "/r/42"), &out);
    try testing.expect(std.mem.indexOf(u8, bytes, "HTTP/1.1 200") != null);
    bytes = try server.dispatchHandler(makeParsed(.DELETE, "/r/42"), &out);
    try testing.expect(std.mem.indexOf(u8, bytes, "HTTP/1.1 200") != null);
}
