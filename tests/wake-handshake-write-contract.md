# Write allocation contract

A nonzero shim context's vectored write attempts the whole copied block with `uv_try_write` before
allocating a `write_req_t`: a full try-write completes and delivers every byte with no request
allocation, while a partial prefix, `EAGAIN` or a non-`EAGAIN` error keeps the pre-reserved
embedded request slot so no allocation happens after a prefix has been sent. A write queued behind
another write, the empty write, the default-context path and the plain `SUB_WRITE` path keep their
documented ownership and ordering. The copied block of `np_uv_ctx_writev_t` is one contiguous
allocation whose ownership is decided at submission; the caller's chunk array and payloads may go
away or be overwritten immediately after submission.

Command: `nix develop -c bash tests/wake-handshake-write-contract.sh [WH6|WH7]`. With no selector
both selectors run in sequence. The C fixture `tests/wake-handshake-write-driver.c` drives the
public `np_uv_ctx_*` exports over a real bound nonzero context, a real loopback listener and
accepted TCP connection, and a raw loopback peer fd. It links `libnetuv.a` and libuv with
pass-through `-Wl,--wrap` observers for `malloc`, `realloc`, `calloc`, `memcpy`, `__memcpy_chk`
(recorded as `memcpy`), `uv_try_write`, `uv_write`, `uv_run`, `uv_listen` and `uv_accept`. Every
wrapper forwards the real call; none substitutes a return value, suppresses a call, invents an
event or alters bytes. An observer records only while an observation window is open, buffers into
fixed static arrays under a mutex, and emits records only after the window closes; wrapper
bookkeeping allocates and copies nothing.
No relation reads a live clock or uses a sleep; the shell watchdog bounds a hang or crash only and
reports it as a setup error.

## Records and verdicts

The driver prints `WH|<selector>|...` lines: one `event=raw` line per observation inside a window
(`window`, `kind`, `seq`, and the observer's fields) and one `event=branch` line per branch with
`key=value` fields that summarize the measured operands. The shell splits every line on `|`,
requires the exact named keys in exact order with non-empty well-formed values, rejects absent,
repeated, reordered, empty or malformed fields, duplicate branch records, an unknown window or
kind, a sequence gap or a window that reappears, and a driver setup record as a setup failure
(exit `2`). A branch relation that does not hold is a scenario failure (exit `1`) and names the
branch and assertion. Each selector also runs an in-shell relation self-control: a canonical
record set is accepted and near-miss record sets (nonzero pre-try allocation count, wrong event
connection/kind/argument/ticket, wrong peer hex length or content, wrong buffer pointer or
remainder offset/length, wrong request-pointer attribution, wrong copy count/size/offset or
allocation-size multiset, wrong buffer-pointer identity, wrong mutation marker, wrong decision
field, duplicate branch, missing/reordered field) are rejected; a broken self-control exits `2`.

## WH6 — writev full try-write avoids write_req_t allocation with remainder, error and plain controls

**Actor.** Client thread T, the bound owner of a real nonzero shim context, driving a real
loopback listener and accepted TCP connection with a raw peer fd. Setup drains `EV_ACCEPT`; T is
unparked for every submission and window.

**Boundary.** Public C exports `np_uv_ctx_new`, `np_uv_ctx_bind_owner`, `np_uv_ctx_start`,
`np_uv_ctx_write_t`, `np_uv_ctx_writev_t`, `np_uv_ctx_shutdown_t`, `np_uv_ctx_run_once_timeout`,
`np_uv_ctx_events_ticketed` and `np_uv_ctx_free`, observed at the link-wrapped allocation/libuv
boundary (`malloc`, `realloc`, `calloc`, `memcpy`, `uv_try_write`, `uv_write`, `uv_run`, `uv_listen`,
`uv_accept`) and at the peer socket. No private shim field is read. A submission window opens
immediately before the submission call and closes immediately after it returns; an apply window
opens immediately before `np_uv_ctx_run_once_timeout(handle, 100)` and closes immediately after it
returns. Request allocations are counted by phase: heap allocations (`malloc`/`realloc`/`calloc`)
whose sequence precedes the first wrapped `uv_try_write` entry (`pre_try_alloc_count`) or the first
wrapped `uv_write` entry (`pre_write_alloc_count`). Allocations after the first libuv call,
including return-object boxing, are not request allocations. `uv_write_req_from_heap` is true when
the wrapped `uv_write` request pointer equals a heap allocation pointer recorded in that apply
window, and false for the connection's embedded request slot. The accepted stream identity
recorded by `uv_accept` is bound to the stream argument of the wrapped write calls, and the copied
block pointer recorded in the submission window is bound to the wrapped write buffer base.

**Given and When.** On fresh accepted connections, T performs four branches:
1. **Full try-write.** Submit two non-empty chunks (5 and 7 bytes, known content) with
   `np_uv_ctx_writev_t(handle, full_id, chunks, ticket)`; overwrite every chunk payload with `0x00`
   after return and before the apply window; then call `np_uv_ctx_run_once_timeout(handle, 100)`,
   drain events and read the peer.
2. **Partial prefix and queued tail.** On a connection whose accepted socket send buffer and peer
   `SO_RCVBUF` are both set small and which is not read during the apply, submit two 512 KiB chunks
   (1 MiB total, distinct patterns) with ticket `t1` and apply; while the prefix remains queued,
   submit two 6-byte tail chunks with ticket `t2` and apply in its own window; then drain the peer
   and drive `np_uv_ctx_run_once_timeout(handle, 100)` until two completion events are observed.
3. **Try-write error.** Submit `np_uv_ctx_shutdown_t(handle, full_id, ticket_s)`, drive until the
   `EV_SHUTDOWN` record is drained, then submit a non-empty writev with ticket `t_err` and apply.
4. **Plain write control.** Submit a 9-byte `np_uv_ctx_write_t(handle, full_id, payload, ticket_p)`
   and apply.

**Then.**
1. Full try-write: `pre_try_alloc_count == 0` and no `uv_write` call occurs; the apply window
   records exactly one `uv_try_write` whose stream equals the accepted stream, whose buffer base
   equals exactly one submission-window allocation pointer of size equal to the submitted total,
   whose buffer length equals that total and whose real return equals that total; the event drain
   yields one `EV_WRITE` with kind `3`, connection `full_id`, argument `0` and the submission
   ticket; the call returns `1`; and the peer receives exactly the original concatenated bytes,
   not the overwritten zeros, with the mutation marker recorded.
2. Partial prefix: `pre_try_alloc_count == 0`; the real `uv_try_write` returns `0 < try_ret < total`;
   exactly one `uv_write` uses the accepted stream, a request pointer equal to no apply-window heap
   allocation (the embedded slot, so `uv_write_req_from_heap == 0`), buffer base equal to
   `try_block_ptr + try_ret`, and buffer length equal to `total - try_ret`; no completion is drained
   before the tail submission. The tail apply window records exactly one pre-write heap allocation
   whose size equals the plain-write control's allocation size, one `uv_write` whose request pointer
   equals that allocation (`uv_write_req_from_heap == 1`) and whose stream equals the accepted
   stream, and whose buffer base equals the tail submission allocation pointer of size equal to the
   tail total, with buffer length equal to the tail total. After draining, the peer receives exactly
   the concatenated large chunks followed by the tail chunks, in order, and the two `EV_WRITE`
   records carry the connection, argument `0`, with ticket `t1` recorded before ticket `t2`.
3. Try-write error: the real `uv_try_write` on the accepted stream returns a negative status that is
   not `EAGAIN`, `pre_try_alloc_count == 0`, and zero `uv_write` calls occur; the drained event has
   kind `3`, connection `full_id`, ticket `t_err`, and argument equal to the 32-bit bit pattern of
   that negative status; the peer has already reached stream end and receives no additional bytes.
4. Plain control: `pre_write_alloc_count == 1` with a nonzero allocation size, one `uv_write` whose
   request pointer equals that allocation's returned pointer (`uv_write_req_from_heap == 1`), whose
   stream equals the accepted stream, and whose buffer holds the submitted bytes; the peer receives
   exactly those bytes; and the drained `EV_WRITE` carries kind `3`, connection `full_id`, argument
   `0` and the submission ticket. This proves in the same run that the allocation and
   request-attribution detectors observe a real heap `write_req_t` allocation.

## Focused check — borrowed vectored write copy/ownership decision

Selector `WH7` is a deterministic copy-count/ownership measurement, not a behavior scenario. It
uses the same pass-through link-wrapped observers and real shim exports, loopback connection and
peer, with the same strict record parser and in-shell relation self-control.

**Fixed shapes.** Shape A has four chunks with sizes `[17, 23, 0, 4000]` (three non-empty, total
4040 bytes, distinct content). Shape B has two empty chunks (total 0). Shape C has two 524288-byte
chunks (total 1048576) on a connection whose accepted socket send buffer and peer `SO_RCVBUF` are
both set small and which is not read during the apply, producing a real partial try-write. The
non-empty totals are distinct from runtime
boxing allocation sizes. The fixture compares each shape's submission-window allocation-size
multiset against Shape B's submission window: Shape A's multiset equals Shape B's multiset plus
exactly one entry of size 4040 whose returned pointer equals Shape A's `uv_try_write` buffer base;
Shape C's equals Shape B's plus exactly one entry of size 1048576 whose returned pointer equals
Shape C's `uv_try_write` buffer base. The `memcpy` records whose destination lies inside
`[block_ptr, block_ptr + total)` are exact: Shape A has three at offsets `0`, `17`, `40` with
lengths `17`, `23`, `4000` summing to 4040; Shape C has two with lengths 524288 each summing to
1048576; Shape B has no copied block allocation and no write buffer.

**Apply relations.** Shape A's apply window records zero `memcpy` calls overlapping the copied block
and one `uv_try_write` on the accepted stream with buffer base equal to `block_ptr`, length 4040,
full success and zero `uv_write` calls; the peer receives exactly the original 4040 bytes with an
`EV_WRITE` event carrying kind `3`, the connection, argument `0` and the ticket. Shape C's apply
window records zero block-overlapping `memcpy` calls, a partial real `uv_try_write`, and one
`uv_write` whose buffer base equals `block_ptr + try_ret` and whose length equals
`total - try_ret`; draining delivers the exact full bytes with the matching `EV_WRITE` event.
Shape B delivers an empty request with the matching `EV_WRITE` event, zero peer bytes and zero
`uv_try_write`/`uv_write` calls. For Shape A, every chunk payload is overwritten with `0x00` after
submission and before the apply window, and the peer receives the original 4040 bytes, not zeros.
The bounded focused record carries `decision=keep-copy-reject-borrow`,
`no_timing_threshold=1`, the measured per-shape counts/sizes and totals; no timing threshold is
asserted and no try-write allocation-count relation is asserted in this selector.

**Decision and limits.** Keep the existing copy and reject borrowed vectored writes.
`np_uv_ctx_writev_t` copies all chunks into one contiguous block so the caller's Lean chunk array
and element `ByteArray`s may be dropped or mutated immediately after submission. Borrowing would
require holding Lean object references and stable underlying byte addresses across an asynchronous
libuv completion, which the native shim has no marking-root or pinning protocol for, and would
change Lean reachability/refcount/lifetime rules across the callback boundary. The shim callbacks
never enter Lean, so releasing or unmarking borrowed Lean arrays at `on_write` would require a new
callback/deferred-release mechanism on the loop thread, adding lifetime and cancellation risk (a
completion can be cancelled on close). The writev contract is one contiguous segment per request,
and passing per-chunk buffers would change segment shape/Nagle behavior and libuv's request buffer
storage. The measured copy cost is exactly one contiguous block copy per non-empty request at
submission and zero copies on the apply and remainder path. If a later design supplies a GC-visible
pinned/native buffer ownership facility with a callback-time release path, this rejection is
conditional on those premises and the borrowed-write evaluation should be reopened.
