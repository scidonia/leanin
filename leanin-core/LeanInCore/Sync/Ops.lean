module

public import Std

public section
/-!
# Core synchronisation operation contract

A small, policy-free callback contract over a cancellation token: the three observations the native sync-core
slow paths need (`isSet`, `watch`, `unwatch`), the generic lock-time park outcome, and a generic watcher helper.
Retry construction, route selection, owner-stop registration, settlement arbitration, close/drain handling and
the wait group stay with the caller that supplies the port. No callback or continuation runs while a native
core lock is held.
-/

namespace LeanInCore.Sync

/-- The cancellation observations a parking operation needs: a flag read, a one-shot watch registration run when
the token is set, and a watch retirement. `watch` runs its action synchronously and answers `none` when the
token is already set or cancellation observed the registration before it was published; otherwise it answers
`some id` for that registration. -/
structure CancelPort where
  /-- Acquire read of the cancellation flag. -/
  isSet : BaseIO Bool
  /-- Register a one-shot action for cancellation; `none` means the action ran synchronously. -/
  watch : IO Unit → IO (Option Nat)
  /-- Retire a watch registration previously returned by `watch`. -/
  unwatch : Nat → IO Unit

/-- What a parking operation's final lock-time check decided. -/
inductive ParkOutcome where
  | served
  | cancelled
  | parked

deriving BEq, Repr

/-- Register a cancellation watcher for a native-node parking path. When the watch answers `none` the watcher
already ran synchronously, so `onCancelled` completes the caller's refusal cleanup and no registration is
returned; otherwise `some id` is the live registration. Both callbacks are the caller's, so this helper fixes no
cleanup or lifecycle policy. -/
def CancelPort.watchOr (p : CancelPort) (onCancel onCancelled : IO Unit) : IO (Option Nat) := do
  match ← p.watch onCancel with
  | some id => pure (some id)
  | none =>
      onCancelled
      pure none

end LeanInCore.Sync
end
