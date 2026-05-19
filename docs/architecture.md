# Architecture

zeemo is built around three deliberate choices:

1. **One process per CPU**, not one thread per CPU — connections are
   load-balanced by the kernel via `SO_REUSEPORT` and each process is
   pinned to its own CPU with `sched_setaffinity`. Shared-nothing
   design, no userspace synchronization on the hot path.

2. **`io_uring` as the only transport** — multishot accept and recv on a
   per-worker submission ring. No `epoll`, no thread pools, no
   userspace queues. Modern Linux kernels (≥ 5.19) only.

3. **Per-connection BSS-light slot pool** — each accepted connection
   gets a heap-allocated `Slot` from `page_allocator`. Memory comes
   back to the kernel on close (`munmap`), important under churn
   patterns like HttpArena's `limited-conn` profile.

The rest of this doc walks through the path of a request.

## Worker lifecycle

```
                       fork()  fork()  fork()
parent --[seed shared state]----+------+------+----> worker[0]
                                |      |      |     (runs in parent PID)
                                v      v      v
                          worker[1] worker[2] worker[N-1]
                          pinned to each allowed CPU
```

`Server.run()` does five things, in order:

1. Install signal handlers (SIGPIPE ignore, SIGTERM/SIGINT → atomic
   `should_stop` flag).
2. Read the cgroup's CPU affinity mask via `sched_getaffinity`. We
   fork exactly one worker per allowed CPU — HttpArena pins containers
   with `--cpuset-cpus`, so this respects the bench budget without
   extra config.
3. `fork()` N-1 children. Each child:
   - Calls `prctl(PR_SET_PDEATHSIG, SIGTERM)` so kernel sends SIGTERM
     to the child if the parent dies (Docker SIGKILL after grace,
     parent crash, etc) — no orphaned workers.
   - Pins itself to its assigned CPU.
   - Enters `workerMain`.
4. The parent itself becomes `worker[0]`.
5. Each worker runs its own io_uring loop until `should_stop` flips,
   then drains pending CQEs and exits.

State seeded before fork (dataset, static-file cache, router, etc) is
shared with children via copy-on-write — read-only data stays on the
same pages forever, no per-worker duplication.

## Connection lifecycle

For one accepted connection on one worker:

```
multishot accept CQE ──> allocSlotFor(fd)
                         ├─ page_allocator.create(Slot)
                         ├─ alloc parser.buf, parser.body, write_inline
                         └─ slot_table[fd] = slot
                              │
                              ▼
                       submit recv into parser.buf
                              │
recv CQE (N bytes) ───────────┘
                              │
                              ▼
                       drainAndSend:
                         loop:
                           parser.feed(N) →
                             ready ──> dispatchHandler →
                                        run middleware chain →
                                        run handler →
                                        finalize Response →
                                        concat into inline batch
                             need_more ──> submit recv, return
                           if batch full or close: submit send, return
                              │
send CQE ─────────────────────┘
                              │
                              ▼
                       (keep-alive) loop back to recv
                       (close) submit close
                              │
close CQE ───────────────────────> freeSlotFor(fd)
                                    ├─ free parser.buf / body / write_inline
                                    └─ page_allocator.destroy(Slot)
```

The drain loop is the heart of pipelining support. One `recv` can
deliver multiple complete HTTP requests (the bench's `pipelined`
profile sends 16-deep batches). `drainAndSend` consumes them
back-to-back from the parser, accumulating responses into the inline
write buffer, then submits a single batched `send`. That's the
50M-RPS difference vs the obvious "one request per recv" loop.

## JSON: the big-buffer detour

Pipelined batching wins on small responses (`/baseline11` returns 2
bytes, `/pipeline` returns 2 bytes). JSON responses are ~10 KiB and
don't fit alongside other responses in a 4 KiB inline buffer. The
server takes a detour for those:

- Each worker maintains a per-process pool of 16 KiB "big buffers"
  (`big_pool`).
- When `drainAndSend` sees a request whose path starts with
  `config.big_buf_path_prefix` (default `/json/`), it borrows a
  big_buf for the connection, renders the response there, and submits
  a dedicated send.
- The big_buf stays attached to the slot across requests on the same
  connection (most connections that do JSON keep doing JSON) and is
  released back to the pool on close.

`Response.sendPreBaked(bytes)` extends this same mechanism: static
files are pre-rendered once at startup, and the handler just hands
the byte slice to the server to send directly without going through
the inline write buffer.

## Slot layout

Each accepted connection owns:

| Field | Size | Purpose |
|---|---:|---|
| `fd` | 4 B | connection's file descriptor |
| `parser.buf` | `parser_header_buf` (default 2 KiB) | incoming bytes, headers + body |
| `parser.body` | `parser_body_buf` (default 512 B) | extracted POST body |
| `write_inline` | `write_inline_bytes` (default 4 KiB) | small-response batch buffer |
| `big_idx` | 4 B opt | index into per-worker big_pool when present |
| `send_ptr/len/off` | 16 B | in-flight send tracking |

Sizes are runtime-configurable via `Server.Config` — an upload-style
service can crank `parser_body_buf` to 20 MiB, a small-response
service can shrink everything to minimize RSS.

## Memory model

- **BSS reserves (per worker)**: `slot_table` 32 KiB + `big_pool` 2 MiB +
  `big_used` 128 B. Practically all zero-fill, almost nothing resident
  until traffic touches them.
- **Heap (per accepted connection)**: `Slot` struct + 3 buffer slices,
  total ≈ 7 KiB at default sizes. Three `page_allocator.alloc` calls
  on accept, three `.free` calls on close.
- **Shared (read-only, COW)**: static-file cache, dataset, router
  tables. Seeded before fork, never written, so the same physical
  pages back every worker.

Result on the HttpArena Threadripper 64-core run:

| profile | RPS | resident memory |
|---|---:|---:|
| baseline-4096 (4096 keep-alive conns) | 4.30M | 140 MiB |
| pipelined-4096 (16-deep batch) | 42.4M | 133 MiB |
| static-4096 (20 files, pre-baked responses) | 1.39M | 147 MiB |

## Trade-offs zeemo doesn't make

- **Async/await for handlers.** Handlers are synchronous `fn(req, res)`
  — same model as Express / Axum's `IntoResponse`. If you need to
  block on I/O, do it in the handler; one worker per CPU means one
  handler blocking blocks one CPU's worth of throughput. zeemo is
  designed for CPU-bound dispatch and DB clients that themselves use
  io_uring or similar.
- **Per-request global state.** No `LocalSet` or thread-local
  storage. State lives in `Request.locals` (typed) or is seeded
  before fork (read-only).
- **Cross-worker coordination.** Workers share nothing; if you need
  a shared cache, run it as a sidecar (Redis) and let each worker
  connect.
