# Transport slot runtime contract

The public executable is `controls`, in its `--transport-slot-contract` mode. The check runs on one carrier with a harness clock: no socket, no live clock, no real sleep.

## TS1 — the slot's runtime outcomes

**Actor:** the `controls` executable, driving `LeanIn.Net.ReadSlot` through `recv?`, `publish` and `close`.

**When:** it runs these scenarios in order, each on a fresh slot and clock:

1. a publication is made while a `recv?` is waiting;
1. a stop wins for a read on an empty slot, then a publication is made and the next read is taken;
1. a deadline wins for a read on an empty slot, then a publication is made and the next read is taken;
1. 64 reads are cancelled by an already-resolved stop, then the readiness count is read;
1. a publication is made, the slot is closed, and two reads are taken.

**Then:** it prints exactly one record

```
transportSlot|publishWakes=...|stopStopped=...|stopKept=...|deadlineExpired=...|deadlineKept=...|bounded=...|readyCount=...|closeDrains=...|closedSecond=...
```

with `publishWakes`, `stopStopped`, `stopKept`, `deadlineExpired`, `deadlineKept`, `bounded`, `closeDrains` and `closedSecond` all `true`, and `readyCount` between 1 and 2. `readyCount` is the slot's diagnostic count of retained readiness registrations; the lower bound is the affirmative control that the 64 cancelled waits did register, and the upper bound is the sweep's retention.

The record is the boundary's own output; the shell fixture reads it and asserts the fields. The `stopKept` and `deadlineKept` fields are the outcomes the cancelled read must not consume: the bytes published after the cancelled wait are returned by the next read.

**Command:** `nix develop -c bash tests/transport-slot-contract.sh` after `nix develop -c lake build controls` (the fixture builds it).

## Limits

The check observes the slot through the executable's record. It does not exercise a carrier's socket path, a live clock, or a second consumer; the slot's single-reader, single-publisher, single-consumer rule is a documented precondition. `readyCount` is a diagnostic, not carrier surface, and the bound it asserts is the retention bound, not a memory measurement.
