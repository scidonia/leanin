module

public import LeanIn.Async.Service

public section
/-!
# The service shell's narrowing, verified across modules

`Accepted`'s constructor is private to `LeanIn.Async.Service`, so a value of it exists only where the shell
minted one for a request it accepted; a handler cannot fabricate the accepted-payload proof. `Entry` is private
in the same way, so a caller cannot mint an entry to cancel or settle. Each route is refused here with an
affirmative control beside it: `#check_failure` reports an error if its term elaborates, so a constructor that
became public turns this module into a build failure.
-/

namespace LeanIn.Test

-- The affirmative controls: the author-facing operations are reachable.
#check (fun (a : LeanIn.Async.Service.Accepted Nat) => a.payload)
#check (fun (r : LeanIn.Async.Service.Request Nat) => r.payload)
#check (fun (r : LeanIn.Async.Service.Request Nat) => r.stop)
#check (fun (h : LeanIn.Async.Service.Handler Nat Nat) => h.run)

-- The accepted proof cannot be constructed outside the shell.
#check_failure LeanIn.Async.Service.Accepted.mk
#check_failure (({ payload := 1 } : LeanIn.Async.Service.Accepted Nat))
#check_failure (fun (a : LeanIn.Async.Service.Accepted Nat) => match a with
  | ⟨x⟩ => x)

-- An entry cannot be constructed outside the shell either.
#check_failure LeanIn.Async.Service.Entry.mk
#check_failure (fun (e : LeanIn.Async.Service.Entry) => e.state)

end LeanIn.Test

end
