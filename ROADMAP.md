# Roadmap: 0.20.0 — machine target and runtime line

0.20.0 turns the machine specification into emitted behavior and completes the migrated-surface cutover before the release closes. The written contract is `docs/design/12-machine-spec.md` (merged at `bcaa4dd`); this line implements it through M1–M5 and carries the named runtime items that the 0.20 consultations selected: parked-lane attach (#195), general handler cancellation (#189), guaranteed-lossless pinned-group drain (#197), native heterogeneous select and the persistent-read probe (#170), the refusal-message audit (#198), the `async def` visibility-modifier fix, and the delivery documentation.

The machine-target chain is serial on the shared compiler surface. M1 closes the reference-CPS pairing oracle; M2 pins typed-raise preservation and decides the native abort route; M3 compiles completion-callback bodies as machine entries, records the native abort acceptance case (#204), and applies the computed inlining policy from its defined analysis graph; M4 lands owner-lane delivery for machine-await in pinned bodies; M5 migrates the named surface and retires the transitional `Pinned.race2` sites. M5 waits for both M4 and #170, because the replacement selection API is cleared by the persistent-read probe before the old path is removed.

The runtime line is independent of the compiler chain except where files are shared: #195 defines the parked-lane attach shape; #189 composes cancellation with its typed exit; the drain combinator and #197 compose the teardown family; #170 adds native select and the persistent-read probe over the loop shape; #198 audits the final refusal surface; the documentation item records the resulting contracts. Items that share `LeanIn/Test/Control.lean`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Net.lean`, or `LeanIn/Async.lean` serialise in the listed order; an item that needs a path outside its owned paths asks for an ownership amendment before editing.

M1 shares `tests/dogfood-census-contract.md` and `tests/dogfood-census-contract.sh` with M5 to re-pin the reference-form totals with measured provenance, including the M1 continuation-lambda and M2 direct-`step` counts the spawn-await reference form necessarily adds; M2 shares the same two census files to re-pin the totals its typed reference-CPS raise-pairing declarations move under the same provenance rule; A195 shares them to re-pin the totals and needle counts its parked-lane control additions move under the same provenance rule; A189 and M3C share the same two census files for their measured totals under that rule; M5 re-pins the migrated-surface census at cutover. A189 carries `docs/interface.md`, `docs/async-guide.md` and `docs/design/05-cancellation.md` for the cancellation contract changes its wiki stage creates, plus `docs/async-workplan.md`, `docs/design/12-machine-spec.md` and `docs/design/07-compiled-machines.md` for the retired no-general-cancellation note, generalized scope waits and VM parking-effect wording; M3C carries `docs/interface.md`, `docs/async-guide.md` and `docs/design/07-compiled-machines.md` alongside its machine-target pages. M3A carries the same census files plus `docs/interface.md`, `docs/async-guide.md` and `docs/design/07-compiled-machines.md` for the inlining status, measurement-bound and generated-shape wording it creates. DRAIN and A170 share the census files and `docs/interface.md`, `docs/async-guide.md`, `docs/design/05-cancellation.md`, `docs/design/12-machine-spec.md` and `docs/design/07-compiled-machines.md` for the teardown, native-select and persistent-read contract changes their wiki stages create. DRAIN also carries `docs/design/08-service.md` for the drain-gate, `drainWith`, `Drain.Policy` and `Drain.Report` contract its addition makes stale. A170 carries `docs/decisions.md`, `docs/tokio-workplan.md` and `docs/async-workplan.md` to mark the retired heterogeneous-select and deadline-arm absence claims superseded. A197 shares the census files and `docs/interface.md`, `docs/async-guide.md`, `docs/design/05-cancellation.md`, `docs/design/08-service.md`, `docs/design/12-machine-spec.md` and `docs/design/07-compiled-machines.md` for the teardown-contract changes its wiki stage creates. A197 also carries `LeanIn/Runtime/Multi.lean` for the contradicted active-sibling drain claim and `docs/design/04-pinning.md`, `docs/design/06-io-and-timers.md`, `docs/decisions.md` and `docs/design/00-glossary.md` for the line anchors its changes displace. M3I shares the census files and `docs/interface.md`, `docs/async-guide.md` and `docs/design/07-compiled-machines.md` for the inlining status, measurement-bound and generated-shape wording it creates. M3I also carries `LeanIn/Async.lean` module comments, `LeanIn/Test/TracePairing.lean`, `tests/trace-harness-contract.md` and `tests/machine-composition-contract.md` for the replaced callback-family, finalizer and M3 cannot-cover wording its computed-inlining change makes stale. M4 shares the census files and `docs/interface.md`, `docs/async-guide.md`, `docs/design/07-compiled-machines.md`, `docs/design/05-cancellation.md` for the machine-await pinned delivery boundary, refusal and stop-case wording its wiki stage creates. M4 also carries `docs/design/04-pinning.md` and `docs/pinned-conn.md` for the cross-reference to the new `PinnedConn.route`/`PinnedConnRoute` owner-lane delivery route and pinned-body lowering. M5 carries `docs/interface.md`, `docs/async-guide.md`, `docs/design/05-cancellation.md`, `docs/design/07-compiled-machines.md`, `docs/design/04-pinning.md`, `docs/design/08-service.md`, `docs/decisions.md`, `docs/async-workplan.md`, `docs/tokio-workplan.md`, `docs/PERFORMANCE.md`, `docs/pinned-conn.md`, `docs/design/06-io-and-timers.md` and `README.md` for the surface migration and transitional `race2` retirement its cutover makes stale. A198 shares the census files and `docs/async-guide.md`, `docs/design/12-machine-spec.md`, `docs/design/07-compiled-machines.md`, `docs/design/05-cancellation.md` and `docs/decisions.md` for the refusal-message contract and name-link audit wording its wiki stage makes stale. A198 also carries `LeanIn/Net/Udp.lean`, `LeanIn/Exe/SelfStdioLineDriver.lean`, `LeanIn/Net/SelfStdio.lean`, the consumer contract fixtures it lists (loop-boundary, run-fresh, self-stdio-line, tcp-released-loop, process, uds-pinned, tcp-client, pinned-client, parked-lane, pinned-cross-executor-cancel, udp, stop-drain, native-registration, rehome) and doc-only `docs/design/04-pinning.md`, `docs/design/06-io-and-timers.md`, `docs/pinned-conn.md` for the refusal-message contract replacement and affected rows. A198 also carries `docs/transport.md`, `docs/releases/0.20.0.md`, `docs/design/00-glossary.md`, `docs/design/01-mental-model.md`, `docs/design/02-sharing.md`, `docs/design/08-service.md`, `docs/design/10-using.md` and `docs/design/11-signals.md` for the dependent refusal wording and source anchors its runtime changes displace. M1 also updates the `AGENTS.md` trace-pairing paragraph and the `docs/design/12-machine-spec.md` M1 status, migration path and oracle-check limits that its oracle changes make stale; `docs/design/12-machine-spec.md` is shared with M5. M2–M5 carry the same two pages as shared doc paths for the status, migration and contract changes each stage makes, so their wiki stages do not leave the reader-facing pages asserting the previous stage. M2 also carries `docs/interface.md`, `docs/async-guide.md`, `docs/design/07-compiled-machines.md` and `tests/trace-harness-contract.md` for the raise/abort channel, internal abort destination, generated-field and oracle-limit wording its lowering changes make stale. VIS carries `docs/async-guide.md`, `docs/design/07-compiled-machines.md`, `docs/design/12-machine-spec.md` and the `LeanIn/Async/Machine.lean` comment for the visibility-modifier wording its declaration change makes stale.

Evidence that observes behavior states the revision it observed. Native abort (#204) is a test plan until M3 runs it; the channel matrix, the pinned entry-point boundary table and the persistent-read probe are labelled planned until their owning contract is green. The release closes when the full gate is green on the collector and PR #196 is ready.

```json
{
  "version": 2,
  "amendments": [
    {
      "revision": 2,
      "source": "#proposal",
      "reason": "M1 reference CPS forms enter the DC1 census marker; M1 must re-pin the M3a/M3b totals with measured provenance while M5 retains the migrated-surface cutover re-pin",
      "changes": [
        {
          "item": "M1",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Test/TracePairing.lean",
            "LeanIn/Exe/TracePairing.lean",
            "tests/trace-harness-contract.md",
            "tests/trace-harness-contract.sh",
            "tests/trace-harness/records",
            "lakefile.lean"
          ],
          "to": [
            "LeanIn/Test/TracePairing.lean",
            "LeanIn/Exe/TracePairing.lean",
            "tests/trace-harness-contract.md",
            "tests/trace-harness-contract.sh",
            "tests/trace-harness/records",
            "lakefile.lean",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 3,
      "source": "#proposal",
      "reason": "M1 oracle changes reader-facing trace-pairing and machine-spec status pages; authorize AGENTS.md and the shared machine spec status/oracle limits",
      "changes": [
        {
          "item": "M1",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Test/TracePairing.lean",
            "LeanIn/Exe/TracePairing.lean",
            "tests/trace-harness-contract.md",
            "tests/trace-harness-contract.sh",
            "tests/trace-harness/records",
            "lakefile.lean",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ],
          "to": [
            "LeanIn/Test/TracePairing.lean",
            "LeanIn/Exe/TracePairing.lean",
            "tests/trace-harness-contract.md",
            "tests/trace-harness-contract.sh",
            "tests/trace-harness/records",
            "lakefile.lean",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 4,
      "source": "#proposal",
      "reason": "Every machine-target item lands reader-facing trace-pairing and machine-spec status updates; pre-assign AGENTS.md and docs/design/12-machine-spec.md to M2-M5 as shared surfaces",
      "changes": [
        {
          "item": "M2",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "basis": "shared-surface"
        },
        {
          "item": "M3C",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Async/StdAsync.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-composition-contract.md",
            "tests/machine-composition-contract.sh",
            "tests/machine-composition"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Async/StdAsync.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-composition-contract.md",
            "tests/machine-composition-contract.sh",
            "tests/machine-composition",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "basis": "shared-surface"
        },
        {
          "item": "M3A",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "tests/native-abort-contract.md",
            "tests/native-abort-contract.sh"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "tests/native-abort-contract.md",
            "tests/native-abort-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "basis": "shared-surface"
        },
        {
          "item": "M3I",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "basis": "shared-surface"
        },
        {
          "item": "M4",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/placement-verb-contract.md",
            "tests/placement-verb-contract.sh"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/placement-verb-contract.md",
            "tests/placement-verb-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "basis": "shared-surface"
        },
        {
          "item": "M5",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Exe/StreamContract.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/releases/0.20.0.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Exe/StreamContract.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/releases/0.20.0.md",
            "AGENTS.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 5,
      "source": "#proposal",
      "reason": "VIS changes the async def declaration visibility surface; authorize the reader-facing async guide, compiled-machines page, machine spec and Machine.lean terminology updates its change makes stale",
      "changes": [
        {
          "item": "VIS",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/visibility-modifier-contract.md",
            "tests/visibility-modifier-contract.sh"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/visibility-modifier-contract.md",
            "tests/visibility-modifier-contract.sh",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/12-machine-spec.md",
            "LeanIn/Async/Machine.lean"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 6,
      "source": "#proposal",
      "reason": "M2 typed reference-CPS raise-pairing declarations enter the DC1 M3a census; authorize M2 to re-pin the measured totals with provenance while detector, needles and arms stay unchanged",
      "changes": [
        {
          "item": "M2",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 7,
      "source": "#proposal",
      "reason": "M2 changes generated runner/abort fields and the raise/abort contract; authorize the reader-facing interface, async guide, compiled-machines and trace-harness contract updates its change makes stale",
      "changes": [
        {
          "item": "M2",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "tests/trace-harness-contract.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 8,
      "source": "#proposal",
      "reason": "A195 parked-lane controls add six continuation-lambda census markers in Control.lean; authorize measured DC1 re-pin of totals and needle counts with provenance",
      "changes": [
        {
          "item": "A195",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Async/Service.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/parked-lane-contract.md",
            "tests/parked-lane-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Async/Service.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/parked-lane-contract.md",
            "tests/parked-lane-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 9,
      "source": "#proposal",
      "reason": "M3C and A189 add census markers and reader-facing contract changes; pre-assign the census files and affected doc pages as shared surfaces",
      "changes": [
        {
          "item": "A189",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/cancel-handler-contract.md",
            "tests/cancel-handler-contract.sh",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh"
          ],
          "to": [
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/cancel-handler-contract.md",
            "tests/cancel-handler-contract.sh",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md"
          ],
          "basis": "shared-surface"
        },
        {
          "item": "M3C",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Async/StdAsync.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-composition-contract.md",
            "tests/machine-composition-contract.sh",
            "tests/machine-composition",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Async/StdAsync.lean",
            "LeanIn/Net/Process.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-composition-contract.md",
            "tests/machine-composition-contract.sh",
            "tests/machine-composition",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 10,
      "source": "#proposal",
      "reason": "M3A inlining changes generated machine code and reader-facing contracts; pre-assign census files and affected doc pages as shared surfaces",
      "changes": [
        {
          "item": "M3A",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "tests/native-abort-contract.md",
            "tests/native-abort-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Async/Op.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/vm-errors-contract.md",
            "tests/vm-errors-contract.sh",
            "tests/native-abort-contract.md",
            "tests/native-abort-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 11,
      "source": "#proposal",
      "reason": "A189 generalizes scope cancellation beyond timers; authorize the async workplan, machine spec and compiled machines updates its change makes stale",
      "changes": [
        {
          "item": "A189",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/cancel-handler-contract.md",
            "tests/cancel-handler-contract.sh",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md"
          ],
          "to": [
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/cancel-handler-contract.md",
            "tests/cancel-handler-contract.sh",
            "tests/cancel-finalizer-contract.md",
            "tests/cancel-finalizer-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/async-workplan.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 12,
      "source": "#proposal",
      "reason": "DRAIN and A170 add census markers and reader-facing cancellation/select docs; pre-assign census files and affected doc pages as shared surfaces",
      "changes": [
        {
          "item": "DRAIN",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Async/Service.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-combinator-contract.md",
            "tests/drain-combinator-contract.sh",
            "docs/interface.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Async/Service.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-combinator-contract.md",
            "tests/drain-combinator-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "basis": "shared-surface"
        },
        {
          "item": "A170",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Select.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/select-contract.md",
            "tests/select-contract.sh",
            "tests/persistent-read-probe.md",
            "tests/persistent-read-probe.sh",
            "docs/interface.md"
          ],
          "to": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Select.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/select-contract.md",
            "tests/select-contract.sh",
            "tests/persistent-read-probe.md",
            "tests/persistent-read-probe.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 13,
      "source": "#proposal",
      "reason": "M3I inlining changes generated machine code and measurement docs; pre-assign census files and affected reader pages as shared surfaces",
      "changes": [
        {
          "item": "M3I",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 14,
      "source": "#proposal",
      "reason": "DRAIN changes the service drain contract; authorize the service chapter update and its stale anchors",
      "changes": [
        {
          "item": "DRAIN",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Async/Service.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-combinator-contract.md",
            "tests/drain-combinator-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Async/Service.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-combinator-contract.md",
            "tests/drain-combinator-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/08-service.md"
          ]
        }
      ]
    },
    {
      "revision": 15,
      "source": "#proposal",
      "reason": "A170 lands native heterogeneous select; authorize superseding notes in decisions, tokio workplan and async workplan",
      "changes": [
        {
          "item": "A170",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Select.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/select-contract.md",
            "tests/select-contract.sh",
            "tests/persistent-read-probe.md",
            "tests/persistent-read-probe.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "to": [
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Task/Basic.lean",
            "LeanIn/Task/Select.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/select-contract.md",
            "tests/select-contract.sh",
            "tests/persistent-read-probe.md",
            "tests/persistent-read-probe.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/decisions.md",
            "docs/tokio-workplan.md",
            "docs/async-workplan.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 16,
      "source": "#proposal",
      "reason": "A197 teardown contracts add census markers and reader-facing teardown documentation; pre-assign census files and affected doc pages as shared surfaces",
      "changes": [
        {
          "item": "A197",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-contract.md",
            "tests/drain-contract.sh",
            "docs/interface.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-contract.md",
            "tests/drain-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/08-service.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 17,
      "source": "#proposal",
      "reason": "A197 lands pinned-group serve-loop drain; authorize the contradicted Multi.lean claim and displaced anchor pages",
      "changes": [
        {
          "item": "A197",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-contract.md",
            "tests/drain-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/08-service.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/drain-contract.md",
            "tests/drain-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/08-service.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "LeanIn/Runtime/Multi.lean",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/decisions.md",
            "docs/design/00-glossary.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 18,
      "source": "#proposal",
      "reason": "M3I computed inlining replaces callback-family and M3 cannot-cover wording; authorize the stale doc remediation",
      "changes": [
        {
          "item": "M3I",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "tests/trace-harness-contract.md",
            "tests/machine-composition-contract.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 19,
      "source": "#proposal",
      "reason": "M3I replaces the stale finalizer future-tense comment in TracePairing; authorize the comment remediation",
      "changes": [
        {
          "item": "M3I",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "tests/trace-harness-contract.md",
            "tests/machine-composition-contract.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-inlining-contract.md",
            "tests/machine-inlining-contract.sh",
            "docs/PERFORMANCE.md",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "tests/trace-harness-contract.md",
            "tests/machine-composition-contract.md",
            "LeanIn/Test/TracePairing.lean"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 20,
      "source": "#proposal",
      "reason": "M4 machine-await in pinned bodies changes the pinned delivery boundary and docs; pre-assign census files and affected doc pages",
      "changes": [
        {
          "item": "M4",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/placement-verb-contract.md",
            "tests/placement-verb-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/placement-verb-contract.md",
            "tests/placement-verb-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 21,
      "source": "#proposal",
      "reason": "M4 adds the PinnedConn route contract; authorize cross-references in the pinning chapter and pinned-conn guide",
      "changes": [
        {
          "item": "M4",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/placement-verb-contract.md",
            "tests/placement-verb-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md"
          ],
          "to": [
            "LeanIn/Async.lean",
            "LeanIn/Async/Machine.lean",
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Task/Sync.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/machine-await-contract.md",
            "tests/machine-await-contract.sh",
            "tests/placement-verb-contract.md",
            "tests/placement-verb-contract.sh",
            "AGENTS.md",
            "docs/design/12-machine-spec.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/design/04-pinning.md",
            "docs/pinned-conn.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 22,
      "source": "#proposal",
      "reason": "M5 cutover migrates the named surface and retires race2; pre-assign reader-facing doc pages the cutover makes stale",
      "changes": [
        {
          "item": "M5",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Exe/StreamContract.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/releases/0.20.0.md",
            "AGENTS.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Exe/StreamContract.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/releases/0.20.0.md",
            "AGENTS.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "docs/design/08-service.md",
            "docs/decisions.md",
            "docs/async-workplan.md",
            "docs/tokio-workplan.md",
            "docs/PERFORMANCE.md",
            "docs/pinned-conn.md",
            "README.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 23,
      "source": "#proposal",
      "reason": "M5 deletes Pinned.race2; authorize the I/O chapter update that removes live race2 references",
      "changes": [
        {
          "item": "M5",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Exe/StreamContract.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/releases/0.20.0.md",
            "AGENTS.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "docs/design/08-service.md",
            "docs/decisions.md",
            "docs/async-workplan.md",
            "docs/tokio-workplan.md",
            "docs/PERFORMANCE.md",
            "docs/pinned-conn.md",
            "README.md"
          ],
          "to": [
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Async.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Exe/TcpClient.lean",
            "LeanIn/Exe/StreamContract.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/design/12-machine-spec.md",
            "docs/releases/0.20.0.md",
            "AGENTS.md",
            "docs/interface.md",
            "docs/async-guide.md",
            "docs/design/05-cancellation.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/04-pinning.md",
            "docs/design/08-service.md",
            "docs/decisions.md",
            "docs/async-workplan.md",
            "docs/tokio-workplan.md",
            "docs/PERFORMANCE.md",
            "docs/pinned-conn.md",
            "README.md",
            "docs/design/06-io-and-timers.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 24,
      "source": "#proposal",
      "reason": "A198 refusal audit adds test controls and reader-facing refusal documentation; pre-assign census files and affected doc pages",
      "changes": [
        {
          "item": "A198",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/decisions.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 25,
      "source": "#proposal",
      "reason": "A198 refusal-message audit changes stable-voice refusal strings; authorize the unowned UDP/SelfStdio dependents, consumer contracts and doc anchors",
      "changes": [
        {
          "item": "A198",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/decisions.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/decisions.md",
            "LeanIn/Net/Udp.lean",
            "LeanIn/Exe/SelfStdioLineDriver.lean",
            "LeanIn/Net/SelfStdio.lean",
            "tests/loop-boundary-contract.md",
            "tests/loop-boundary-contract.sh",
            "tests/run-fresh-contract.sh",
            "tests/run-fresh-carriers-contract.sh",
            "tests/self-stdio-line-contract.md",
            "tests/self-stdio-line-contract.sh",
            "tests/tcp-released-loop-contract.md",
            "tests/tcp-released-loop-contract.lean",
            "tests/tcp-released-loop-contract.sh",
            "tests/process-contract.md",
            "tests/process-contract.sh",
            "tests/uds-pinned-contract.md",
            "tests/uds-pinned-contract.sh",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/pinned-client-contract.md",
            "tests/pinned-client-contract.sh",
            "tests/parked-lane-contract.md",
            "tests/parked-lane-contract.sh",
            "tests/pinned-cross-executor-cancel-contract.md",
            "tests/pinned-cross-executor-cancel-contract.sh",
            "tests/udp-contract.md",
            "tests/udp-contract.sh",
            "tests/stop-drain-contract.sh",
            "tests/native-registration-contract.md",
            "tests/native-registration-contract.sh",
            "tests/rehome.md",
            "tests/rehome.sh",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/pinned-conn.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 26,
      "source": "#proposal",
      "reason": "A198 refusal audit shifts runtime lines and changes refusal voices; authorize the dependent prose and anchor refreshes",
      "changes": [
        {
          "item": "A198",
          "field": "ownedPaths",
          "kind": "ownership",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/decisions.md",
            "LeanIn/Net/Udp.lean",
            "LeanIn/Exe/SelfStdioLineDriver.lean",
            "LeanIn/Net/SelfStdio.lean",
            "tests/loop-boundary-contract.md",
            "tests/loop-boundary-contract.sh",
            "tests/run-fresh-contract.sh",
            "tests/run-fresh-carriers-contract.sh",
            "tests/self-stdio-line-contract.md",
            "tests/self-stdio-line-contract.sh",
            "tests/tcp-released-loop-contract.md",
            "tests/tcp-released-loop-contract.lean",
            "tests/tcp-released-loop-contract.sh",
            "tests/process-contract.md",
            "tests/process-contract.sh",
            "tests/uds-pinned-contract.md",
            "tests/uds-pinned-contract.sh",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/pinned-client-contract.md",
            "tests/pinned-client-contract.sh",
            "tests/parked-lane-contract.md",
            "tests/parked-lane-contract.sh",
            "tests/pinned-cross-executor-cancel-contract.md",
            "tests/pinned-cross-executor-cancel-contract.sh",
            "tests/udp-contract.md",
            "tests/udp-contract.sh",
            "tests/stop-drain-contract.sh",
            "tests/native-registration-contract.md",
            "tests/native-registration-contract.sh",
            "tests/rehome.md",
            "tests/rehome.sh",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/pinned-conn.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/decisions.md",
            "LeanIn/Net/Udp.lean",
            "LeanIn/Exe/SelfStdioLineDriver.lean",
            "LeanIn/Net/SelfStdio.lean",
            "tests/loop-boundary-contract.md",
            "tests/loop-boundary-contract.sh",
            "tests/run-fresh-contract.sh",
            "tests/run-fresh-carriers-contract.sh",
            "tests/self-stdio-line-contract.md",
            "tests/self-stdio-line-contract.sh",
            "tests/tcp-released-loop-contract.md",
            "tests/tcp-released-loop-contract.lean",
            "tests/tcp-released-loop-contract.sh",
            "tests/process-contract.md",
            "tests/process-contract.sh",
            "tests/uds-pinned-contract.md",
            "tests/uds-pinned-contract.sh",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/pinned-client-contract.md",
            "tests/pinned-client-contract.sh",
            "tests/parked-lane-contract.md",
            "tests/parked-lane-contract.sh",
            "tests/pinned-cross-executor-cancel-contract.md",
            "tests/pinned-cross-executor-cancel-contract.sh",
            "tests/udp-contract.md",
            "tests/udp-contract.sh",
            "tests/stop-drain-contract.sh",
            "tests/native-registration-contract.md",
            "tests/native-registration-contract.sh",
            "tests/rehome.md",
            "tests/rehome.sh",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/pinned-conn.md",
            "docs/transport.md",
            "docs/releases/0.20.0.md",
            "docs/design/00-glossary.md",
            "docs/design/01-mental-model.md",
            "docs/design/02-sharing.md",
            "docs/design/08-service.md",
            "docs/design/10-using.md",
            "docs/design/11-signals.md"
          ],
          "basis": "shared-surface"
        }
      ]
    },
    {
      "revision": 27,
      "source": "#proposal",
      "reason": "A198 updates stop-drain-contract.md alongside the stop-drain fixture for the new refusal voice",
      "changes": [
        {
          "item": "A198",
          "field": "ownedPaths",
          "kind": "scope",
          "from": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/decisions.md",
            "LeanIn/Net/Udp.lean",
            "LeanIn/Exe/SelfStdioLineDriver.lean",
            "LeanIn/Net/SelfStdio.lean",
            "tests/loop-boundary-contract.md",
            "tests/loop-boundary-contract.sh",
            "tests/run-fresh-contract.sh",
            "tests/run-fresh-carriers-contract.sh",
            "tests/self-stdio-line-contract.md",
            "tests/self-stdio-line-contract.sh",
            "tests/tcp-released-loop-contract.md",
            "tests/tcp-released-loop-contract.lean",
            "tests/tcp-released-loop-contract.sh",
            "tests/process-contract.md",
            "tests/process-contract.sh",
            "tests/uds-pinned-contract.md",
            "tests/uds-pinned-contract.sh",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/pinned-client-contract.md",
            "tests/pinned-client-contract.sh",
            "tests/parked-lane-contract.md",
            "tests/parked-lane-contract.sh",
            "tests/pinned-cross-executor-cancel-contract.md",
            "tests/pinned-cross-executor-cancel-contract.sh",
            "tests/udp-contract.md",
            "tests/udp-contract.sh",
            "tests/stop-drain-contract.sh",
            "tests/native-registration-contract.md",
            "tests/native-registration-contract.sh",
            "tests/rehome.md",
            "tests/rehome.sh",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/pinned-conn.md",
            "docs/transport.md",
            "docs/releases/0.20.0.md",
            "docs/design/00-glossary.md",
            "docs/design/01-mental-model.md",
            "docs/design/02-sharing.md",
            "docs/design/08-service.md",
            "docs/design/10-using.md",
            "docs/design/11-signals.md"
          ],
          "to": [
            "LeanIn/Runtime/Io.lean",
            "LeanIn/Runtime/Net.lean",
            "LeanIn/Runtime/Basic.lean",
            "LeanIn/Runtime/Scope.lean",
            "LeanIn/Runtime/VM.lean",
            "LeanIn/Net/Tcp.lean",
            "LeanIn/Test/Control.lean",
            "LeanIn/Exe/Controls.lean",
            "tests/refusal-message-contract.md",
            "tests/refusal-message-contract.sh",
            "tests/effect-naming-contract.md",
            "tests/effect-naming-contract.sh",
            "docs/interface.md",
            "tests/dogfood-census-contract.md",
            "tests/dogfood-census-contract.sh",
            "docs/async-guide.md",
            "docs/design/12-machine-spec.md",
            "docs/design/07-compiled-machines.md",
            "docs/design/05-cancellation.md",
            "docs/decisions.md",
            "LeanIn/Net/Udp.lean",
            "LeanIn/Exe/SelfStdioLineDriver.lean",
            "LeanIn/Net/SelfStdio.lean",
            "tests/loop-boundary-contract.md",
            "tests/loop-boundary-contract.sh",
            "tests/run-fresh-contract.sh",
            "tests/run-fresh-carriers-contract.sh",
            "tests/self-stdio-line-contract.md",
            "tests/self-stdio-line-contract.sh",
            "tests/tcp-released-loop-contract.md",
            "tests/tcp-released-loop-contract.lean",
            "tests/tcp-released-loop-contract.sh",
            "tests/process-contract.md",
            "tests/process-contract.sh",
            "tests/uds-pinned-contract.md",
            "tests/uds-pinned-contract.sh",
            "tests/tcp-client-contract.md",
            "tests/tcp-client-contract.sh",
            "tests/pinned-client-contract.md",
            "tests/pinned-client-contract.sh",
            "tests/parked-lane-contract.md",
            "tests/parked-lane-contract.sh",
            "tests/pinned-cross-executor-cancel-contract.md",
            "tests/pinned-cross-executor-cancel-contract.sh",
            "tests/udp-contract.md",
            "tests/udp-contract.sh",
            "tests/stop-drain-contract.md",
            "tests/stop-drain-contract.sh",
            "tests/native-registration-contract.md",
            "tests/native-registration-contract.sh",
            "tests/rehome.md",
            "tests/rehome.sh",
            "docs/design/04-pinning.md",
            "docs/design/06-io-and-timers.md",
            "docs/pinned-conn.md",
            "docs/transport.md",
            "docs/releases/0.20.0.md",
            "docs/design/00-glossary.md",
            "docs/design/01-mental-model.md",
            "docs/design/02-sharing.md",
            "docs/design/08-service.md",
            "docs/design/10-using.md",
            "docs/design/11-signals.md"
          ]
        }
      ]
    }
  ],
  "collector": "dag/0.20.0",
  "base": "bcaa4dd3095252827f105729a0173989d70dfbae",
  "merge": "merge",
  "delivery": "branch",
  "ci": "advisory",
  "gate": "nix develop -c lake build",
  "interfaces": [
    {
      "id": "ORACLE",
      "name": "trace-pairing record and pair oracle",
      "owner": "M1",
      "surface": [
        "LeanIn/Test/TracePairing.lean",
        "LeanIn/Exe/TracePairing.lean",
        "tests/trace-harness-contract.md",
        "tests/trace-harness-contract.sh"
      ]
    },
    {
      "id": "MACRO",
      "name": "async def macro declaration surface",
      "owner": "VIS",
      "surface": [
        "LeanIn/Async.lean"
      ]
    },
    {
      "id": "CHANNEL",
      "name": "compiled raise and abort channel contract",
      "owner": "M2",
      "surface": [
        "LeanIn/Async/Machine.lean",
        "tests/vm-errors-contract.md",
        "tests/vm-errors-contract.sh"
      ]
    },
    {
      "id": "MACHINE",
      "name": "composed machine emission contract",
      "owner": "M3C",
      "surface": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean"
      ]
    },
    {
      "id": "DELIVERY",
      "name": "pinned owner-lane delivery boundary",
      "owner": "M4",
      "surface": [
        "LeanIn/Async.lean",
        "LeanIn/Runtime/Io.lean"
      ]
    },
    {
      "id": "ATTACH",
      "name": "parked-lane attach loop interface",
      "owner": "A195",
      "surface": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Async/Service.lean"
      ]
    },
    {
      "id": "TEARDOWN",
      "name": "episode drain combinator",
      "owner": "DRAIN",
      "surface": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Scope.lean"
      ]
    },
    {
      "id": "SELECT",
      "name": "native heterogeneous select and persistent-read probe",
      "owner": "A170",
      "surface": [
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Task/Basic.lean"
      ]
    }
  ],
  "settlements": [],
  "items": [
    {
      "id": "M1",
      "title": "M1: reference-CPS pairing oracle closure",
      "outcome": "The trace-pairing harness pairs every machine emission shape that M2–M4 exercise against a hand-written reference CPS form of the same body, with byte-identical traces and equal arm counts; the reference forms and paired records cover the linear, result-bearing, try/catch, machine-call, spawn-await, finalizer and timer shapes the migration uses.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Test/TracePairing.lean",
        "LeanIn/Exe/TracePairing.lean",
        "tests/trace-harness-contract.md",
        "tests/trace-harness-contract.sh",
        "tests/trace-harness/records",
        "lakefile.lean",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "AGENTS.md",
        "docs/design/12-machine-spec.md"
      ],
      "overlap": "advisory",
      "overlapNote": "TracePairing.lean and lakefile.lean are shared with the compiler chain; the oracle lands first.",
      "order": 1,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/trace-harness-contract.sh TH1–TH6 and DC1 green",
        "paired records for the machine-spec shapes with equal arm counts",
        "the contract page states which shapes the oracle covers and which it cannot"
      ],
      "commit": "machine: close the reference-CPS pairing oracle"
    },
    {
      "id": "VIS",
      "title": "macro: the async def visibility-modifier fix",
      "outcome": "An `async def` declaration carrying a visibility modifier compiles as that modifier rather than being rejected or misread; a contract pins the declaration form and its visibility behavior.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/visibility-modifier-contract.md",
        "tests/visibility-modifier-contract.sh",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/12-machine-spec.md",
        "LeanIn/Async/Machine.lean"
      ],
      "overlap": "advisory",
      "overlapNote": "LeanIn/Async.lean and Control.lean are shared with the compiler chain; this small macro fix lands before M2.",
      "order": 2,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/visibility-modifier-contract.sh: a visibility-modifier async def compiles and runs",
        "red-before-green observation against the pre-fix macro"
      ],
      "commit": "macro: accept visibility modifiers on async def"
    },
    {
      "id": "A195",
      "title": "runtime: parked-lane attach for long-lived pinned loops (#195)",
      "outcome": "The owner creates a bounded per-lane mailbox home and hands it to a lane whose loop parks across many wake cycles with a typed exit, re-arming on the same lane while preserving one-read-at-a-time and captured-route owner exclusivity; the primitive is hostable from a Task/IO owner loop over a PinnedClient-class handle, not only from inside a Pinned body, and its design states the Pinned-context versus Task/IO-carrier boundary now that the machine spec direction is fixed.",
      "dependsOn": [],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Async/Service.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/parked-lane-contract.md",
        "tests/parked-lane-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh"
      ],
      "overlap": "advisory",
      "overlapNote": "Runtime/Net.lean, Runtime/Io.lean, Control.lean and interface.md are shared with the runtime and delivery items; attach lands before its consumers.",
      "order": 3,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/parked-lane-contract.sh: repeated park, execute, return, re-arm and typed exit on one lane",
        "one-read-at-a-time and captured-route owner checks",
        "tests/placement-verb-contract.sh PV1–PV4 green"
      ],
      "commit": "runtime: add parked-lane attach for pinned loops"
    },
    {
      "id": "M2",
      "title": "M2: preserve raises and abort across lowering",
      "outcome": "Compiled try/catch lowering preserves typed raises across handler selection, rethrow and close-tail terminality against the reference CPS oracle; the seven channel-matrix cases carry their recorded status and owning milestone; an internal abort destination distinct from CompletionOf.fail is decided and carried with the waiting state so it survives suspension to cleanup; the absent native abort source and observer are recorded with M3A and #204 owning the first acceptance case.",
      "dependsOn": [
        "M1",
        "VIS"
      ],
      "consumes": [
        "ORACLE",
        "MACRO"
      ],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/vm-errors-contract.md",
        "tests/vm-errors-contract.sh",
        "AGENTS.md",
        "docs/design/12-machine-spec.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md",
        "tests/trace-harness-contract.md"
      ],
      "overlap": "advisory",
      "overlapNote": "LeanIn/Async.lean and Control.lean are shared with the compiler chain and runtime controls; M2 follows M1.",
      "order": 4,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/vm-errors-contract.sh VE3, VE6 and VE7 green",
        "compiled-versus-reference raise pairing for handler selection, rethrow and close-tail terminality",
        "channel matrix statuses recorded for all seven cases against their cited contracts"
      ],
      "commit": "machine: preserve typed raises and decide the abort route"
    },
    {
      "id": "A189",
      "title": "runtime: general cancellation of a running handler (#189)",
      "outcome": "Machine-level cancellation spans suspensions and settles a parked handler through its cancellation path from outside stop; cancellation-versus-settlement ordering, exactly-once settlement and counted cleanup hold, with terminal close-tail throws and abort unchanged; the typed exit composes with parked-lane attach.",
      "dependsOn": [
        "A195"
      ],
      "consumes": [
        "ATTACH"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Scope.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Task/Sync.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/cancel-handler-contract.md",
        "tests/cancel-handler-contract.sh",
        "tests/cancel-finalizer-contract.md",
        "tests/cancel-finalizer-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/05-cancellation.md",
        "docs/async-workplan.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Runtime/Scope.lean, Runtime/Io.lean, Task/Basic.lean and Control.lean are shared with the teardown, select and delivery items; cancellation lands after attach.",
      "order": 5,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/cancel-handler-contract.sh: a handler parked on each suspension form settles through cancellation once",
        "CF4, CF7a, CF9b, CF9c and CF9f and stop-drain-contract.sh green",
        "typed exit from A195 carries the cancellation settlement"
      ],
      "commit": "runtime: cancel a running handler across suspensions"
    },
    {
      "id": "M3C",
      "title": "M3: completion-callback bodies compile as machine entries",
      "outcome": "Completion-callback bodies compile to their own machine entries, starting with a Process.reap-shaped callback; captured free variables become threaded parameters in state 0; a callback shares the enclosing machine family's raise type and a differing raise type is refused; a direct continuation carries no fresh CompletionOf cell; the pairing oracle shows byte-identical traces and equal arm counts against the reference CPS form.",
      "dependsOn": [
        "M2"
      ],
      "consumes": [
        "ORACLE",
        "CHANNEL"
      ],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Async/Op.lean",
        "LeanIn/Async/StdAsync.lean",
        "LeanIn/Net/Process.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/machine-composition-contract.md",
        "tests/machine-composition-contract.sh",
        "tests/machine-composition",
        "AGENTS.md",
        "docs/design/12-machine-spec.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md"
      ],
      "overlap": "advisory",
      "overlapNote": "LeanIn/Async.lean, Process.lean and Control.lean are shared with the compiler chain; composition follows M2.",
      "order": 6,
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "tests/machine-composition-contract.sh green",
        "byte-identical traces and equal arm counts against the reference CPS form",
        "a callback with a different raise type is refused",
        "Process and vm-errors contracts green"
      ],
      "commit": "machine: compile completion callbacks as machine entries"
    },
    {
      "id": "DRAIN",
      "title": "runtime: episode drain combinator",
      "outcome": "A public drain combinator stops accepting new work, lets accepted work settle or cancels it under an explicit timeout policy, then closes, with exactly-once counted settlement and no lost accepted item; it composes with parked-lane attach and handler cancellation.",
      "dependsOn": [
        "A195",
        "A189"
      ],
      "consumes": [
        "ATTACH"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Scope.lean",
        "LeanIn/Async/Service.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/drain-combinator-contract.md",
        "tests/drain-combinator-contract.sh",
        "docs/interface.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/async-guide.md",
        "docs/design/05-cancellation.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/08-service.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Runtime/Io.lean, Scope.lean, Service.lean and Control.lean are shared with cancellation, teardown and delivery; drain follows cancellation.",
      "order": 7,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/drain-combinator-contract.sh: stop-accept, cancel-or-complete timeout policy and close with counted settlements",
        "refusal and abort paths settle exactly once as named"
      ],
      "commit": "runtime: add the episode drain combinator"
    },
    {
      "id": "M3A",
      "title": "M3: native compiled abort source, observer and acceptance case (#204)",
      "outcome": "A compiled generated parent and suspending child with ε = IO.Error distinguish an ordinary raise from a native transport abort: the typed handler runs once on ordinary raise and never on abort; the designated observer sees the scripted recovery result on raise and the original abort reason on abort; registered cleanup with a successful finalizer runs once before settlement on ready and parked paths.",
      "dependsOn": [
        "M3C"
      ],
      "consumes": [
        "MACHINE",
        "CHANNEL",
        "ORACLE"
      ],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Async/Op.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/vm-errors-contract.md",
        "tests/vm-errors-contract.sh",
        "tests/native-abort-contract.md",
        "tests/native-abort-contract.sh",
        "AGENTS.md",
        "docs/design/12-machine-spec.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md"
      ],
      "overlap": "advisory",
      "overlapNote": "LeanIn/Async.lean and runtime delivery files are shared with the compiler and runtime chains; the native abort case follows composition.",
      "order": 8,
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "tests/native-abort-contract.sh: ready and parked ordinary-raise versus native-abort observations (#204)",
        "the emitted lowering distinguishes the internal abort destination from CompletionOf.fail",
        "tests/vm-errors-contract.sh green"
      ],
      "commit": "machine: preserve native transport abort across compiled calls"
    },
    {
      "id": "A197",
      "title": "runtime: guaranteed-lossless drain for pinned-group serve loops (#197)",
      "outcome": "Pinned-group serve loops close through the drain combinator so every accepted item is fully served or explicitly refused before release; reservation counting and the rehome-delivery gate drain without loss under the counted-cleanup protocol, for the sc-http-lean pinned-group teardown case.",
      "dependsOn": [
        "DRAIN"
      ],
      "consumes": [
        "ATTACH",
        "TEARDOWN"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/drain-contract.md",
        "tests/drain-contract.sh",
        "docs/interface.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/async-guide.md",
        "docs/design/05-cancellation.md",
        "docs/design/08-service.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "LeanIn/Runtime/Multi.lean",
        "docs/design/04-pinning.md",
        "docs/design/06-io-and-timers.md",
        "docs/decisions.md",
        "docs/design/00-glossary.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Runtime/Net.lean, Net/Tcp.lean, Control.lean and interface.md are shared with attach and select; pinned-group drain follows the combinator.",
      "order": 9,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/drain-contract.sh: accepted items settle exactly once and explicitly refused items are counted",
        "stop-drain-contract.sh and the rehome-delivery gate contracts green"
      ],
      "commit": "runtime: drain pinned-group serve loops without loss"
    },
    {
      "id": "M3I",
      "title": "M3: computed inlining policy, graph and measured merge bound",
      "outcome": "Computed inlining defines its analysis graph before policy (compiler-created local callbacks with known uses, exported roots kept, counted unit stated); the graph's prediction for the Process.reap-shaped two-wrapper control is reported before code size and runtime cost judge the policy; a merge bound is applied only when the measured evidence supports it; the capture-lifetime test compares a large capture used only before a suspension against a recursion control.",
      "dependsOn": [
        "M3A"
      ],
      "consumes": [
        "MACHINE",
        "ORACLE"
      ],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/machine-inlining-contract.md",
        "tests/machine-inlining-contract.sh",
        "docs/PERFORMANCE.md",
        "AGENTS.md",
        "docs/design/12-machine-spec.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md",
        "tests/trace-harness-contract.md",
        "tests/machine-composition-contract.md",
        "LeanIn/Test/TracePairing.lean"
      ],
      "overlap": "advisory",
      "overlapNote": "LeanIn/Async.lean and Control.lean are shared with the compiler chain; inlining follows the native abort case.",
      "order": 10,
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "tests/machine-inlining-contract.sh green",
        "the defined graph and its prediction are recorded before the measurement",
        "merge bound and capture-lifetime results recorded with commit and command"
      ],
      "commit": "machine: compute inlining from the defined graph"
    },
    {
      "id": "A170",
      "title": "select: persistent-read probe and native heterogeneous select (#170)",
      "outcome": "The persistent-read probe measures live payloads and waiters at quiescent checkpoints before the read resolves and clears the replacement API against the bounded-waiter rule; native heterogeneous select over cells and timer-as-effect retires loser registrations atomically at winner selection while preserving the homogeneous select-cancels-nothing contract for the nats-lean three-arm and sc-http-lean idle-reaping cases.",
      "dependsOn": [
        "A195",
        "A189"
      ],
      "consumes": [
        "ATTACH"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Task/Basic.lean",
        "LeanIn/Task/Select.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/select-contract.md",
        "tests/select-contract.sh",
        "tests/persistent-read-probe.md",
        "tests/persistent-read-probe.sh",
        "docs/interface.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/async-guide.md",
        "docs/design/05-cancellation.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/decisions.md",
        "docs/tokio-workplan.md",
        "docs/async-workplan.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Runtime/VM.lean, Task/Basic.lean, Runtime/Net.lean and Control.lean are shared with cancellation, drain and delivery; select follows attach.",
      "order": 11,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/persistent-read-probe.sh: live-payload and waiter measurements with affirmative control before resolution",
        "tests/select-contract.sh: three-arm select and timer-as-effect cases, homogeneous select unchanged",
        "executor-contract selection cases green"
      ],
      "commit": "runtime: add native heterogeneous select and persistent-read probe"
    },
    {
      "id": "M4",
      "title": "M4: machine-await in pinned bodies and owner-lane delivery",
      "outcome": "Machine-await in pinned bodies delivers the first user-visible effect of a resumed pinned caller, including entry to a typed failure handler and cleanup registration, on the owner lane while internal delivery work and child callbacks may run on the completing carrier; a refused delivery settles once through the awaiting scope's stop/abort path; boundary-table rows are verified with recorded firing workers and owner-action counts; a focused stop case aborts a machine parked on an await inside a pinned body through the pinned stop protocol without loss or double settlement.",
      "dependsOn": [
        "M3I"
      ],
      "consumes": [
        "MACHINE",
        "CHANNEL",
        "ORACLE"
      ],
      "ownedPaths": [
        "LeanIn/Async.lean",
        "LeanIn/Async/Machine.lean",
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Scope.lean",
        "LeanIn/Task/Sync.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/machine-await-contract.md",
        "tests/machine-await-contract.sh",
        "tests/placement-verb-contract.md",
        "tests/placement-verb-contract.sh",
        "AGENTS.md",
        "docs/design/12-machine-spec.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/05-cancellation.md",
        "docs/design/04-pinning.md",
        "docs/pinned-conn.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Compiler and runtime delivery files are shared with the machine and runtime chains; the pinned delivery change follows the compiler chain.",
      "order": 12,
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "tests/machine-await-contract.sh: boundary-table rows with recorded firing workers and owner-action counts",
        "the pinned probe is green and the pin-during-machine-await stop case is green",
        "tests/placement-verb-contract.sh PV1–PV4 and cancellation contracts green"
      ],
      "commit": "runtime: land machine-await delivery on the pinned owner lane"
    },
    {
      "id": "M5",
      "title": "M5: migrated-surface cutover and race2 retirement",
      "outcome": "The named surface migrates to the machine target, the transitional Pinned.race2 convenience and its call sites are deleted, and the dogfood census is read over the migrated-surface subset with per-file arms and recorded reasons for deliberately resident CPS programs kept; the replacement API has been cleared by the persistent-read probe in #170.",
      "dependsOn": [
        "M4",
        "A170"
      ],
      "consumes": [
        "MACHINE",
        "CHANNEL",
        "DELIVERY",
        "SELECT",
        "ORACLE"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Async.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Exe/TcpClient.lean",
        "LeanIn/Exe/StreamContract.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/tcp-client-contract.md",
        "tests/tcp-client-contract.sh",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/design/12-machine-spec.md",
        "docs/releases/0.20.0.md",
        "AGENTS.md",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/05-cancellation.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/04-pinning.md",
        "docs/design/08-service.md",
        "docs/decisions.md",
        "docs/async-workplan.md",
        "docs/tokio-workplan.md",
        "docs/PERFORMANCE.md",
        "docs/pinned-conn.md",
        "README.md",
        "docs/design/06-io-and-timers.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Runtime/Net.lean, Async.lean, Runtime/VM.lean and Control.lean are shared with the machine and runtime chains; the cutover lands after M4 and select.",
      "order": 13,
      "profile": "Assurance",
      "workflow": "build-first",
      "evidence": [
        "dogfood census re-pinned over the migrated surface with its affirmative controls",
        "no Pinned.race2 definition or call site remains; tcp-client-contract.sh adjusted or retired with the reason recorded",
        "full gate and the affected contract fixtures green on the collector"
      ],
      "commit": "machine: complete the migrated-surface cutover"
    },
    {
      "id": "A198",
      "title": "runtime: refusal-message audit for pinned and entry forms (#198)",
      "outcome": "Every refusal on the pinned connect/spawn/placeOn family, adoption entries, entry-form refusals and bounded-route deliveries states what was attempted, the missing capability or shape, and the supported alternative; stable-voice messages change with their contracts and a same-run contrast with the old voice.",
      "dependsOn": [
        "M5",
        "A197",
        "A170"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Io.lean",
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Basic.lean",
        "LeanIn/Runtime/Scope.lean",
        "LeanIn/Runtime/VM.lean",
        "LeanIn/Net/Tcp.lean",
        "LeanIn/Test/Control.lean",
        "LeanIn/Exe/Controls.lean",
        "tests/refusal-message-contract.md",
        "tests/refusal-message-contract.sh",
        "tests/effect-naming-contract.md",
        "tests/effect-naming-contract.sh",
        "docs/interface.md",
        "tests/dogfood-census-contract.md",
        "tests/dogfood-census-contract.sh",
        "docs/async-guide.md",
        "docs/design/12-machine-spec.md",
        "docs/design/07-compiled-machines.md",
        "docs/design/05-cancellation.md",
        "docs/decisions.md",
        "LeanIn/Net/Udp.lean",
        "LeanIn/Exe/SelfStdioLineDriver.lean",
        "LeanIn/Net/SelfStdio.lean",
        "tests/loop-boundary-contract.md",
        "tests/loop-boundary-contract.sh",
        "tests/run-fresh-contract.sh",
        "tests/run-fresh-carriers-contract.sh",
        "tests/self-stdio-line-contract.md",
        "tests/self-stdio-line-contract.sh",
        "tests/tcp-released-loop-contract.md",
        "tests/tcp-released-loop-contract.lean",
        "tests/tcp-released-loop-contract.sh",
        "tests/process-contract.md",
        "tests/process-contract.sh",
        "tests/uds-pinned-contract.md",
        "tests/uds-pinned-contract.sh",
        "tests/tcp-client-contract.md",
        "tests/tcp-client-contract.sh",
        "tests/pinned-client-contract.md",
        "tests/pinned-client-contract.sh",
        "tests/parked-lane-contract.md",
        "tests/parked-lane-contract.sh",
        "tests/pinned-cross-executor-cancel-contract.md",
        "tests/pinned-cross-executor-cancel-contract.sh",
        "tests/udp-contract.md",
        "tests/udp-contract.sh",
        "tests/stop-drain-contract.md",
        "tests/stop-drain-contract.sh",
        "tests/native-registration-contract.md",
        "tests/native-registration-contract.sh",
        "tests/rehome.md",
        "tests/rehome.sh",
        "docs/design/04-pinning.md",
        "docs/design/06-io-and-timers.md",
        "docs/pinned-conn.md",
        "docs/transport.md",
        "docs/releases/0.20.0.md",
        "docs/design/00-glossary.md",
        "docs/design/01-mental-model.md",
        "docs/design/02-sharing.md",
        "docs/design/08-service.md",
        "docs/design/10-using.md",
        "docs/design/11-signals.md"
      ],
      "overlap": "advisory",
      "overlapNote": "Refusal messages live across runtime and control files shared with the runtime and machine chains; the audit lands on the final surface.",
      "order": 14,
      "profile": "Standard",
      "workflow": "build-first",
      "evidence": [
        "tests/refusal-message-contract.sh: the c5 missing-ownerStop case and the message table with same-run old-voice contrast",
        "tests/effect-naming-contract.sh EN1 and EN2 green",
        "affected contract strings updated together with the messages"
      ],
      "commit": "runtime: name the missing capability in refusals"
    },
    {
      "id": "DOC",
      "title": "docs: connectPinned firing-lane keying and runtime diagnosability contracts",
      "outcome": "The connectPinned docstring states that placement is keyed to the lane executing the call and composable with placeOn; the refusal-message contract and the loser-cell, wake-cell and Join contracts are documented on the runtime delivery pages as implemented.",
      "dependsOn": [
        "A198"
      ],
      "ownedPaths": [
        "LeanIn/Runtime/Net.lean",
        "LeanIn/Runtime/Io.lean",
        "docs/interface.md",
        "docs/async-guide.md",
        "docs/design/06-io-and-timers.md"
      ],
      "overlap": "advisory",
      "overlapNote": "The docstring and pages sit beside the runtime files changed by the audit; documentation lands after the messages settle.",
      "order": 15,
      "profile": "Focused",
      "workflow": "build-first",
      "evidence": [
        "connectPinned docstring states the firing-lane keying and placeOn composition",
        "refusal, loser-cell, wake-cell and Join contracts stated on the delivery pages",
        "changed links and anchors verified"
      ],
      "commit": "docs: state connectPinned lane keying and delivery contracts"
    }
  ]
}
```
