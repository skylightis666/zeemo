//! TLS support for the zeemo io_uring server, built on OpenSSL via
//! memory BIOs. Plaintext goes in/out of `SSL_read` / `SSL_write`;
//! ciphertext flows through two `BIO_s_mem()` buffers (rbio for
//! inbound, wbio for outbound) that the io_uring loop drains and
//! fills directly. No OpenSSL syscall ever touches the socket.
//!
//! Designed for the HttpArena `json-tls` profile (HTTP/1.1 over TLS,
//! port 8081, ALPN `http/1.1`). Each accepted TLS connection allocates
//! one `Conn` (SSL* + a 16 KiB ciphertext-out staging buffer) and
//! shares the worker-wide `Context` (cert + key + ALPN).
//!
//! Linux-only path; macOS dev builds link Homebrew openssl@3.

const std = @import("std");
const builtin = @import("builtin");

// ---- OpenSSL extern surface --------------------------------------------
// Declared by hand to avoid pulling the whole OpenSSL header soup through
// @cImport. Symbols are stable on OpenSSL 1.1.x and 3.x.

pub const SSL = opaque {};
pub const SSL_CTX = opaque {};
pub const SSL_METHOD = opaque {};
pub const BIO = opaque {};
pub const BIO_METHOD = opaque {};

const SSL_FILETYPE_PEM: c_int = 1;

pub const SSL_ERROR_NONE: c_int = 0;
pub const SSL_ERROR_SSL: c_int = 1;
pub const SSL_ERROR_WANT_READ: c_int = 2;
pub const SSL_ERROR_WANT_WRITE: c_int = 3;
pub const SSL_ERROR_SYSCALL: c_int = 5;
pub const SSL_ERROR_ZERO_RETURN: c_int = 6;

const SSL_CTRL_SET_MIN_PROTO_VERSION: c_int = 123;
const TLS1_2_VERSION: c_long = 0x0303;

const SSL_TLSEXT_ERR_OK: c_int = 0;
const SSL_TLSEXT_ERR_ALERT_FATAL: c_int = 2;

// ALPN selection callback: returns SSL_TLSEXT_ERR_OK and fills (*out, *outlen)
// with a pointer into the wire-format `in` block.
pub const AlpnSelectCb = *const fn (
    ssl: ?*SSL,
    out: *[*c]const u8,
    outlen: *u8,
    in: [*c]const u8,
    inlen: c_uint,
    arg: ?*anyopaque,
) callconv(.c) c_int;

extern "c" fn OPENSSL_init_ssl(opts: u64, settings: ?*anyopaque) c_int;
extern "c" fn TLS_server_method() *const SSL_METHOD;
extern "c" fn SSL_CTX_new(method: *const SSL_METHOD) ?*SSL_CTX;
extern "c" fn SSL_CTX_free(ctx: *SSL_CTX) void;
extern "c" fn SSL_CTX_use_certificate_chain_file(ctx: *SSL_CTX, file: [*:0]const u8) c_int;
extern "c" fn SSL_CTX_use_PrivateKey_file(ctx: *SSL_CTX, file: [*:0]const u8, kind: c_int) c_int;
extern "c" fn SSL_CTX_check_private_key(ctx: *const SSL_CTX) c_int;
extern "c" fn SSL_CTX_ctrl(ctx: *SSL_CTX, cmd: c_int, larg: c_long, parg: ?*anyopaque) c_long;
extern "c" fn SSL_CTX_set_alpn_select_cb(ctx: *SSL_CTX, cb: AlpnSelectCb, arg: ?*anyopaque) void;

extern "c" fn SSL_new(ctx: *SSL_CTX) ?*SSL;
extern "c" fn SSL_free(ssl: *SSL) void;
extern "c" fn SSL_set_bio(ssl: *SSL, rbio: *BIO, wbio: *BIO) void;
extern "c" fn SSL_set_accept_state(ssl: *SSL) void;
extern "c" fn SSL_do_handshake(ssl: *SSL) c_int;
extern "c" fn SSL_in_init(ssl: *const SSL) c_int;
extern "c" fn SSL_get_error(ssl: *const SSL, ret: c_int) c_int;
extern "c" fn SSL_read(ssl: *SSL, buf: [*]u8, num: c_int) c_int;
extern "c" fn SSL_write(ssl: *SSL, buf: [*]const u8, num: c_int) c_int;

extern "c" fn BIO_new(method: *const BIO_METHOD) ?*BIO;
extern "c" fn BIO_s_mem() *const BIO_METHOD;
extern "c" fn BIO_write(bio: *BIO, data: [*]const u8, len: c_int) c_int;
extern "c" fn BIO_read(bio: *BIO, data: [*]u8, len: c_int) c_int;
extern "c" fn BIO_ctrl_pending(bio: *BIO) usize;

// ---- Public types ------------------------------------------------------

pub const Config = struct {
    /// PEM-encoded certificate chain file.
    cert_path: []const u8,
    /// PEM-encoded private key file.
    key_path: []const u8,
    /// Listener port. HttpArena `json-tls` expects 8081.
    port: u16 = 8081,
    /// ALPN token to advertise. HTTP/1.1 frameworks should leave this as
    /// "http/1.1"; HTTP/2 servers would set "h2" instead.
    alpn: []const u8 = "http/1.1",
};

/// Worker-wide TLS state: SSL_CTX + the ALPN target. Created once per
/// worker (after fork) so each worker holds its own session cache and
/// counters without cross-worker contention.
pub const Context = struct {
    ctx: *SSL_CTX,
    /// Stored so the ALPN callback can read it via `SSL_CTX_set_alpn_select_cb`'s
    /// arg pointer. Lifetime tied to Context; Conn references this slice.
    alpn_target: []const u8,

    pub fn init(config: Config, alpn_target_buf: *[64]u8) !Context {
        if (builtin.os.tag != .linux and builtin.os.tag != .macos) {
            return error.TlsUnsupportedOnThisOs;
        }
        // OPENSSL_INIT_LOAD_SSL_STRINGS | OPENSSL_INIT_LOAD_CRYPTO_STRINGS — safe to
        // call repeatedly across fork().
        _ = OPENSSL_init_ssl(0x00200002, null);

        const method = TLS_server_method();
        const ctx = SSL_CTX_new(method) orelse return error.TlsCtxInitFailed;
        errdefer SSL_CTX_free(ctx);

        // TLS 1.2 floor. 1.3 is preferred (negotiated automatically) but
        // wrk's TLS implementation handles 1.2 cleanly, and benchmark
        // hosts on HttpArena run a current OpenSSL where 1.3 is the
        // default ceiling.
        _ = SSL_CTX_ctrl(ctx, SSL_CTRL_SET_MIN_PROTO_VERSION, TLS1_2_VERSION, null);

        // Cert + key load. The chain variant accepts a bundle (leaf + intermediates)
        // in a single PEM, falling back to a single-cert file if the bundle isn't present.
        const cert_z = try std.heap.page_allocator.dupeZ(u8, config.cert_path);
        defer std.heap.page_allocator.free(cert_z);
        const key_z = try std.heap.page_allocator.dupeZ(u8, config.key_path);
        defer std.heap.page_allocator.free(key_z);

        if (SSL_CTX_use_certificate_chain_file(ctx, cert_z.ptr) != 1) return error.TlsCertLoadFailed;
        if (SSL_CTX_use_PrivateKey_file(ctx, key_z.ptr, SSL_FILETYPE_PEM) != 1) return error.TlsKeyLoadFailed;
        if (SSL_CTX_check_private_key(ctx) != 1) return error.TlsKeyMismatch;

        if (config.alpn.len > 64) return error.TlsAlpnTooLong;
        @memcpy(alpn_target_buf[0..config.alpn.len], config.alpn);
        const target_slice = alpn_target_buf[0..config.alpn.len];

        // Cast away const: the callback only reads target_slice.
        SSL_CTX_set_alpn_select_cb(ctx, alpnSelectCb, @ptrCast(@constCast(target_slice.ptr)));

        return .{ .ctx = ctx, .alpn_target = target_slice };
    }

    pub fn deinit(self: *Context) void {
        SSL_CTX_free(self.ctx);
    }
};

// ALPN protocol-list format (RFC 7301):
//   [u8 len][token]...
// We scan for our target token in the client's offer list and return a
// pointer + length pointing into the client's wire buffer. If the client
// didn't offer http/1.1 we return ALERT_FATAL — wrk always offers it.
fn alpnSelectCb(
    _: ?*SSL,
    out: *[*c]const u8,
    outlen: *u8,
    in: [*c]const u8,
    inlen: c_uint,
    arg: ?*anyopaque,
) callconv(.c) c_int {
    const target_ptr = @as([*]const u8, @ptrCast(arg.?));
    // ALPN tokens we accept are short — http/1.1 is 8 bytes; we trust the
    // caller (Context.init) for the stored length. Cached in a static-ish
    // slot via the arg pointer convention; here we recover length by
    // matching against the wire offers (which carry their own per-token
    // length byte).
    var i: c_uint = 0;
    while (i < inlen) {
        const token_len: c_uint = in[i];
        if (token_len == 0) return SSL_TLSEXT_ERR_ALERT_FATAL;
        i += 1;
        if (i + token_len > inlen) return SSL_TLSEXT_ERR_ALERT_FATAL;
        // Compare token bytes against the worker's stored target.
        var match = true;
        var j: c_uint = 0;
        while (j < token_len) : (j += 1) {
            if (target_ptr[j] != in[i + j]) {
                match = false;
                break;
            }
        }
        if (match) {
            out.* = in + i;
            outlen.* = @intCast(token_len);
            return SSL_TLSEXT_ERR_OK;
        }
        i += token_len;
    }
    return SSL_TLSEXT_ERR_ALERT_FATAL;
}

/// Per-connection TLS state. Holds the SSL* + a ciphertext-out staging
/// buffer. The inbound ciphertext is BIO_write'd into rbio directly from
/// the io_uring recv buffer; the outbound ciphertext is BIO_read'd into
/// `cipher_out` and submitted to io_uring's send.
pub const Conn = struct {
    ssl: *SSL,
    /// Owned by SSL once set via SSL_set_bio — don't free directly.
    rbio: *BIO,
    wbio: *BIO,
    /// Ciphertext-in landing pad: the io_uring recv writes raw socket bytes
    /// directly here, then `feedCipher` BIO_writes them into rbio.
    cipher_in: []u8,
    /// Ciphertext staging for the outbound send. Sized to fit the worst
    /// case the server emits in one batch (header gutter + JSON body +
    /// TLS overhead). 32 KiB comfortably accommodates the bench's json
    /// profile and pipelined small-response batches.
    cipher_out: []u8,
    cipher_out_len: u32 = 0,
    /// True once SSL_do_handshake returned 1.
    handshake_done: bool = false,

    pub fn init(allocator: std.mem.Allocator, ctx: *Context) !*Conn {
        // All fallible work happens before SSL_set_bio adopts the BIOs.
        // After adoption, the rest of init is infallible — so the BIO
        // errdefers safely fall through on the success path (errdefers
        // only fire on error returns), and freeing on early failure
        // doesn't risk double-free with SSL_free.
        const conn = try allocator.create(Conn);
        errdefer allocator.destroy(conn);

        const cipher_in = try allocator.alloc(u8, 16 * 1024);
        errdefer allocator.free(cipher_in);

        const cipher_out = try allocator.alloc(u8, 32 * 1024);
        errdefer allocator.free(cipher_out);

        const ssl = SSL_new(ctx.ctx) orelse return error.TlsSslAllocFailed;
        errdefer SSL_free(ssl);

        const rbio = BIO_new(BIO_s_mem()) orelse return error.TlsBioAllocFailed;
        errdefer freeBio(rbio);
        const wbio = BIO_new(BIO_s_mem()) orelse return error.TlsBioAllocFailed;
        errdefer freeBio(wbio);

        // Infallible from here on.
        SSL_set_bio(ssl, rbio, wbio);
        SSL_set_accept_state(ssl);

        conn.* = .{
            .ssl = ssl,
            .rbio = rbio,
            .wbio = wbio,
            .cipher_in = cipher_in,
            .cipher_out = cipher_out,
        };
        return conn;
    }

    pub fn deinit(self: *Conn, allocator: std.mem.Allocator) void {
        SSL_free(self.ssl); // also frees rbio/wbio
        allocator.free(self.cipher_in);
        allocator.free(self.cipher_out);
        allocator.destroy(self);
    }

    /// Push raw socket bytes into the inbound BIO. After this returns the
    /// caller drives `runHandshake` / `decrypt` to consume them.
    pub fn feedCipher(self: *Conn, bytes: []const u8) !void {
        if (bytes.len == 0) return;
        const n = BIO_write(self.rbio, bytes.ptr, @intCast(bytes.len));
        if (n < 0 or @as(usize, @intCast(n)) != bytes.len) return error.TlsBioWriteFailed;
    }

    /// Pull staged ciphertext out of the outbound BIO into `cipher_out`.
    /// Called after handshake progress or after `encrypt`. Returns the
    /// number of bytes appended.
    pub fn drainCipher(self: *Conn) !u32 {
        const pending = BIO_ctrl_pending(self.wbio);
        if (pending == 0) return 0;
        const room = self.cipher_out.len - self.cipher_out_len;
        if (pending > room) return error.TlsCipherBufFull;
        const n = BIO_read(self.wbio, self.cipher_out.ptr + self.cipher_out_len, @intCast(pending));
        if (n <= 0) return error.TlsBioReadFailed;
        self.cipher_out_len += @intCast(n);
        return @intCast(n);
    }

    /// Drive the TLS handshake one step. Returns `.done` once the handshake
    /// completes, `.want_read` if more inbound ciphertext is needed (the
    /// caller should re-post recv), or an error on fatal protocol failure.
    pub fn runHandshake(self: *Conn) !HandshakeResult {
        const r = SSL_do_handshake(self.ssl);
        if (r == 1) {
            self.handshake_done = true;
            return .done;
        }
        const err = SSL_get_error(self.ssl, r);
        return switch (err) {
            SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE => .want_read,
            else => error.TlsHandshakeFailed,
        };
    }

    pub const HandshakeResult = enum { done, want_read };

    /// Try to decrypt buffered ciphertext into `dst`, returning the number
    /// of plaintext bytes produced. Returns 0 with `.want_read` when the
    /// rbio is drained — the caller should re-post recv.
    pub fn decrypt(self: *Conn, dst: []u8) !DecryptResult {
        if (dst.len == 0) return .{ .n = 0, .state = .want_read };
        const r = SSL_read(self.ssl, dst.ptr, @intCast(dst.len));
        if (r > 0) return .{ .n = @intCast(r), .state = .ok };
        const err = SSL_get_error(self.ssl, r);
        return switch (err) {
            SSL_ERROR_WANT_READ, SSL_ERROR_WANT_WRITE => .{ .n = 0, .state = .want_read },
            SSL_ERROR_ZERO_RETURN => .{ .n = 0, .state = .closed },
            else => error.TlsDecryptFailed,
        };
    }

    pub const DecryptResult = struct {
        n: u32,
        state: enum { ok, want_read, closed },
    };

    /// Encrypt `plaintext` into the wbio. Returns the number of plaintext
    /// bytes consumed (currently always equal to plaintext.len because
    /// memory BIOs grow as needed — SSL_write returns short only on
    /// renegotiation, which we don't trigger).
    pub fn encrypt(self: *Conn, plaintext: []const u8) !u32 {
        if (plaintext.len == 0) return 0;
        const r = SSL_write(self.ssl, plaintext.ptr, @intCast(plaintext.len));
        if (r <= 0) return error.TlsEncryptFailed;
        return @intCast(r);
    }

    /// Reset cipher_out_len to 0 after a full send completes. Called by
    /// the server send-completion path.
    pub fn resetCipherOut(self: *Conn) void {
        self.cipher_out_len = 0;
    }
};

// BIOs without a parent SSL need BIO_free; once SSL_set_bio adopts them,
// SSL_free does the cleanup. We only need the manual free path on the
// error-rewind in Conn.init before SSL_set_bio runs.
extern "c" fn BIO_free(bio: *BIO) c_int;
fn freeBio(bio: *BIO) void {
    _ = BIO_free(bio);
}
