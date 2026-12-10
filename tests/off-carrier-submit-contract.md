# Independent off-carrier submissions through one shared Handle

`LeanIn.Runtime.Handle.submit` is the supported route for a thread that is not a carrier to submit a
result-bearing computation and await its result. This contract observes that route from outside: two
independent callers, each on its own OS thread, submit once through one shared handle, and each must be
handed the result derived from its own staged input.

### OS1

## Actor and boundary

The public boundary is a temporary compiled caller and the records it prints. The fixture compiles the
caller into its own temporary directory; it is not repository source.

**Actor:** two independent application IO callers, each on its own dedicated OS thread, that call public
`LeanIn.Runtime.Handle.submit` once on one shared `LeanIn.Runtime.Handle` wrapping a task executor with two
carriers. Neither caller is a carrier and neither drives the executor; the submitted computations run on the
carriers.

No external service, model, live clock or non-local network is involved, and no elapsed time is an outcome; a
watchdog only bounds a hang.

## Given

- One shared `LeanIn.Sched.Executor LeanIn.Task.Item 256 2`, one `LeanIn.Runtime.Handle` made from it with
  `LeanIn.Runtime.handle`, and two carriers started on it with `LeanIn.Runtime.startCarriers e 2`.
- Identity `A` is staged with `os1-alpha-7` and identity `B` with `os1-beta-9`, passed to the caller as its
  two arguments. Each identity is bound to its own input and to no other.
- Each caller creates its own per-submission stop task — a fresh `LeanIn.Task.Join.new` cell and a fresh
  `LeanIn.Task.Cancel.new` token, assembled as a `LeanIn.Task.Task Unit` — and passes it to `Handle.submit`.
  OS1 never signals it; it observes successful completion only.
- Both submitted computations wait at a local two-party gate: each records its arrival, and the second
  arrival resolves a join cell that both await, so neither computation computes a result until both
  submissions have reached the gate.

## When

The fixture launches the compiled caller once with the two staged inputs. Each caller thread submits its
computation through the shared handle and awaits the outcome the call returns. The caller joins both caller
threads, then stops and joins the carriers. It prints `os1Driver|started` before the submissions and
`os1Driver|done` after the join; when the second submission reaches the gate, the gate prints
`os1Gate|closed|arrivals=2`. Neither line is part of the `Then`.

## Then

- The caller's output holds exactly one parsed success record per identity, shaped
  `os1Run|id=<id>|input=<staged input>|value=<result>`.
- For each record, `id` is `A` or `B`; its `input` field is the staged input for that identity (`A` with
  `os1-alpha-7`, `B` with `os1-beta-9`); and its `value` field is `resolved:` followed by that same staged
  input.
- No record is missing, repeated, swapped, misattributed or malformed, and no distinct identity appears. A
  failed outcome is printed as `os1Run|id=<id>|input=<staged input>|failed=<error>`, which carries no
  `value` field and therefore fails this `Then`.
- The caller exits `0`.

The assertion is over parsed fields and the identity → staged input → result relation: a record whose value
belongs to the other identity, or to an input the caller did not stage, fails even though its tokens are all
present. The caller's exit status is reported with the assertion and is not by itself the relation.

## Detector controls, in the same invocation

The fixture's correlation detector is exercised before the run on a synthetic caller output built from the
record syntax alone, and on a negative control derived from it:

- the well-formed output must be accepted;
- the same output with the two records' values swapped between the identities must be rejected.

A control that does not hold is a fixture defect, reported as a setup error, never as this scenario's
failure.

## Exit status

- `0`: the controls hold and the `Then` holds.
- `1`: the `Then` does not hold, including an absent, repeated, malformed, failed, swapped or misattributed
  record, or a caller that exits non-zero after the submissions.
- `2`: setup — the build, the caller's compile or link, a missing start line, a watchdog expiry, or a false
  detector control. A timeout is a bounded wait and not this scenario's assertion.

## Command

```bash
nix develop -c bash tests/off-carrier-submit-contract.sh OS1
```

The fixture builds the tree it is invoked from (`lake build tcpClient`, whose link response the compiled
caller reuses), compiles the caller, and runs it once. The same command therefore measures whichever revision
tree it is invoked in.
