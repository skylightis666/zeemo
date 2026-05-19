# Deployment

zeemo produces a single static binary. Most deployment work is
container plumbing, not Zig.

## Docker

A minimal multi-stage Dockerfile (see `examples/hello_world/Dockerfile`
for the canonical version):

```dockerfile
FROM ubuntu:24.04 AS build
ARG ZIG_VERSION=0.16.0
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates curl xz-utils \
    && rm -rf /var/lib/apt/lists/*
RUN ZIG_ARCH="$(uname -m)" && \
    curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}.tar.xz" | tar -xJ -C /opt && \
    mv "/opt/zig-${ZIG_ARCH}-linux-${ZIG_VERSION}" /opt/zig
ENV PATH="/opt/zig:${PATH}"
WORKDIR /src
COPY . .
RUN zig build -Dtarget="$(uname -m)-linux-musl" --release=fast

FROM scratch
COPY --from=build /src/zig-out/bin/my-api /my-api
EXPOSE 8080
ENTRYPOINT ["/my-api"]
```

`musl` produces a statically linked binary that runs on `scratch` — no
glibc, no shell, ~300 KiB total image plus your code.

Run with:

```sh
docker run --rm -p 8080:8080 \
    --ulimit memlock=-1:-1 \
    my-api
```

### io_uring + Docker seccomp

Docker's **default seccomp profile blocks `io_uring_setup`** on some
distros. Symptoms: the server logs `error: PermissionDenied` during
worker init and the container exits.

Two paths:

- **Easy** (dev / benchmarks): add `--security-opt seccomp=unconfined`
  to `docker run`.
- **Production**: ship a custom seccomp profile that allows
  `io_uring_setup`, `io_uring_enter`, `io_uring_register`. Reference
  profile lives at https://docs.docker.com/engine/security/seccomp/ —
  patch the allowed-syscalls list.

The HttpArena CI uses the latter approach for any framework that
declares `"engine": "io_uring"` in `meta.json`.

## systemd

For a non-container deployment, a basic unit file:

```ini
[Unit]
Description=My zeemo API
After=network.target

[Service]
Type=simple
User=my-api
ExecStart=/usr/local/bin/my-api
Restart=on-failure
RestartSec=2
# Let io_uring submit work and queue arbitrary numbers of fds.
LimitMEMLOCK=infinity
LimitNOFILE=65536
# Drop unneeded caps — zeemo doesn't need any privileged ones once it's
# bound to its port (which systemd can do for us via a socket unit).
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
# io_uring requires CAP_SYS_ADMIN under some sysctls; usually not.
# If `should_stop` doesn't fire, check that systemd is sending SIGTERM
# not SIGKILL — zeemo respects SIGTERM and drains, but SIGKILL is fatal.
KillSignal=SIGTERM
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
```

## Tuning knobs

All knobs live in `zeemo.Config`. Defaults work for HttpArena-style
small-payload workloads; here's what to change and when.

### `parser_body_buf` (default 512 B)

Set to the largest expected request body. zeemo rejects bodies
exceeding this with a protocol error rather than allocating
dynamically — predictable memory under load.

- Tiny REST API (form data, small JSON): 4–16 KiB
- FHIR / large JSON payloads: 64 KiB – 1 MiB
- File uploads: see [streaming body](#streaming-large-bodies)

### `write_inline_bytes` (default 4 KiB)

Per-connection buffer for pipelined small responses. The bench's
`pipelined` profile sends 16 requests per recv, each response ~70 B
→ 1.1 KiB total. 4 KiB leaves room.

- If responses are < 200 B: keep at 4 KiB
- If responses average > 1 KiB: bump to 8–16 KiB to fit pipelined batches
- If you never pipeline (single-request-per-conn): 1 KiB is enough

### `parser_header_buf` (default 2 KiB)

Header buffer. Pipelined burst is 16 × ~80 B ≈ 1.3 KiB headers; 2 KiB
covers it with headroom. Set higher if your clients send giant cookie
headers (browsers).

### `big_pool_size` (default 128 buffers × 16 KiB = 2 MiB BSS)

Per-worker pool of large-response buffers (currently used by JSON
handlers). Should be ≥ peak concurrent "big" responses per worker.
For HttpArena's 4096-conn JSON profile spread across 64 workers, peak
per worker is ~64; 128 leaves 2× headroom.

### `big_buf_path_prefix` (default `"/json/"`)

Paths whose responses go through the big-buffer pool instead of the
inline buffer. The default fits the HttpArena `json` profile. Set
to:

- `""` to disable the detour entirely (small-response-only service)
- Some other prefix for your own large-response endpoints

### `worker_count` (default = allowed CPU count)

Override the number of fork-workers. Useful when running multiple
zeemo instances on the same machine or when a benchmark configures
`--cpuset-cpus` and you want fewer workers than CPUs.

## Streaming large bodies

**Not implemented yet.** Currently bodies up to `parser_body_buf` are
collected into memory; larger bodies trigger `protocol_error` and the
connection is closed.

Tracked work for the `upload` profile: add a `req.bodyChunk()` iterator
that yields chunks as they arrive without buffering, so handlers can
stream-process multi-MB uploads. Until that lands, set
`parser_body_buf = N` to your expected upper bound.

## CI

`zig build test --summary all` runs all tests and exits non-zero on
failure. Sample GitHub Actions job:

```yaml
- uses: goto-bus-stop/setup-zig@v2
  with:
    version: 0.16.0
- run: zig build test --summary all
- run: zig build -Dtarget=x86_64-linux-musl --release=fast
```

## Observability

zeemo logs through `std.log`. Configure destination + formatting via
`std.options.logFn` in your `main.zig`:

```zig
pub const std_options: std.Options = .{
    .logFn = myLogFn,
};

fn myLogFn(comptime level: std.log.Level, comptime scope: @TypeOf(.x), comptime fmt: []const u8, args: anytype) void {
    // ship to stderr / file / network / Loki / whatever
}
```

For per-request access logs, plug `zeemo.mw.requestLogger` into the
middleware chain (writes one `std.log.info` line per request).
Production deployments typically wrap that with their own structured
logger middleware.

## What zeemo doesn't manage

By design, zeemo doesn't run your DB, your cache, or your auth. It
runs HTTP. Database clients, Redis sidecars, JWT verification,
metrics endpoints — all live in your application code (or as
middleware).
