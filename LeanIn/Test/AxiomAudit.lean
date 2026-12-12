import Lean
import Lean.Util.CollectAxioms
import LeanIn.Model.Cancel
import LeanIn.Model.Cell
import LeanIn.Model.OwnerLifetime
import LeanIn.Model.Ordering

/-!
# The compile-failing axiom audit for the four model modules

`#assert_core_axioms` resolves each name in the manifest below as a theorem declaration, collects the
transitive axioms that theorem's proof depends on, and fails elaboration when any axiom lies outside
`{propext, Classical.choice, Quot.sound}`. A failing theorem is named together with the offending axiom,
and a name that resolves to an unknown constant, a non-theorem declaration, or a duplicate is rejected
rather than passed over.

The manifest is the source inventory: one fully qualified name for every `theorem` declaration written in
`LeanIn/Model/Cancel.lean`, `Cell.lean`, `OwnerLifetime.lean` and `Ordering.lean`. It is listed explicitly
rather than swept from the environment because the environment also holds imported declarations and
hundreds of compiler-generated theorem auxiliaries, whose count depends on import shape; a sweep would not
be an audit of this source. `Credit.*` names occur in both `Cell` and `OwnerLifetime`, so names are fully
qualified throughout. A source theorem added without a manifest line is caught by the wrapper's
name-and-count comparison, and a stale manifest line is caught here as an unknown constant.

`LeanIn/Test` lies outside the Lake library globs, so this check is not part of the default `lake build`.
The wrapper `LeanIn/Test/axiom-audit.sh` compares this manifest with the four source files, compiles the
check below, and seeds a temporary forbidden dependency to confirm the audit fails by naming the theorem
and the axiom. It is invoked explicitly, after the model modules are built:

```
nix develop -c bash LeanIn/Test/axiom-audit.sh
```
-/

open Lean Elab Command

/-- The three axioms a model proof may depend on. All three are Lean's own rather than declarations in
this repository; any other axiom, including `sorryAx`, fails the audit. -/
def permittedAxioms : NameSet :=
  NameSet.ofList [``propext, ``Classical.choice, ``Quot.sound]

/-- Audit the listed theorem declarations against `permittedAxioms`. -/
syntax "#assert_core_axioms" (ppSpace colGt ident)+ : command

elab_rules : command
  | `(#assert_core_axioms $ids:ident*) => do
    let env ← getEnv
    let mut seen : NameSet := NameSet.empty
    let mut failures : Nat := 0
    for id in ids do
      let name := id.getId
      if seen.contains name then
        failures := failures + 1
        logError m!"#assert_core_axioms: duplicate theorem name {name}"
      else
        seen := seen.insert name
        match env.find? name with
        | none =>
          failures := failures + 1
          logError m!"#assert_core_axioms: unknown theorem {name}"
        | some (.thmInfo _) =>
          let axs ← liftCoreM (Lean.collectAxioms name)
          let bad := axs.filter (fun ax => !permittedAxioms.contains ax)
          let axList := axs.toList.map (fun ax => ax.toString)
          if bad.isEmpty then
            logInfo m!"axiom-audit: PASS {name} [{String.intercalate ", " axList}]"
          else
            failures := failures + 1
            logInfo m!"axiom-audit: FAIL {name} [{String.intercalate ", " axList}]"
            for ax in bad.toList do
              logError m!"theorem {name} depends on disallowed axiom {ax.toString}"
        | some _ =>
          failures := failures + 1
          logError m!"#assert_core_axioms: {name} is not a theorem declaration"
    if failures > 0 then
      throwError m!"axiom audit: {failures} of {ids.size} entries failed"
    else
      logInfo m!"axiom-audit: {ids.size} theorems checked, no axiom outside \
        {String.intercalate ", " ["propext", "Classical.choice", "Quot.sound"]}"

-- BEGIN axiom-audit manifest
#assert_core_axioms
  LeanIn.Model.pending_conservation
  LeanIn.Model.reachable_of_run
  LeanIn.Model.pending_conservation_witness
  LeanIn.Model.accept_slot_before_registration_rejected
  LeanIn.Model.detached_finalizer_preserves_task
  LeanIn.Model.detached_finalizer_after_settlement_witness
  LeanIn.Model.t1_accept_slot_without_registration_rejected
  LeanIn.Model.t2_duplicate_account_suffix_unreachable
  LeanIn.Model.t2_account_outcome_second_rejected
  LeanIn.Model.t2_account_outcome_first_accepted
  LeanIn.Model.t3_accept_slot_after_settlement_rejected
  LeanIn.Model.t4_alias_prefix_unreachable
  LeanIn.Model.receipt_recording_is_unowned
  LeanIn.Model.publish_requires_owner
  LeanIn.Model.ordinary_poll_is_ok
  LeanIn.Model.close_registration_no_gap
  LeanIn.Model.accounted_step
  LeanIn.Model.receipt_lookup_map
  LeanIn.Model.Receipt_map
  LeanIn.Model.find_of_Receipt_ne_absent
  LeanIn.Model.lookupOutcome_eq_some_of_forall
  LeanIn.Model.receipt_claim_ownership
  LeanIn.Model.receipt_cancel_adoption
  LeanIn.Model.publication_reports_exact_owner_outcome
  LeanIn.Model.registered_ids_persist
  LeanIn.Model.mem_erase_of_ne_clean
  LeanIn.Model.core_step
  LeanIn.Model.core_inv
  LeanIn.Model.accepted_slot_accounting
  LeanIn.Model.take_cleanups_captures_counts_and_closes
  LeanIn.Model.take_cleanups_captures_late_receipt
  LeanIn.Model.pre_take_inv
  LeanIn.Model.pre_take_captured_inv
  LeanIn.Model.late_receipt_terminal_accounted_once
  LeanIn.Model.cancelled_settlement_waits
  LeanIn.Model.published_phase
  LeanIn.Model.cancelled_ok_is_terminal
  LeanIn.Model.cancelled_poll_parks_before_terminal
  LeanIn.Model.ExpectedBatchResult_congr
  LeanIn.Model.ExpectedBatchResult_frame
  LeanIn.Model.expected_record_unowned
  LeanIn.Model.published_expected_inv
  LeanIn.Model.published_batch_is_current
  LeanIn.Model.cancelled_poll_reports_owner_result
  LeanIn.Model.observer_and_cell_order
  LeanIn.Model.cancelled_cell_keeps_cause
  LeanIn.Model.publication_has_one_owner
  LeanIn.Model.trace1_ordinary_completion_late_cancel_witness
  LeanIn.Model.trace2_unowned_failure_adoption_witness
  LeanIn.Model.trace3_unowned_success_adoption_witness
  LeanIn.Model.trace4_late_failure_receipt_witness
  LeanIn.Model.trace4_late_success_receipt_witness
  LeanIn.Model.trace6_nested_adoption_outer_pending_witness
  LeanIn.Model.trace7_empty_batch_pre_take_poll_witness
  LeanIn.Model.trace8_nonempty_batch_poll_witness
  LeanIn.Model.trace9_uncancelled_ordinary_poll_witness
  LeanIn.Model.trace11_foreign_caller_owner_labels_witness
  LeanIn.Model.trace12_start_account_once_witness
  LeanIn.Model.trace13_empty_batch_ok_witness
  LeanIn.Model.trace15_phase_observer_cell_order_witness
  LeanIn.Model.trace16_take_close_registration_no_gap_witness
  LeanIn.Model.t4_registered_id_rejected_after_close_with_fresh_control
  LeanIn.Model.Cell.Credit.sound_empty
  LeanIn.Model.Cell.Credit.sound_retain
  LeanIn.Model.Cell.Credit.sound_drop
  LeanIn.Model.Cell.Credit.count_pos
  LeanIn.Model.Cell.Credit.count_drop_add_one
  LeanIn.Model.Cell.init_inv
  LeanIn.Model.Cell.step_preserves_inv
  LeanIn.Model.Cell.trace_invariant
  LeanIn.Model.Cell.reachable_invariant
  LeanIn.Model.Cell.publication_permanent
  LeanIn.Model.Cell.refused_compare_exchange_keeps_winner
  LeanIn.Model.Cell.early_read_is_none_and_creates_no_reader
  LeanIn.Model.Cell.live_borrow_blocks_finalization
  LeanIn.Model.Cell.finalization_preserves_descriptor_readers
  LeanIn.Model.Cell.reader_release_decrements_one
  LeanIn.Model.Cell.spent_reader_cannot_be_released_again
  LeanIn.Model.Cell.reader_outlives_socket_close_and_finalization
  LeanIn.Model.Cell.losing_cas_witness
  LeanIn.Model.Cell.empty_read_live_borrow_witness
  LeanIn.Model.OwnerLifetime.Credit.sound_empty
  LeanIn.Model.OwnerLifetime.Credit.sound_retain
  LeanIn.Model.OwnerLifetime.Credit.sound_drop
  LeanIn.Model.OwnerLifetime.Credit.count_pos
  LeanIn.Model.OwnerLifetime.Credit.count_drop_add_one
  LeanIn.Model.OwnerLifetime.init_inv
  LeanIn.Model.OwnerLifetime.step_preserves_inv
  LeanIn.Model.OwnerLifetime.trace_invariant
  LeanIn.Model.OwnerLifetime.reachable_invariant
  LeanIn.Model.OwnerLifetime.bound_entry_refuses_off_owner_seal
  LeanIn.Model.OwnerLifetime.sealed_entry_refuses_later_publication
  LeanIn.Model.OwnerLifetime.admitted_use_blocks_drain
  LeanIn.Model.OwnerLifetime.drain_excludes_exact_record_credit
  LeanIn.Model.OwnerLifetime.retryable_partial_teardown_reopens_without_debit
  LeanIn.Model.OwnerLifetime.retry_clears_seal_and_preserves_credits
  LeanIn.Model.OwnerLifetime.retry_reopens_admission_witness
  LeanIn.Model.OwnerLifetime.removal_requires_loop_retirement_and_quiescence
  LeanIn.Model.OwnerLifetime.live_callback_blocks_removal
  LeanIn.Model.OwnerLifetime.model_callback_release_refused_after_loop_retirement
  LeanIn.Model.OwnerLifetime.use_release_decrements_one
  LeanIn.Model.OwnerLifetime.callback_release_decrements_one
  LeanIn.Model.OwnerLifetime.record_credit_release_follows_removal
  LeanIn.Model.OwnerLifetime.released_record_credit_cannot_be_released_twice
  LeanIn.Model.OwnerLifetime.admitted_call_then_free
  LeanIn.Model.OwnerLifetime.residual_callback_after_loop_is_fail_closed
  LeanIn.Model.OwnerLifetime.unbound_free_without_publication
  LeanIn.Model.OwnerLifetime.bind_vs_seal_witness
  LeanIn.Model.OwnerLifetime.admitted_use_blocks_drain_witness
  LeanIn.Model.OwnerLifetime.exact_credit_release_witness
  LeanIn.Model.OwnerLifetime.spent_use_cannot_be_released_again
  LeanIn.Model.OwnerLifetime.spent_callback_cannot_be_released_again
  LeanIn.Model.Ordering.foreign_push_keeps_ticket_queued_ready_or_resolved
  LeanIn.Model.Ordering.readiness_refuses_park
  LeanIn.Model.Ordering.owner_push_does_not_foreign_wake
  LeanIn.Model.Ordering.resolved_loser_cannot_enqueue
  LeanIn.Model.Ordering.losing_claimant_cannot_enqueue
  LeanIn.Model.Ordering.both_enqueue_park_orders
  LeanIn.Model.Ordering.routed_foreign_push_keeps_descriptor_credit
  LeanIn.Model.Ordering.release_acquire_orders_each_field
  LeanIn.Model.Ordering.removing_cross_thread_edge_allows_mixed_fields
  LeanIn.Model.Ordering.resolved_loser_witness
  LeanIn.Model.Ordering.losing_claimant_witness
  LeanIn.Model.Ordering.release_acquire_field_witness
  LeanIn.Model.Ordering.routed_foreign_push_live_reader_witness
  LeanIn.Model.Ordering.owner_push_take_fifo_step
  LeanIn.Model.Ordering.Pinned.foreign_push_take_fifo_step
  LeanIn.Model.Ordering.Pinned.cross_producer_reordering_witness
-- END axiom-audit manifest
