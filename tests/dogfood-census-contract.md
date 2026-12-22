# The internal CPS census count contract

The repository keeps a census of hand-written CPS programs in its internal Lean tree and in the Lean snippets carried by the shell fixtures. This contract pins the final count of that census over the internal source tree and the shell heredoc/standalone Lean fixtures, so a later port or correction that moves a program out of the CPS column changes the expected count in the same commit as the change that moved it rather than drifting silently.

The check is a pure text scan of the source tree: no executable is built or run, no socket is opened, and no clock is read.

## Detector

The detector is a fixed `grep -c` line-count scan over the scope below, run with `LC_ALL=C`. The literal `⟨` matches in the C locale, so no `-P` is needed (`grep -P` is not used). Each marker class is a per-file `grep -c` line count, summed across the scope; a line counts once per marker class even if it carries more than one occurrence of that marker. `grep -c` exits 1 when a file has zero matches while printing `0`, so the printed count is read and the per-file exit status is never treated as the count.

Scope, relative to the repository root:

```
LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh
```

The four marker classes and their exact detector commands:

- **M1** — continuation lambdas: `grep -c '⟨fun'`
- **M2** — direct continuation invocations: `grep -cE '\.step '`
- **M3a** — typed `Task.EAsync` program declarations: `grep -cE ': (LeanIn\.)?Task\.EAsync'`
- **M3b** — typed `Task.Async` program declarations: `grep -cE ': (LeanIn\.)?Task\.Async'`

The pinned unit is the `grep -c` line count. Occurrence counts and unique-line counts over the same scope are recorded as context only and are not pinned.

## Pinned counts

The four totals over the scope are:

| marker | pinned total |
| --- | --- |
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.
| M1 | 270 |
| M2 | 302 |
| M3a | 821 |
| M3b | 568 |

Sum of the four marker-line counts: 1961.

### Re-pin (2026-12-22) — S316 + M298 merged collector census

The merged collector combines the S316 submitted cancel/drain lifecycle fixtures (two new scope files contributing `10/6/12/21`) with the M298 owner-wake Join-removal fixtures (M2 +4). Old P308 totals `260/292/809/547` -> current `270/302/821/568` (M1 +10, M2 +10, M3a +12, M3b +21), sum `1908 -> 1961`, scope files `234 -> 236`. The unchanged detector over the scope reports `236 270 302 821 568`. Current fixture totals: `M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`. The P308 entry and all earlier re-pin entries remain recorded as history; the detector, affirmative needles, ported files and migrated-surface arms are unchanged. Measured on 2026-12-22; `DC1` exits 0 with `M1=270 M2=302 M3a=821 M3b=568`.

### Re-pin (2026-12-22) — P308 pollable descriptor source contract fixtures census

The P308 pollable descriptor source documentation and contract slice adds the two scope files
`tests/pollable-fd-contract.lean` and `tests/pollable-fd-contract.sh` to the unchanged detector
scope `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` (scope files
`232 -> 234`, 234 scope files). `tests/pollable-fd-contract.lean` contributes `2/1/9/0` (M1 +2
continuation lambdas, M2 +1 direct continuation invocation, M3a +9 typed `Task.EAsync`
declarations, M3b +0) and `tests/pollable-fd-contract.sh` contributes `0/0/0/0`. Old -> new
pinned values from the combined release/P305 totals: M1 `258 -> 260`, M2 `291 -> 292`,
M3a `800 -> 809`, M3b `547 -> 547`, sum `1896 -> 1908`, scope files `232 -> 234`. The
unchanged detector over the scope reports `234 260 292 809 547`: M1 `260`, M2 `292`, M3a `809`,
M3b `547`. Current fixture totals: `M1 = 260`, `M2 = 292`, `M3a = 809`, `M3b = 547`. The
earlier combined release/0.30.0 (P303/P304/N298) and P305 entry at `258/291/800/547` over 232
scope files and all earlier re-pin entries remain recorded as history; the detector, affirmative
needles, ported files and migrated-surface arms are unchanged and still hold. Measured on
2026-12-22; `DC1` exits 0 with `M1=260 M2=292 M3a=809 M3b=547`.

### Re-pin (2026-12-22) — combined release/0.30.0 (P303/P304/N298) and P305 census

The combined tree adds the eight scope fixtures from both lines under the unchanged detector scope
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` (scope files
`224 -> 232`, 232 scope files). The P303 owner-lane readiness fixtures contribute
`tests/proxy-owner-readiness-contract.lean` `8/6/24/11` (M1 +8, M2 +6, M3a +24, M3b +11) and
`tests/proxy-owner-readiness-contract.sh` `0/0/0/0`; the P304 pinned client streaming fixtures
contribute `tests/pinned-client-streaming-contract.lean` `1/1/0/1` (M1 +1 continuation lambda,
M2 +1 direct continuation invocation, M3b +1 typed `Task.Async` declaration) and
`tests/pinned-client-streaming-contract.sh` `0/0/0/0`; the P305 stream-job ownership fixtures
contribute `tests/stream-job-ownership-contract.lean` `1/8/0/23` (M1 +1 continuation lambda,
M2 +8 direct continuation invocations, M3b +23 typed `Task.Async` declarations) and
`tests/stream-job-ownership-contract.sh` `0/0/0/0`; the N298 bounded stream-job queue fixtures
contribute `tests/stream-job-queue-contract.lean` `2/34/5/3` (M1 +2, M2 +34, M3a +5, M3b +3) and
`tests/stream-job-queue-contract.sh` `0/0/0/0`. Old -> new pinned values from the pre-branch
base: M1 `246 -> 258`, M2 `242 -> 291`, M3a `771 -> 800`, M3b `509 -> 547`, sum
`1768 -> 1896`, scope files `224 -> 232`. The unchanged detector over the scope reports
`232 258 291 800 547`: M1 `258`, M2 `291`, M3a `800`, M3b `547`. Current fixture totals:
`M1 = 258`, `M2 = 291`, `M3a = 800`, `M3b = 547`. The combined release/0.30.0
(P303/P304/N298) entry at `257/283/800/524` over 230 scope files and the combined
P300/P303/P304/P305 entry at `256/257/795/544` over 230 scope files, together with the branch
re-pin entries below, remain recorded as history alongside the earlier P292, release-combined,
L293, A294 and O290 entries; the detector, affirmative needles, ported files and migrated-surface
arms are unchanged and still hold. Measured on 2026-12-22; `DC1` exits 0 with
`M1=258 M2=291 M3a=800 M3b=547`.

### Re-pin (2026-12-22) — combined P300/P303/P304/P305 census

The combined release tree carries the P303 owner-lane readiness fixture
(`tests/proxy-owner-readiness-contract.lean` contributing `8/6/24/11` and its shell fixture
`0/0/0/0`), the P304 pinned client streaming fixture
(`tests/pinned-client-streaming-contract.lean` contributing `1/1/0/1` and its shell fixture
`0/0/0/0`) and the P305 stream-job ownership fixture
(`tests/stream-job-ownership-contract.lean` contributing `1/8/0/23` and its shell fixture
`0/0/0/0`). The unchanged detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean
tests/*.sh` under `LC_ALL=C` over 230 scope files reports `230 256 257 795 544`: M1 `256`,
M2 `257`, M3a `795`, M3b `544`, sum `1852`. Old -> new pinned values from 224 scope files
`246/242/771/509` (sum `1768`) through P303 `254/248/795/520` (sum `1817`), P304
`255/249/795/521` (sum `1820`) and P305 `256/257/795/544` (sum `1852`). Current fixture totals:
`M1 = 256`, `M2 = 257`, `M3a = 795`, `M3b = 544`. The earlier P305, P304,
P303, P292, release-combined, L293, A294, O290 and replay-merge entries remain recorded as
history and the previous values remain recorded as withdrawn rather than erased. Measured on
2026-12-22; `DC1` exits 0 with `M1=256 M2=257 M3a=795 M3b=544`.

### Re-pin (2026-12-22) — stream-job ownership fixtures census (P305 branch history)

The per-worker ownership binding and chosen-worker stream-job contract adds two scope files and
re-pins the census on 2026-12-22 with the unchanged detector over `LeanIn/Exe/*.lean
LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C`. `tests/stream-job-ownership-contract.sh`
contributes `0/0/0/0`; `tests/stream-job-ownership-contract.lean` contributes `1/8/0/23` (one
continuation lambda, eight direct `.step ` invocations and twenty-three typed `Task.Async`
declarations). Old -> new pinned values: M1 `246 -> 247`, M2 `242 -> 250`, M3a `771 -> 771`,
M3b `509 -> 532`, sum `1768 -> 1800`, scope files `224 -> 226`. Measured branch totals over 226 scope files:
`226 247 250 771 532`; branch fixture totals: `M1 = 247`, `M2 = 250`, `M3a = 771`, `M3b = 532`;
`DC1` exits 0 with `M1=247 M2=250 M3a=771 M3b=532`. The earlier re-pin sections below remain recorded
as history and the previous values remain recorded as withdrawn rather than erased.

### Re-pin (2026-12-22) — P304 pinned client streaming contract fixture (release branch history)

The P304 pinned client streaming contract adds two scope files under the unchanged detector scope
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` (scope files
`226 -> 228`, 228 scope files): `tests/pinned-client-streaming-contract.lean` contributes `1/1/0/1`
(M1 +1 continuation lambda, M2 +1 direct continuation invocation, M3b +1 typed `Task.Async`
declaration) and `tests/pinned-client-streaming-contract.sh` contributes `0/0/0/0`. New totals:
M1 `254 -> 255`, M2 `248 -> 249`, M3a `795 -> 795`, M3b `520 -> 521`, sum `1817 -> 1820`.
The unchanged detector over the scope reports `228 255 249 795 521`: M1 `255`, M2 `249`,
M3a `795`, M3b `521`. The P303, P292, release-combined, L293, A294, O290 and replay-merge
entries remain recorded as history; the detector, affirmative needles, ported files and
migrated-surface arms are unchanged and still hold. Branch fixture totals:
`M1 = 255`, `M2 = 249`, `M3a = 795`, `M3b = 521`. Measured on 2026-12-22; `DC1` exits
0 with `M1=255 M2=249 M3a=795 M3b=521`.

### Re-pin (2026-12-22) — P303 owner-lane readiness contract (release branch history)

The P303 owner-lane readiness addition adds two scope files,
`tests/proxy-owner-readiness-contract.lean` and `tests/proxy-owner-readiness-contract.sh`.
The Lean fixture contributes `8/6/24/11` (M1 +8, M2 +6, M3a +24, M3b +11) and the shell fixture
contributes `0/0/0/0`. The unchanged detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean
tests/*.lean tests/*.sh` under `LC_ALL=C` over 226 scope files reports `226 254 248 795 520`:
M1 `254`, M2 `248`, M3a `795`, M3b `520`. Old -> new pinned values: M1 `246 -> 254`, M2 `242 -> 248`, M3a
`771 -> 795`, M3b `509 -> 520`, sum `1768 -> 1817`, scope files `224 -> 226`. The earlier P292,
release-combined, L293, A294 and O290 entries remain recorded as history, and the detector,
affirmative needles, ported files and migrated-surface arms are unchanged and still hold.
Measured on 2026-12-22; `DC1` exits 0 with `M1=254 M2=248 M3a=795 M3b=520`.

### Re-pin (2026-12-21) — combined P292 merge census

The combined P292 tree retains the release/0.29.0 census totals `246/242/771/509` (sum `1768`)
and adds the two P292 scope shell fixtures `tests/pinned-owner-lane-contract.sh` and
`tests/pinned-owner-cell-contract.sh`, each contributing `0/0/0/0`. The release tree carries
222 scope files: the four zero-marker wake-handshake scope files added after the replay-merge
entry take the recorded 218 files to 222, and the two P292 scope files take the combined tree
to 224 files. The unchanged detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean
tests/*.sh` under `LC_ALL=C` reports `224 246 242 771 509`:
M1 `246`, M2 `242`, M3a `771`, M3b `509`. The modified `tests/pinned-private-lane.sh` stays
`0/0/0/1`; no marker counts moved. The earlier P292, release-combined, L293, A294 and O290
entries remain recorded as history, and the detector, affirmative needles, ported files and
migrated-surface arms are unchanged and still hold. Measured on 2026-12-21; `DC1` exits 0 with
`M1=246 M2=242 M3a=771 M3b=509`.

### Re-pin (2026-12-21) — replay merge combined census (L293 chosen-worker/rehomed serve + O290 owner-origin + A294 async/executor primitives)

The replay merge combines the L293 chosen-worker placement and rehomed serve fixtures with
release/0.29.0's O290 owner-origin commit fixture and A294 async and executor primitives
contracts, re-pinning all four totals on 2026-12-21, measured with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C`
(218 scope files). Measurement command, run from the repository root:

```sh
LC_ALL=C sh -c "for f in LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh; do \
  printf '%s ' \"\$f\"; \
  printf '%s ' \"\$(grep -c '⟨fun' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE '\\.step ' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE ': (LeanIn\\.)?Task\\.EAsync' -- \"\$f\" || true)\"; \
  grep -cE ': (LeanIn\\.)?Task\\.Async' -- \"\$f\" || true; \
done | awk '{n++; m1+=\$2; m2+=\$3; m3a+=\$4; m3b+=\$5} END {print n, m1, m2, m3a, m3b}'"
```

Measured final totals: `218 246 242 771 509`. The release combined totals `245/242/771/483`
(sum `1741`) gain the two new L293 scope fixtures:
`tests/chosen-worker-placement-contract.sh` contributes `1/0/0/25` (M1 +1 from one continuation
lambda, M3b +25 from typed `Task.Async` declarations) and
`tests/rehomed-serve-contract.sh` contributes `0/0/0/1` (M3b +1 from one typed `Task.Async`
declaration). Old -> new pinned values: M1 `245 -> 246`, M2 `242 -> 242`, M3a `771 -> 771`,
M3b `483 -> 509`, sum `1741 -> 1768`, scope files `216 -> 218`. Those fixture lines are genuine
authored declarations and lambdas, not aliases or spellings distorted to avoid the census. The
release combined re-pin (O290 + A294), the A294 re-pin and the L293 re-pin sections below remain
recorded as history, and the earlier withdrawn values are retained rather than erased. The
detector, affirmative needles, ported files and migrated-surface arms are unchanged and still
hold. Current fixture totals: `M1 = 246`, `M2 = 242`, `M3a = 771`, `M3b = 509`. Measured on
2026-12-21; `DC1` exits 0 with `M1=246 M2=242 M3a=771 M3b=509`.

### Re-pin (2026-12-21) — L293 chosen-worker placement and rehomed serve fixtures

The L293 chosen-worker placement and rehomed serve fixtures add two scope files
(`tests/chosen-worker-placement-contract.sh` and `tests/rehomed-serve-contract.sh`) and re-pin
the census on 2026-12-21, measured with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` (scope 207
files; `bench/placement.lean`, the contract pages and documentation are outside the detector
scope and add no marker lines). Measurement command, run from the repository root:

```sh
LC_ALL=C sh -c "for f in LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh; do \
  printf '%s ' \"\$f\"; \
  printf '%s ' \"\$(grep -c '⟨fun' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE '\\.step ' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE ': (LeanIn\\.)?Task\\.EAsync' -- \"\$f\" || true)\"; \
  grep -cE ': (LeanIn\\.)?Task\\.Async' -- \"\$f\" || true; \
done | awk '{n++; m1+=\$2; m2+=\$3; m3a+=\$4; m3b+=\$5} END {print n, m1, m2, m3a, m3b}'"
```

Measured final totals: `207 216 228 731 479`. Old → new pinned values: M1 `215 → 216`,
M2 `228 → 228`, M3a `731 → 731`, M3b `453 → 479`, sum `1627 → 1654` (totals
`215/228/731/453` -> `216/228/731/479`, sum `1627` -> `1654`); the old values remain recorded
above and in the earlier re-pin history as withdrawn rather than erased. Scope files
`205 → 207`. Per-file counts for the two new fixtures:
`tests/chosen-worker-placement-contract.sh` contributes `1/0/0/25` (M1 +1 from one continuation
lambda, M3b +25 from typed `Task.Async` declarations), and
`tests/rehomed-serve-contract.sh` contributes `0/0/0/1` (M3b +1 from one typed `Task.Async`
declaration). Those fixture lines are genuine authored declarations and lambdas, not aliases or
spellings distorted to avoid the census. The other changed scope files add no marker lines and
`tests/dogfood-census-contract.sh` stays `0/0/0/0` before and after this pin edit. The detector,
affirmative needles, ported files and migrated-surface arms are unchanged and still hold.
Current fixture totals: `M1 = 216`, `M2 = 228`, `M3a = 731`, `M3b = 479`.
Measured on 2026-12-21; `DC1` exits 0 with `M1=216 M2=228 M3a=731 M3b=479`.

### Re-pin (2026-12-21) — replay merge combined census (O290 owner-origin + A294 async/executor primitives)

The release/0.29.0 replay merge combines O290's owner-origin commit fixture and the A294 async and
executor primitives contracts, re-pinning all four totals on 2026-12-21, measured with the unchanged
detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C`
(216 scope files). Measured final totals: `216 245 242 771 483`. Old → new pinned values from the
A294 totals: M1 `236 → 245`, M2 `242 → 242`, M3a `764 → 771`, M3b `479 → 483`, sum
`1721 → 1741`. O290's new `tests/owner-origin-commit-contract.sh` scope fixture contributes
M1 +9, M3a +7 and M3b +4 (`9/0/7/4`) and adds the 216th scope file; the A294 fixture contributions
remain recorded below. The old values remain recorded below as withdrawn rather than erased; the
detector, affirmative needles, ported files and migrated-surface arms are unchanged and still hold.
Current fixture totals: `M1 = 245`, `M2 = 242`, `M3a = 771`, `M3b = 483`. Measured on 2026-12-21;
`DC1` exits 0 with `M1=245 M2=242 M3a=771 M3b=483`.

### Re-pin (2026-12-21) — A294 async/executor primitives contracts

The A294 async and executor primitives additions re-pin all four totals on 2026-12-21, measured
with the unchanged detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh`
under `LC_ALL=C` (215 scope files). Measured final totals: `215 236 242 764 479`. Old → new
pinned values: M1 `215 → 236`, M2 `228 → 242`, M3a `731 → 764`, M3b `453 → 479`, sum
`1627 → 1721`. The ten new scope files are the four A294 Lean contract fixtures
`tests/await-slot-contract.lean` (`9/3/9/11`), `tests/direct-blocking-contract.lean` (`2/1/8/3`),
`tests/inline-start-contract.lean` (`8/2/6/9`) and `tests/stream-mailbox-contract.lean`
(`2/8/10/3`), contributing M1 +21, M2 +14, M3a +33 and M3b +26, plus the six new shell fixtures
`tests/async-primitives-doc-contract.sh`, `tests/async-wait-contract.sh`,
`tests/await-slot-contract.sh`, `tests/direct-blocking-contract.sh`,
`tests/inline-start-contract.sh` and `tests/stream-mailbox-contract.sh` contributing `0/0/0/0`.
The old values remain recorded below as withdrawn rather than erased; the detector, affirmative
needles, ported files and migrated-surface arms are unchanged and still hold. Current fixture
totals: `M1 = 236`, `M2 = 242`, `M3a = 764`, `M3b = 479`. Measured on 2026-12-21; `DC1`
exits 0 with `M1=236 M2=242 M3a=764 M3b=479`.

### Re-pin (2026-12-21) — P292 pinned owner-lane and owner-cell contract fixtures

The P292 pinned owner-lane and owner-cell contract fixtures add the two scope shell files
`tests/pinned-owner-lane-contract.sh` and `tests/pinned-owner-cell-contract.sh` to the unchanged detector
scope `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C`, taking the scope from
205 to 207 files; the modified `tests/pinned-private-lane.sh` stays at its prior per-file count `0/0/0/1`.
Both new shell fixtures contribute `0/0/0/0` (M1 +0, M2 +0, M3a +0, M3b +0), so the measured totals are
unchanged: `215/228/731/453` (sum `1627`), old → new values M1 `215 → 215`, M2 `228 → 228`,
M3a `731 → 731`, M3b `453 → 453`. The prior pinned totals remain recorded above unchanged rather than erased.
The detector, affirmative needles, ported files and migrated-surface arms are unchanged and still hold.
Measured on 2026-12-21; `DC1` exits 0 with `M1=215 M2=228 M3a=731 M3b=453`.

### Re-pin (2026-12-20) — merged v0.27.1 patch and 0.28 refinement slices

The merged collector combines the A271/P270/L268/V272 0.28 census, the P280 LH6 focused
regression control, the S266 semaphore/waiter trace contract, the W283 owner-lane arms fixture,
the F284 connected-stream directional-finish contract, O290's owner-origin-commit fixture and
the v0.27.1 patch history (206 scope files). Measured final totals: `224/228/738/457` (sum `1647`).
Provenance: the pinned-cell
refinement fixture contributes M2 +8; the SPSC refinement fixture contributes M2 +6;
`LeanIn/Test/Control.lean` LH6 adds M3b +3 (`wakeProgram`, `multiProgram` and `chanProgram`); the
S266 `sync-core-semaphore-waiter-trace-contract.sh` fixture contributes M2 +9;
`tests/owner-lane-arms-contract.lean` contributes `4/4/20/20` (M1 +4, M2 +4, M3a +20, M3b +20)
and `tests/owner-lane-arms-contract.sh` adds `0/0/0/0`; the F284
`tests/connected-stream-finish-contract.lean` contributes `2/2/36/0` (M1 +2, M2 +2, M3a +36,
from the CF13 released-loop failed-finish scenario and the standalone linked caller) and its shell
fixture adds `0/0/0/0`; `tests/owner-origin-commit-contract.sh` contributes M1 +9, M3a +7 and
M3b +4; V272's event-loop fixture and the v0.27.1 D279/P280 history add the recorded M3b/LH6
and no newer marker deltas. The prior 1583/1535/1526/1523/1512 and 1509 totals
remain recorded above as withdrawn rather than erased; the detector, affirmative needles, ported
files and migrated-surface arms are unchanged and still hold. Current fixture totals:
`M1 = 224`, `M2 = 228`, `M3a = 738`, `M3b = 457`.
Measured on 2026-12-20; `DC1` exits 0 with `M1=224 M2=228 M3a=738 M3b=457`.

### Re-pin (2026-12-19) — E276 shared-push wake elision merged collector census

The E276 shared-push wake elision changes merged into the collector re-pin all four totals on
2026-12-19, measured with the unchanged detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean
tests/*.lean tests/*.sh` under `LC_ALL=C` (194 scope files; the contract pages and documentation are
outside the detector scope and add no marker lines). Measurement command, run from the repository
root:

```sh
LC_ALL=C sh -c "for f in LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh; do \
  printf '%s ' \"\$f\"; \
  printf '%s ' \"\$(grep -c '⟨fun' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE '\\.step ' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE ': (LeanIn\\.)?Task\\.EAsync' -- \"\$f\" || true)\"; \
  grep -cE ': (LeanIn\\.)?Task\\.Async' -- \"\$f\" || true; \
done | awk '{n++; m1+=\$2; m2+=\$3; m3a+=\$4; m3b+=\$5} END {print n, m1, m2, m3a, m3b}'"
```

Measured final totals: `194 209 199 675 426`. Old → new pinned values: M1 `208 → 209`, M2
`190 → 199`, M3a `672 → 675`, M3b `423 → 426`, sum `1493 → 1509` (totals
`208/190/672/423` -> `209/199/675/426`, sum `1493` -> `1509`); the old values remain recorded above
and in the earlier re-pin history as withdrawn rather than erased. The provenance is:
`tests/stop-drain-contract.sh` (merged D247 stop-drain changes) moves from `3/7/0/10` on the E276
branch to `4/9/3/11`, adding M1 +1, M2 +2, M3a +3 and M3b +1;
`tests/sync-core-channel-trace-contract.sh` (merged C265 new scope file) contributes `0/7/0/0`,
adding M2 +7 and the 194th scope file; and `LeanIn/Test/Control.lean` adds M3b +2 from the typed
`Task.Async` `sigAsync` and `program` declarations (LH5). The other changed E276 scope files
(`LeanIn/Exe/Controls.lean`, `tests/lock-executor-hotpath-contract.sh`) add no marker lines. The sum
delta is +16, from `1493` to `1509` (sum `1493` -> `1509`). The detector, affirmative needles,
ported files and migrated-surface arms are unchanged and still hold. Measured on 2026-12-19; `DC1`
exits 0 with `M1=209 M2=199 M3a=675 M3b=426`.

### Re-pin (2026-12-19) — public pinned caller-owned serve entry fixture

The public pinned caller-owned serve entry contract fixture `tests/pinned-caller-owned-serve-contract.sh`
is the only new scope file and re-pins M1 and M3b on 2026-12-19, measured with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` (scope 192 files; the
contract page and documentation are outside the detector scope and add no marker lines). Measurement
command, run from the repository root:

```sh
LC_ALL=C sh -c "for f in LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh; do \
  printf '%s ' \"\$f\"; \
  printf '%s ' \"\$(grep -c '⟨fun' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE '\\.step ' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE ': (LeanIn\\.)?Task\\.EAsync' -- \"\$f\" || true)\"; \
  grep -cE ': (LeanIn\\.)?Task\\.Async' -- \"\$f\" || true; \
done | awk '{n++; m1+=\$2; m2+=\$3; m3a+=\$4; m3b+=\$5} END {print n, m1, m2, m3a, m3b}'"
```

Measured final totals: `192 208 190 672 423`. Old → new pinned values: M1 `207 → 208`, M2
`190 → 190`, M3a `672 → 672`, M3b `410 → 423`, sum `1479 → 1493`; the old values remain recorded
above and in the earlier re-pin history as withdrawn rather than erased. The new fixture's per-file
counts are `1/0/0/4` (M1 `0 → 1`, M3b `0 → 4`): its `rawThrowAsync` continuation lambda and its four
typed `Task.Async` declarations are authored fixture lines, not aliases or spellings distorted to avoid
the census. The remaining M3b `+9` is a pre-existing base delta measured at
`cd70e64cd1cefaa249db6057ad7c8ff6cedd6867`: the same detector over the base tree without the new
fixture yields `191 207 190 672 419`, so base `DC1` already reported `M3b: found=419, expected=410`
from the merged A255/L256 scope changes (`tests/echo-allocation-contract.sh` contributes 4 M3b and the
merged control additions account for the rest). The pin is updated to the actual measured totals with
both deltas named; the detector, affirmative needles, ported files and migrated-surface arms are
unchanged and still hold. Measured on 2026-12-19; `DC1` exits 0 with `M1=208 M2=190 M3a=672 M3b=423`.

### Re-pin (2026-12-18) — D254 ordinary serveShared direct delivery MD8/MD9 fixtures

The D254 ordinary `serveShared` direct-delivery contract fixtures MD8/MD9 in
`tests/machine-direct-connection-contract.sh` re-pinned the M3b total on 2026-12-18, measured with the
unchanged detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C`
on the working tree at `HEAD` `decae786d67c15c27c0c125ca521cde71df8bad2` against base
`c4373a601aeeeda8db413209c01520cfdc202e79` (scope 189 files; `LeanIn/Runtime/Net.lean`, the contract
pages and documentation are outside the detector scope and add no marker lines). Measurement command, run
from the repository root:

```sh
LC_ALL=C sh -c "for f in LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh; do \
  printf '%s ' \"\$f\"; \
  printf '%s ' \"\$(grep -c '⟨fun' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE '\\.step ' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE ': (LeanIn\\.)?Task\\.EAsync' -- \"\$f\" || true)\"; \
  grep -cE ': (LeanIn\\.)?Task\\.Async' -- \"\$f\" || true; \
done | awk '{n++; m1+=\$2; m2+=\$3; m3a+=\$4; m3b+=\$5} END {print n, m1, m2, m3a, m3b}'"
```

Old → new values: M1 `207 → 207`, M2 `190 → 190`, M3a `672 → 672`, M3b `402 → 410`, sum
`1471 → 1479`; the old values remain recorded above and in the earlier re-pin history as withdrawn
rather than erased. M1, M2 and M3a were re-measured unchanged. The only scope file whose marker counts
change is `tests/machine-direct-connection-contract.sh`, whose per-file markers move from `0/0/0/0` at
base `c4373a6` to `0/0/0/8` in the D254 tree (M3b `0 → 8`), accounting for the whole delta in the
changed scope files. The eight added M3b lines are the typed `LeanIn.Task.Async Unit` `runOn`
annotations in the embedded MD8/MD9 Lean fixtures at `:2561` and `:2569` (MD8 `runMd8` and `rebind`),
`:2849` and `:2853` (`rebindControlCheck` helper used by MD9d1/MD9d2), `:3015` and `:3024` (MD9d1), and
`:3074` and `:3083` (MD9d2), not aliases or spellings distorted to avoid the census. The other changed
D254 files add no scope markers, and `tests/dogfood-census-contract.sh` stays `0/0/0/0` before and after
this pin edit. The detector, affirmative needles, ported files and migrated-surface arms are unchanged
and still hold. Measured on 2026-12-18; `DC1` exits 0 with `M1=207 M2=190 M3a=672 M3b=410`.

### Re-pin (2026-12-18) — public pinned-lane placement entry fixture

The public pinned-lane placement entry contract fixture `tests/pinned-placement-entry-contract.sh` (PE1–PE13)
is the only changed scope file and re-pinned all four totals on 2026-12-18, measured with the unchanged
detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` (scope 189
files: 188 at base `c76ed203291ec29e65380ab78f94ee954b95a97a` plus the new fixture; `LeanIn/Runtime/Net.lean`,
the contract pages and documentation are outside the detector scope and add no marker lines). Measurement
command, run from the repository root:

```sh
LC_ALL=C sh -c "for f in LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh; do \
  printf '%s ' \"\$f\"; \
  printf '%s ' \"\$(grep -c '⟨fun' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE '\\.step ' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE ': (LeanIn\\.)?Task\\.EAsync' -- \"\$f\" || true)\"; \
  grep -cE ': (LeanIn\\.)?Task\\.Async' -- \"\$f\" || true; \
done | awk '{n++; m1+=\$2; m2+=\$3; m3a+=\$4; m3b+=\$5} END {print n, m1, m2, m3a, m3b}'"
```

Old → new values: M1 `204 → 207`, M2 `188 → 190`, M3a `670 → 672`, M3b `384 → 402`, sum
`1446 → 1471`; the old values remain recorded above and in the earlier re-pin history as withdrawn rather
than erased. The only scope file whose marker counts change is the new `tests/pinned-placement-entry-contract.sh`,
whose per-file marker arm is `3/2/2/18` (M1 `0 → 3`, M2 `0 → 2`, M3a `0 → 2`, M3b `0 → 18`), accounting for
the whole delta in the changed scope files. The other changed scope fixtures keep their counts before and
after this pin edit: `tests/compiled-item-guard-contract.sh` `10/0/7/10`,
`tests/direct-machine-fast-path-contract.sh` `5/0/2/8`, `tests/dogfood-census-contract.sh` `0/0/0/0`.
The added marker lines are the fixture's temporary public-API caller and scenario wrappers, not aliases or
spellings distorted to avoid the census. The detector, affirmative needles, ported files and migrated-surface
arms are unchanged and still hold. Measured on 2026-12-18; `DC1` exits 0 with
`M1=207 M2=190 M3a=672 M3b=402`.

### Re-pin (2026-12-18) — U238 controlled UDP receive behavior contracts

The U238 controlled UDP receive behavior contracts in `tests/udp-contract.md` and `tests/udp-contract.sh`
(UD6–UD18 in `tests/udp-contract.sh`) re-pinned all four totals on 2026-12-18, measured with the unchanged
detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` (scope 186
files; `LeanIn/Net/Udp.lean`, the contract pages and documentation are outside the detector scope and add no
marker lines). Measurement command, run from the repository root:

```sh
LC_ALL=C sh -c "for f in LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh; do \
  printf '%s ' \"\$f\"; \
  printf '%s ' \"\$(grep -c '⟨fun' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE '\\.step ' -- \"\$f\" || true)\"; \
  printf '%s ' \"\$(grep -cE ': (LeanIn\\.)?Task\\.EAsync' -- \"\$f\" || true)\"; \
  grep -cE ': (LeanIn\\.)?Task\\.Async' -- \"\$f\" || true; \
done | awk '{n++; m1+=\$2; m2+=\$3; m3a+=\$4; m3b+=\$5} END {print n, m1, m2, m3a, m3b}'"
```

Old → new values: M1 `196 → 201`, M2 `172 → 176`, M3a `643 → 670`, M3b `371 → 371`, sum
`1382 → 1418`; the old values remain recorded above and in the earlier re-pin history as withdrawn rather
than erased. The only scope file whose marker counts change is `tests/udp-contract.sh`, whose per-file marker arm moves from
`3/2/7/0` at `HEAD` (`f20f288c34d7df6b8805f9b8815e89ee07f7d618`) to `8/6/34/0` in the worktree (M1 `3 → 8`,
M2 `2 → 6`, M3a `7 → 34`, M3b `0 → 0`), accounting for the whole delta in the changed scope files. The
other changed scope fixtures keep their counts before and after this pin edit:
`tests/compiled-item-guard-contract.sh` `10/0/7/10`, `tests/direct-machine-fast-path-contract.sh`
`5/0/2/8`, `tests/dogfood-census-contract.sh` `0/0/0/0`. The added marker lines in `tests/udp-contract.sh`
are the controlled-receive probe/driver signatures, continuation lambdas and direct `.step` invocations of
UD6–UD18, not aliases or spellings distorted to avoid the census. The detector, affirmative needles, ported
files and migrated-surface arms are unchanged and still hold. Measured on 2026-12-18; `DC1` exits 0 with
`M1=201 M2=176 M3a=670 M3b=371`.

The O249 worker-observation merge adds the `tests/worker-observation-contract.sh` fixture and its
associated docs/contract updates, giving the merged totals M1 = 204, M2 = 188, M3a = 670, M3b = 384
(sum 1446, 187 scope files). Measured on 2026-12-18; `DC1` exits 0 with
`M1=204 M2=188 M3a=670 M3b=384`.

### Merged benchmark-line addendum (2026-12-17)

The F205 bracket/finalizer work was measured on its main-based branch at `152/166/533/278` (sum
1129). Merging it with the 0.21 benchmark executables adds the benchmark files to the same detector
scope: `LeanIn/Exe/PerfBench.lean` contributes M1 +2, M3a +17 and M3b +6, and
`LeanIn/Exe/PerfWorkloads.lean` contributes M3a +10 and M3b +1. The merged collector totals are
M1 = 154, M2 = 166, M3a = 560, M3b = 285 (sum 1165, 169 scope files); the prior Item B values remain
recorded below as the main-based measurement, not withdrawn. Measured on 2026-12-17 with the unchanged
detector; DC1 remains the pin. The C212 carrier-snapshot contract shell adds one M3b marker line at
`tests/carrier-snapshot-contract.sh:420`, making the merged totals M1 = 154, M2 = 166, M3a = 560,
M3b = 286 (sum 1166). The B213 benchmark-expansion merge adds further benchmark-only marker
lines (PerfDispatch/PerfBench/DefuncEcho and the merged benchmark fixture changes), giving the
merged collector totals M1 = 157, M2 = 166, M3a = 579, M3b = 291 (sum 1193). The M215 MPSC
handoff/control fixture merge adds M1 +12 and M3b +38 across the new tests/mpsc-* fixtures, and the
P217 pinned-await fixture adds one M1 marker line at tests/pinned-await-owner-contract.sh:309,
giving the merged totals M1 = 170, M2 = 166, M3a = 579, M3b = 329 (sum 1244, 179 scope files).
The B218 handoff/native-sync benchmark merge adds M1 +2, M3a +37 and M3b +4 across the new
tests/lane-benchmark-contract.sh fixture, giving the current merged totals M1 = 172, M2 = 166,
M3a = 616, M3b = 333 (sum 1287, 181 scope files).
The I217 lane-integration merge adds M3a +2 and M3b +12 across the lane-integration contract
files, giving the merged totals M1 = 172, M2 = 166, M3a = 618, M3b = 345
(sum 1301, 181 scope files). The W219 public-wake contract merge adds M3b +5 and the two new
public-wake fixture files, giving the merged totals M1 = 172, M2 = 166, M3a = 618,
M3b = 350 (sum 1306, 183 scope files). The S220 direct-machine fast-path contract adds
M1 +3, M2 +2 and M3a +12 in `tests/direct-machine-fast-path-contract.sh`, giving the current
merged totals M1 = 175, M2 = 168, M3a = 630, M3b = 350 (sum 1323, 184 scope files). The R229
handoff-hang fix adds one M3a marker line in `LeanIn/Exe/PerfDispatch.lean` (the new
`ownerPush`-parameter helper signature at line ~89), giving the merged totals M1 = 175, M2 = 168,
M3a = 631, M3b = 350 (sum 1324, 184 scope files). The M227 merge adds its direct-machine fast-path
fixture and contract/census updates: M227's branch measurement was M1 = 180, M2 = 172, M3a = 632,
M3b = 358 (sum 1342, 184 files), and merging it with R229's one M3a marker line gives the final
merged totals M1 = 180, M2 = 172, M3a = 633, M3b = 358 (sum 1343, 185 scope files). The C223
compiled-item-guard contract and fixture merge adds M1 +10, M3a +7 and M3b +10 across
`tests/compiled-item-guard-contract.md/.sh` and the guarded-await code/docs additions, giving the
current merged totals M1 = 190, M2 = 172, M3a = 640, M3b = 368 (sum 1370, 187 scope files). The C224
plain pinned-receive merge adds M1 +2 and M3a +1 across the PR-h/PR-i fixture additions, giving
the current merged totals M1 = 192, M2 = 172, M3a = 641, M3b = 368 (sum 1373, 187 scope files). The C225
spawned bracket-task settlement additions raise the total on the current tree, giving the current merged
totals M1 = 195, M2 = 172, M3a = 641, M3b = 371 (sum 1379, 186 scope files). The prior values remain recorded
above as historical re-pin steps.

### Re-pin (2026-12-18) — machine-awaitable pinned send fixture (MA14–MA16)

The MA14–MA16 machine-awaitable pinned send fixture additions in `tests/machine-await-contract.sh`
re-pinned the M1 total on 2026-12-18, measured on the working tree based at
`bc60ecb8c8402998b298dc1f24c36523e17be4b5` with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` (scope 186 files; `LeanIn/Runtime/Net.lean`,
the contract pages and the implementation docs are outside the detector scope and add no marker lines).
Old → new values: M1 `195 → 196`, M2 `172 → 172`, M3a `641 → 641`, M3b `371 → 371`, sum
`1379 → 1380`; the old M1 and sum values remain recorded above and in the earlier re-pin history as
withdrawn rather than erased. M2, M3a and M3b were re-measured unchanged, the affirmative needles and
ported-file arms are unchanged and still hold. Only `tests/machine-await-contract.sh` adds a marker line
in scope: its MA14–MA16 caller adds M1 +1 from the compiled machine wrapper's continuation lambda at
`:2716`; the fixture uses no direct `.step ` line and adds no typed `Task.EAsync` or `Task.Async`
line. The other changed scope fixture `tests/dogfood-census-contract.sh` carries `0/0/0/0` before and
after, and the non-marker scope fixture `tests/direct-machine-fast-path-contract.sh` keeps its counts
before and after this census edit. The added line is the public-API observation caller's genuine
compiled-machine wrapper, not an alias or spelling distorted to avoid the census. Measured on
2026-12-18; `DC1` exits 0 with `M1=196 M2=172 M3a=641 M3b=371`.

### Re-pin (2026-12-18) — MA17 machine-awaitable pinned send documentation detector

The MA17 documentation and awaitability detector added to `tests/machine-await-contract.sh` re-pinned
the M3a total on 2026-12-18, measured on the working tree based at
`bc60ecb8c8402998b298dc1f24c36523e17be4b5` with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` (scope 186 files; the changed
documentation pages, contract pages, `README.md` and `AGENTS.md` are outside the detector scope and
add no marker lines). Old → new values: M1 `196 → 196`, M2 `172 → 172`, M3a `641 → 643`,
M3b `371 → 371`, sum `1380 → 1382`; the old M3a and sum values remain recorded above and in the
earlier re-pin history as withdrawn rather than erased. M1, M2 and M3b were re-measured unchanged;
the affirmative needles and ported-file arms are unchanged and still hold. Only
`tests/machine-await-contract.sh` adds marker lines in scope: its MA17 detector carries the two
public-API signature strings at `:230` and `:231`, each a genuine typed `Task.EAsync` recipient
signature line (M3a +2), and adds no M1, M2 or M3b line. The other changed scope fixtures
(`tests/compiled-item-guard-contract.sh` 10/0/7/10, `tests/direct-machine-fast-path-contract.sh`
5/0/2/8, `tests/dogfood-census-contract.sh` 0/0/0/0) keep their counts before and after this edit.
Measured on 2026-12-18; `DC1` exits 0 with `M1=196 M2=172 M3a=643 M3b=371`.

### Re-pin (2026-12-18) — C225 spawned bracket-task settlement additions

The C225 spawned bracket-task settlement fixture additions in `tests/machine-await-contract.sh` (MA12–MA13)
re-pinned the M1 and M3b totals on 2026-12-18, measured on the working tree based at
`ffc2a8fe23ce0617be5e2d01702b6e7532be5236` with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` (scope 186 files; the changed docs,
`AGENTS.md`, `README.md`, contract pages and `LeanIn/Task/Basic.lean`/`LeanIn/Net/Process.lean` are
outside the detector scope and add no marker lines). Old → new values: M1 `192 → 195`,
M2 `172 → 172`, M3a `641 → 641`, M3b `368 → 371`, sum `1373 → 1379`; the old M1, M3b and sum values
remain recorded here as withdrawn rather than erased. M2 and M3a were re-measured unchanged, the
affirmative needles and ported-file arms are unchanged and still hold, and the known non-source M2 lines
remain fifty-one of the 172 M2 lines. Only `tests/machine-await-contract.sh` adds marker lines; the
other changed scope fixtures (`tests/machine-bracket-contract.sh` 0/22/0/0,
`tests/compiled-item-guard-contract.sh` 10/0/7/10, `tests/direct-machine-fast-path-contract.sh`
5/0/2/8, `tests/dogfood-census-contract.sh` 0/0/0/0) keep their counts before and after this edit. The
added marker lines in `tests/machine-await-contract.sh` are:

- M1 +3: the continuation lambdas at `:1756` (`maAwaitJoin`), `:1773` (`ma12BracketBody`) and `:1927`
  (`ma13BracketBody`);
- M2 +0: the fixture uses no direct `.step ` invocation;
- M3a +0: no new typed `Task.EAsync` declaration;
- M3b +3: the typed `LeanIn.Task.Async` declarations at `:1755` (`maAwaitJoin`), `:1879` (the MA13
  spawn program) and `:1998` (the MA13 bracket parameter).

The added lines are the public-API observation caller's genuine typed `Task.Async` programs and
continuation lambdas, not aliases or spellings distorted to avoid the census. The detector, affirmative
needles, ported-file arms and known non-source M2 rules are unchanged and all still hold. Measured on
2026-12-18; `DC1` exits 0 with `M1=195 M2=172 M3a=641 M3b=371`.

### Re-pin (2026-12-17) — M227 slice 1 direct-machine fast-path DM3 fixture

The M227 slice 1 DM3 fixture additions in `tests/direct-machine-fast-path-contract.sh` re-pinned the
M1 total on 2026-12-17, measured with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` on the working tree
based at `f1348f9d8d4c9ea493fed5758ae1d8bddb385eb9` (uncommitted at measurement time:
`LeanIn/Async.lean`, `tests/direct-machine-fast-path-contract.sh`,
`tests/direct-machine-fast-path-contract.md`, `tests/dogfood-census-contract.sh`,
`tests/dogfood-census-contract.md`). Old → new values: M1 `175 → 176`, M2 `168 → 168`,
M3a `630 → 630`, M3b `350 → 350`, sum `1323 → 1324`; the scope remains 184 files. The old values
remain recorded above as withdrawn rather than erased. Measured per-file provenance for
`tests/direct-machine-fast-path-contract.sh`: base `0/0/0/0` → current `1/0/0/0`; the single added
M1 marker line is the genuine continuation lambda `⟨fun k ctx =>` at `:2006` in the pinned-stop
probe's `Task.EAsync` wrapper, and the DM3 probe adds no M2, M3a or M3b marker line. Affirmative
needle (b) (`LeanIn/Test/Control.lean` M1) remains 58; needles (a), (c) and (d), the ported-file
arms and the migrated-surface arms are unchanged and still hold. Measured on 2026-12-17; `DC1`
exits 0 with `M1=176 M2=168 M3a=630 M3b=350`.

### Re-pin (2026-12-17) — M227 slice 2 direct-machine fast-path DM4 fixture

The M227 slice 2 DM4 fixture additions in `tests/direct-machine-fast-path-contract.sh` re-pinned the
M1 and M3b totals on 2026-12-17, measured with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` on the working tree
based at `50da67d2e4922647c8a8479d969ee7dc237ab4d3` (uncommitted at measurement time:
`LeanIn/Async.lean`, `tests/direct-machine-fast-path-contract.sh`,
`tests/direct-machine-fast-path-contract.md`, `tests/dogfood-census-contract.sh`,
`tests/dogfood-census-contract.md`). Old → new values: M1 `176 → 177`, M2 `168 → 168`,
M3a `630 → 630`, M3b `350 → 354`, sum `1324 → 1329`; the scope remains 184 files. The old values
remain recorded above as withdrawn rather than erased. Measured per-file provenance for
`tests/direct-machine-fast-path-contract.sh`: slice 1 `1/0/0/0` → current `2/0/0/4`. The DM3 pinned-stop
M1 continuation lambda `⟨fun k ctx =>` moved from `:2006` to `:2368`; the new DM4 M1 line is the
`awaitJoin4` continuation lambda `⟨fun k ctx => do` at `:2452`. The four new M3b lines are the typed
`LeanIn.Task.Async` declarations at `:2451` (`awaitJoin4`), `:2691` (cancellation program), `:2802`
(parity reference program) and `:2842` (timeout deadline program). The
DM4 probe adds no M2 or M3a marker line. Affirmative needle (b) (`LeanIn/Test/Control.lean` M1)
remains 58; needles (a), (c) and (d), the ported-file arms and the migrated-surface arms are
unchanged and still hold. Measured on 2026-12-17; `DC1` exits 0 with `M1=177 M2=168 M3a=630 M3b=354`.

### Re-pin (2026-12-17) — M227 slice 3 direct-machine fast-path DM5 and NA1 fixtures

The M227 slice 3 DM5 fixture additions in `tests/direct-machine-fast-path-contract.sh` and the NA1
adjacent/non-adjacent update in `tests/native-abort-contract.sh` re-pinned the M1, M2, M3a and M3b
totals on 2026-12-17, measured with the unchanged detector over
`LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under `LC_ALL=C` on the working tree
based at `03206ed1c5bc1f24b9ba0acb96f2c05585453408` (uncommitted at measurement time:
`LeanIn/Async.lean`, `tests/direct-machine-fast-path-contract.sh`,
`tests/direct-machine-fast-path-contract.md`, `tests/native-abort-contract.sh`,
`tests/native-abort-contract.md`, `tests/machine-await-contract.md`,
`tests/dogfood-census-contract.sh`, `tests/dogfood-census-contract.md`). Old → new values: M1
`177 → 180`, M2 `168 → 172`, M3a `630 → 632`, M3b `354 → 358`, sum `1329 → 1342`; the scope remains
184 files. The old values remain recorded above as withdrawn rather than erased. Measured per-file
provenance:

- `tests/direct-machine-fast-path-contract.sh`: slice 2 `2/0/0/4` → current `5/0/2/8`. New M1
  lines: `:3520` (`awaitJoin5` continuation lambda `⟨fun k ctx => do`), `:4023` (pinned arm body
  lambda) and `:4132` (pinned stop handler body lambda). New M2 lines: none. New M3a lines: `:4022`
  (`let body : LeanIn.Task.EAsync IO.Error (Except IO.Error Nat)`) and `:4138` (the abort placement
  `LeanIn.Task.EAsync` annotation). New M3b lines: `:3519` (`awaitJoin5` typed `Task.Async`),
  `:3602` (custom-runner program), `:3964` and `:3988` (the two public spawn/await parity reference
  programs).
- `tests/native-abort-contract.sh`: slice 2 `0/9/0/0` → current `0/13/0/0`. The four net new M2
  lines are shell text in the NA1 detector's diagnose/good-dump controls (`:732`, `:735`, `:739`,
  `:742`; the good-dump `def nbSpawnParent.step` line at `:886` replaces the earlier diagnostic line
  at `:711`); no CPS source line is added. The documented non-source M2 lines therefore increase
  from forty-seven to fifty-one of the 172 M2 lines (thirteen shell text lines in
  `tests/native-abort-contract.sh`).
- `tests/dogfood-census-contract.sh`: `0/0/0/0` before and after this re-pin. Affirmative needle
  (b) (`LeanIn/Test/Control.lean` M1) remains 58; needles (a), (c) and (d), the ported-file arms and
  the migrated-surface arms are unchanged and still hold. Measured on 2026-12-17; `DC1` exits 0
  with `M1=180 M2=172 M3a=632 M3b=358`.

### Re-pin (2026-12-17) — Item B migration final census

The Item B bracket/finalizer migration re-pinned all four totals on 2026-12-17, measured with the
unchanged detector over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` under
`LC_ALL=C` on the Item B working tree based at Item A commit
`b7cfb40917ef569156ecec3b3e04bf3fdfeef562` (uncommitted at measurement time: `LeanIn/Async.lean`,
`LeanIn/Net/Process.lean`, `LeanIn/Test/TracePairing.lean`, `tests/machine-bracket-contract.md`,
`tests/machine-bracket-contract.sh`, `tests/machine-bracket/mb-tracepairing.lean`,
`tests/machine-bracket/mb-process.lean`, `tests/dogfood-census-contract.md`,
`tests/dogfood-census-contract.sh`, and `tests/trace-harness-contract.md`). Old → new values:
M1 `144 → 152`, M2 `136 → 166`, M3a `530 → 533`, M3b `263 → 278`, sum `1073 → 1129`. The old values
remain recorded above and in the re-pin history below as withdrawn rather than erased. Measured
provenance, same detector and scope:

| revision / tree | M1 | M2 | M3a | M3b | sum | scope files |
| --- | --- | --- | --- | --- | --- | --- |
| base `b9ec88b8493b9e88fd1b176dc33f65e44a869aac` | 144 | 136 | 530 | 263 | 1073 | 166 |
| Item A `b7cfb40917ef569156ecec3b3e04bf3fdfeef562` | 153 | 166 | 534 | 278 | 1131 | 167 |
| Item B working tree (this re-pin) | 152 | 166 | 533 | 278 | 1129 | 167 |

Per-file provenance for the in-scope changes:

- `LeanIn/Test/Control.lean`: base `49/50/140/171` → current `58/58/144/186` (all additions are
  Item A's; Item B makes no change). Item A additions: M1 +9 at `:14067`, `:14074`, `:14078`,
  `:14171`, `:14191`, `:14195`, `:14207`, `:14233`, `:14241`; M2 +8 at `:14171`, `:14193`,
  `:14201`, `:14205`, `:14207`, `:14242`, `:14243`, `:14350`; M3a +4 at `:14139`, `:14156`,
  `:14169`, `:14175`; M3b +15 at `:14066`, `:14074`, `:14077`, `:14087`, `:14189`, `:14191`,
  `:14195`, `:14206`, `:14230`, `:14267`, `:14271`, `:14291`, `:14293`, `:14316`, `:14318`.
  Affirmative needle (b) (Control M1) therefore moves `49 → 58`; the known non-source M2 comment
  anchor `LeanIn/Test/Control.lean:7557` is before the additions and stays valid.
- `LeanIn/Test/TracePairing.lean`: base and Item A `2/1/11/2` → current `1/1/10/2`. Item B removes
  M3a line 957 (`let prog : LeanIn.Task.EAsync IO.Error Unit :=`) and M1 line 958 (`⟨fun k ctx =>`)
  as the old local CPS/EAsync stand-in program is replaced by the compiled `async def shapeFinalizer`;
  M2 line 834 is unchanged. Item A made no change to this file.
- `tests/machine-bracket-contract.sh` (added in Item A): current `0/22/0/0`; its 22 M2 lines are
  non-source text, not CPS program declarations: twelve expected-dump heredoc lines at `:624`,
  `:631`, `:798`, `:803`, `:825`, `:828`, `:833`, `:837`, `:840`, `:1231`, `:1234`, `:1394` and ten
  shell string/case-pattern literals at `:654`, `:719`, `:747`, `:925`, `:942`, `:1005`, `:1009`,
  `:1014`, `:1041`, `:1076`.
- Other Item B source changes (`LeanIn/Net/Process.lean`, `LeanIn/Async.lean`), tracked probes under
  `tests/machine-bracket/`, contract pages and docs are outside the census detector's scope and add
  no marker lines. `tests/dogfood-census-contract.md`/`.sh` carry `0/0/0/0` before and after; the
  script's patterns and synthetic strings remain constructed so its own bytes carry no marker
  patterns.

Needle (b) moves `49 → 58`; needles (a), (c) and (d), the ported-file arms (`AsyncFailure.lean`
0/0/0/0, `AsyncRelay.lean` 0/0/0/0, `HandlerService.lean` 0/0/7/1) and the migrated-surface arms
(`TcpClient.lean` 7/5/8/4, `StreamContract.lean` 3/3/13/1, subset 10/8/21/5) are unchanged and still
hold. The known non-source M2 lines move from twenty-five of 136 to **forty-seven of 166**: the
existing twenty-five anchors are unchanged and the 22 non-source lines in
`tests/machine-bracket-contract.sh` are added. DC2–DC5 otherwise remain unchanged and run green in
regression, with DC3–DC5's marker affirmative control now expecting M1 = 58 for
`LeanIn/Test/Control.lean`.

This re-pin is a contract update against the pre-item revision `b7cfb40`, classified `red` there: on
`b7cfb40` (before Item B's `TracePairing.lean` change) the same detector measures `M1 = 153, M2 = 166,
M3a = 534, M3b = 278` (sum 1131, 167 scope files), with `TracePairing.lean` still at `2/1/11/2` and
`Control.lean` already at `58/58/144/186`. With only the re-pinned contract bytes applied, DC1 exits
`1` on its own totals assertions (`total M1: found=153, expected=152` and `total M3a: found=534,
expected=533`); needle (b) = 58, M2 = 166, M3b = 278 and the ported-file arms all hold at `b7cfb40`,
and DC3–DC5 with the 58 control pass there. No cut is staged; the red is produced by Item B's removal
of the two `TracePairing.lean` marker lines and the re-pinned expected values. Measured on 2026-12-17.

### Re-pin (2026-12-17) — final A198 tree census

The complete A198 tree re-pinned the M1 and M3b totals on 2026-12-17, measured on the working tree based at
`6499902cb275e0d8d5ab7e31951e735f27b47da9` (unstaged at measurement time: `LeanIn/Exe/Controls.lean`,
`LeanIn/Net/Udp.lean`, `LeanIn/Runtime/Basic.lean`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Net.lean`,
`LeanIn/Runtime/Scope.lean`, `LeanIn/Test/Control.lean`, `tests/pinned-cross-executor-cancel-contract.md`,
`tests/pinned-cross-executor-cancel-contract.sh`, `tests/process-contract.md`, `tests/process-contract.sh`,
`tests/stop-drain-contract.sh`, `tests/udp-contract.md`, `tests/udp-contract.sh`,
`tests/uds-pinned-contract.md`, `tests/uds-pinned-contract.sh`; staged: `tests/refusal-message-contract.md`,
`tests/refusal-message-contract.sh`; and this census edit). Old → new values: M1 142 → 144,
M2 136 → 136, M3a 530 → 530, M3b 261 → 263, sum 1069 → 1073. The old M1, M3b and sum values remain
recorded in the re-pin history below as withdrawn rather than erased. M2 and M3a were re-measured
unchanged; affirmative needle (b) (`LeanIn/Test/Control.lean` M1) moves from 48 to 49; needles (a), (c)
and (d), the ported-file arms, the migrated-surface arms and the known non-source M2 lines are unchanged
and still hold (twenty-five of the 136 M2 lines).

Only `LeanIn/Test/Control.lean` and `tests/refusal-message-contract.sh` add marker lines in the census
scope. The other changed files in scope carry the same counts before and after (M1/M2/M3a/M3b):
`LeanIn/Exe/Controls.lean` 0/0/0/0, `tests/process-contract.sh` 0/0/0/0,
`tests/pinned-cross-executor-cancel-contract.sh` 0/0/0/2, `tests/stop-drain-contract.sh` 3/7/0/10,
`tests/udp-contract.sh` 3/2/7/0, `tests/uds-pinned-contract.sh` 2/2/17/0, and
`tests/dogfood-census-contract.sh` 0/0/0/0. The changed files outside the census scope — the runtime and
network sources `LeanIn/Net/Udp.lean`, `LeanIn/Runtime/Basic.lean`, `LeanIn/Runtime/Io.lean`,
`LeanIn/Runtime/Net.lean`, `LeanIn/Runtime/Scope.lean` and the contract pages — are not counted by the
detector. The added marker lines are:

- `LeanIn/Test/Control.lean` M1 +1 and M3b +1: the `refusalRunOnLane` RM6 lane-origin probe helper's
  `let prog : Task.Async Unit := ⟨fun k ctx => do` at `:18299`, which carries both a continuation lambda
  and a typed `Task.Async` declaration; M2 +0 and M3a +0. The final RM6 mode additions and the 82-row
  `refusalTable` in the same file add no other marker line (the earlier RM6 helper and table rows carry
  none of the four markers);
- `tests/refusal-message-contract.sh` M1 +1 and M3b +1: the `runOnLane` RM6 lane-origin probe helper's
  `let prog : LeanIn.Task.Async Unit := ⟨fun k ctx => do` at `:395`, which carries both a continuation
  lambda and a typed `Task.Async` declaration; M2 +0 and M3a +0. The file's retained marker lines shift
  with the staged RM6 and table additions without changing their counts: M3a = 6 at `:235`, `:318`,
  `:364`, `:495`, `:510` and `:614`, and M2 = 1 at `:238`.

The added declarations are the public-API RM6 observation probe's genuine typed `Task.Async` computation
and continuation lambda, not aliases or spellings distorted to avoid the census. The detector, affirmative
needles, ported-file arms, migrated-surface arms and known non-source M2 rules are unchanged and all still
hold. Measured on 2026-12-17; `DC1` exited 0 with `M1=144 M2=136 M3a=530 M3b=263`.

### Re-pin (2026-12-17) — adoption-entry and entry-form refusal observations

The adoption-entry and entry-form refusal observation additions re-pinned the M3a total on 2026-12-17,
measured on the working tree based at `352143cc4c496978f40d12eac6fa23a4f0a43cec`
(uncommitted at measurement time: `LeanIn/Exe/Controls.lean`, `LeanIn/Exe/SelfStdioLineDriver.lean`,
`LeanIn/Net/SelfStdio.lean`, `LeanIn/Net/Udp.lean`, `LeanIn/Runtime/Basic.lean`,
`LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Net.lean`, `LeanIn/Test/Control.lean`,
`tests/loop-boundary-contract.md`, `tests/loop-boundary-contract.sh`,
`tests/refusal-message-contract.md`, `tests/refusal-message-contract.sh`,
`tests/run-fresh-carriers-contract.sh`, `tests/run-fresh-contract.sh`,
`tests/self-stdio-line-contract.md`, `tests/self-stdio-line-contract.sh`,
`tests/tcp-released-loop-contract.lean`, `tests/tcp-released-loop-contract.md`,
`tests/tcp-released-loop-contract.sh`, and this census edit).
Old → new values: M1 142 → 142, M2 136 → 136, M3a 526 → 530, M3b 261 → 261, sum 1065 → 1069. The old M3a
and sum values remain recorded in the re-pin history below as withdrawn rather than erased. M1, M2 and M3b
were re-measured unchanged; affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48; needles (a),
(c) and (d), the ported-file arms and the migrated-surface arms are unchanged and still hold, and the known
non-source M2 lines remain twenty-five of the 136 M2 lines, with the `LeanIn/Test/Control.lean` comment anchor
now at `:7557` (the added observation-mode import lines precede it) and the other listed anchors unchanged.

Only `LeanIn/Test/Control.lean` and `tests/refusal-message-contract.sh` add marker lines in the census scope.
The other changed files in scope carry the same counts before and after (M1/M2/M3a/M3b):
`LeanIn/Exe/Controls.lean` 0/0/0/0, `LeanIn/Exe/SelfStdioLineDriver.lean` 0/0/9/0,
`tests/loop-boundary-contract.sh` 0/0/0/0, `tests/run-fresh-carriers-contract.sh` 0/0/1/0,
`tests/run-fresh-contract.sh` 0/0/0/0, `tests/self-stdio-line-contract.sh` 0/0/0/0,
`tests/tcp-released-loop-contract.lean` 5/8/2/0, `tests/tcp-released-loop-contract.sh` 0/0/0/0, and
`tests/dogfood-census-contract.sh` 0/0/0/0. The added marker lines are:

- `LeanIn/Test/Control.lean` M3a +2: the typed `Task.EAsync` observation program `let adoptProg` at `:18102`
  in `refusalRM3` (the public self-stdio adoption program that reads the adopted contexts and closes with
  `Io.closeWait`) and the `refusalStdoutWrite` helper at `:18155` (the public self-stdout write used by the
  RM4 plain and carrier legs);
- `tests/refusal-message-contract.sh` M3a +2: the typed `Task.EAsync` probe helper `stdoutWrite` at `:353`
  and the RM3 adoption program `let adoptProg` at `:588` in `runRM3`;
- `LeanIn/Test/Control.lean` M1 +0, M2 +0 and M3b +0, and `tests/refusal-message-contract.sh` M1 +0, M2 +0
  and M3b +0: the observation additions add no continuation lambda, no direct `.step ` invocation and no typed
  `Task.Async` declaration. The added `public import LeanIn.Net.Pipe` line at `LeanIn/Test/Control.lean:18`
  moves the earlier observation markers after it by one line without changing their counts
  (`refusalStepWithCtx` `:17747` → `:17748`, `refusalIOBody` `:17812` → `:17813`, `body1` `:17920` → `:17921`,
  `body2` `:17935` → `:17936`). In `tests/refusal-message-contract.sh` the existing `stepWithCtx` M2 line moves
  from `:232` to `:235`, and the existing four M3a lines move to `:232`, `:315`, `:469` and `:484`.

The added declarations are the public-API observation mode and its fixture-carried probe's genuine typed
`Task.EAsync` programs, not aliases or spellings distorted to avoid the census. The detector, affirmative
needles, ported-file arms, migrated-surface arms and known non-source M2 rules are unchanged and all still
hold. Measured on 2026-12-17; `DC1` exited 0 with `M1=142 M2=136 M3a=530 M3b=261`.

### Re-pin (2026-12-17) — refusal-message observation additions

The refusal-message observation mode and its pinned contract shell re-pinned the M2 and M3a totals on
2026-12-17, measured on the working tree based at `2468aa0c752fa98a5d2bdcdebc567225ecf59791`
(uncommitted at measurement time: `LeanIn/Exe/Controls.lean`, `LeanIn/Test/Control.lean`,
`LeanIn/Net/Tcp.lean`, `LeanIn/Runtime/Io.lean`, `LeanIn/Runtime/Net.lean`,
`tests/refusal-message-contract.md`, `tests/refusal-message-contract.sh`,
`tests/parked-lane-contract.md`, `tests/parked-lane-contract.sh`,
`tests/pinned-client-contract.md`, `tests/pinned-client-contract.sh`,
`tests/process-contract.md`, `tests/process-contract.sh`,
`tests/stop-drain-contract.md`, `tests/stop-drain-contract.sh`,
`tests/tcp-client-contract.md`, `tests/tcp-client-contract.sh`, and this census edit).
Old → new values: M1 142 → 142, M2 134 → 136, M3a 518 → 526, M3b 261 → 261, sum 1055 → 1065. The old M2,
M3a and sum values remain recorded in the re-pin history below as withdrawn rather than erased. M1 and M3b
were re-measured unchanged; affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48; needles (a),
(c) and (d), the ported-file arms and the migrated-surface arms are unchanged and still hold, and the known
non-source M2 lines remain twenty-five of the 136 M2 lines.

Only `LeanIn/Test/Control.lean` and the new `tests/refusal-message-contract.sh` add marker lines in the
census scope (`tests/*.sh` includes the new shell contract). The other changed files in scope carry the same
counts before and after (M1/M2/M3a/M3b): `LeanIn/Exe/Controls.lean` 0/0/0/0,
`tests/parked-lane-contract.sh` 0/0/0/0, `tests/process-contract.sh` 0/0/0/0,
`tests/pinned-client-contract.sh` 4/3/0/4, `tests/stop-drain-contract.sh` 3/7/0/10,
`tests/tcp-client-contract.sh` 1/1/2/0, and `tests/dogfood-census-contract.sh` 0/0/0/0. The added marker
lines are:

- `LeanIn/Test/Control.lean` M2 +1: the direct `.step ` invocation at `:17750` in `refusalStepWithCtx`
  (`a.step (fun r _ => cell.atomically do set (some r)) ctx`), which drives a public `Task.EAsync` under an
  explicit public context;
- `LeanIn/Test/Control.lean` M3a +4: the typed `Task.EAsync` parameter annotation of `refusalStepWithCtx` at
  `:17747`, the `refusalIOBody` declaration at `:17812`, and the accepted and refused strict-placement body
  declarations `let body1` at `:17920` and `let body2` at `:17935` in RM5;
- `LeanIn/Test/Control.lean` M1 +0 and M3b +0: the observation mode adds no continuation lambda and no
  typed `Task.Async` declaration;
- `tests/refusal-message-contract.sh` M2 +1: the direct `.step ` invocation at `:232` in the probe's
  `stepWithCtx` helper (`a.step (fun r _ => cell.atomically do set (some r)) ctx`);
- `tests/refusal-message-contract.sh` M3a +4: the typed `Task.EAsync` parameter annotation of `stepWithCtx`
  at `:229`, the `ioBody` declaration at `:312`, and the accepted and refused strict-placement body
  declarations `let body1` at `:426` and `let body2` at `:441`;
- `tests/refusal-message-contract.sh` M1 +0 and M3b +0: the fixture-carried probe adds no continuation lambda
  and no typed `Task.Async` declaration.

The added declarations and direct step invocations are the public-API observation mode and its fixture-carried
probe's genuine typed `Task.EAsync` programs and context-stepping helper, not aliases or spellings distorted
to avoid the census. The detector, affirmative needles, ported-file arms, migrated-surface arms and known
non-source M2 rules are unchanged and all still hold. Measured on 2026-12-17; `DC1` exited 0 with
`M1=142 M2=136 M3a=526 M3b=261`.

### Re-pin (2026-12-17) — migrated-surface cutover final census

The final migrated-surface cutover state re-measured the four totals on 2026-12-17 on the tree based at
`887a30cd5f3a371fd89f10f8ff584c6b5a744e2d` plus this census and documentation edit (the edited documentation,
`AGENTS.md` and this contract page are not in the marker-count scope; `tests/dogfood-census-contract.sh`
changes scenario code only and still contributes 0/0/0/0 marker lines, so the measured totals and per-file
arms are unchanged). The measured values are unchanged: M1 142, M2 134, M3a 518, M3b 261, sum 1055. The migrated-surface
per-file arms are `LeanIn/Exe/TcpClient.lean` 7/5/8/4 and `LeanIn/Exe/StreamContract.lean` 3/3/13/1
(M1/M2/M3a/M3b), summing to 10/8/21/5 over the migrated-surface subset. Affirmative needles (a)–(d), the
ported-file arms, the four same-run needle counts and the known non-source M2 lines are unchanged and still
hold; `DC1` exited 0 with `M1=142 M2=134 M3a=518 M3b=261`, and `DC3`/`DC4` pin the two migrated-surface arms.
Measured on 2026-12-17.

### Re-pin (2026-12-17) — Pinned.race2 and PRS2 retirement

The retirement of `Pinned.race2`, the `pinnedrace2` mode and scenario `PRS2` re-pinned the M3a total on 2026-12-17, measured on the working tree based at `236d214f32ff0eb432106a4fd5a706d10918a521` (uncommitted at measurement time: `LeanIn/Runtime/Net.lean`, `LeanIn/Exe/TcpClient.lean`, `tests/tcp-client-contract.md`, `tests/tcp-client-contract.sh`, the owned/shared documentation updates, and this census edit). Old → new values: M1 142 → 142, M2 134 → 134, M3a 522 → 521, M3b 261 → 261, sum 1059 → 1058. The old M3a and sum values remain recorded above as withdrawn rather than erased. M1, M2 and M3b were re-measured unchanged; affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48; needles (a), (c) and (d), the ported-file arms, and the known non-source M2 lines are unchanged.

Only `LeanIn/Exe/TcpClient.lean` removes a marker line: M3a −1, the deleted private `pinnedOwnerAsync` declaration (`:471` before deletion), which was race2-only. The deleted `runPinnedRace2` and its helpers carried no other census markers, `tests/tcp-client-contract.sh` loses no marker lines (the PRS2 detector/self-test/fixture carry none, and its PB helpers at `:428`/`:431`/`:433` are retained), and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this edit. Measured on 2026-12-17.

### Re-pin (2026-12-17) — migrated TcpClient mode programs

The migration of the bounded, unpinned `TcpClient` programs (`exchange`, `reportConnect`, and the inner
programs of the `v6`, `host`, `refused`, `deadline` and `closeserial` modes) to compiled `async def` machines
re-measured the four totals on 2026-12-17 against `LeanIn/Exe/TcpClient.lean` on the working tree based at
`3f65d846ef6edd1786c20e7823831bdb1f434d84` (uncommitted at measurement time: `LeanIn/Exe/TcpClient.lean`
and this census edit). Old → new values: M1 142 → 142, M2 134 → 134, M3a 521 → 521, M3b 261 → 261,
sum 1058 → 1058. No pinned value or pinned script total changes. The four marker counts in
`LeanIn/Exe/TcpClient.lean` itself are 7/5/8/4 before and after the edit: the migrated declarations keep
the existing CPS adapters and resident programs in place, and the new `async def` machine declarations and
typed state bindings carry none of the four markers. Affirmative needles (a)–(d), the ported-file arms and
the known non-source M2 lines are unchanged and still hold, and `tests/dogfood-census-contract.sh` carries
0/0/0/0 before and after this edit. Measured on 2026-12-17; `DC1` exited 0 with
`M1=142 M2=134 M3a=521 M3b=261`.

### Re-pin (2026-12-17) — migrated StreamContract consumer programs

The migration of the bounded, unpinned `StreamContract` programs (the inner `fake`, `fake-close-refused`
and `tcp` mode programs) to compiled `async def` machines re-pinned the M3a total on 2026-12-17, measured
on the working tree based at `05b21aec65097b80eb78705199b9f18b80303fb3` (uncommitted at measurement time:
`LeanIn/Exe/StreamContract.lean` and this census edit). Old → new values: M1 142 → 142, M2 134 → 134,
M3a 521 → 518, M3b 261 → 261, sum 1058 → 1055. The old M3a and sum values remain recorded above as
withdrawn rather than erased. M1, M2 and M3b were re-measured unchanged; affirmative needle (b)
(`LeanIn/Test/Control.lean` M1) remains 48; needles (a), (c) and (d), the ported-file arms, and the known
non-source M2 lines are unchanged and still hold.

Only `LeanIn/Exe/StreamContract.lean` removes marker lines: M3a −3, the three removed CPS program
declarations `let prog : Task.EAsync …` of the `runFake` close-refused branch (`:246` before deletion),
the `runFake` fake branch (`:256` before deletion) and `runTcp` (`:285` before deletion). The per-file
marker counts in `LeanIn/Exe/StreamContract.lean` are 3/3/16/1 before and 3/3/13/1 after the edit; the
new `async def` machine declarations (`fakeCloseRefusedProgram`, `fakeProgram`, `runTcpProgram`) and
their typed state bindings carry none of the four markers, and the retained CPS programs (`Fake.*`, the
generic read/write helpers, the adapters, `runTcpRecv`, `pinnedProgram`/`runPinned` and
`pipeProgram`/`runPipe`) are unchanged. `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and
after this edit. Measured on 2026-12-17; `DC1` exited 0 with `M1=142 M2=134 M3a=518 M3b=261`.

### Re-pin (2026-12-17) — machine-await contract additions

The pinned-body machine-await contract addition re-pinned the M1, M3a and M3b totals on 2026-12-17, measured
on commit `6c47abe5418013f0e4995725cd459c3c09444bba` (the added `tests/machine-await-contract.md` and
`tests/machine-await-contract.sh`; only the shell fixture is in the census scope) plus this documentation
and census edit on the working tree (docs, `AGENTS.md` and this contract page add no scope marker lines).
Old → new values: M1 131 → 142, M2 134 → 134, M3a 517 → 522, M3b 255 → 261, sum 1037 → 1059; the old M1,
M3a, M3b and sum values remain recorded here as withdrawn rather than erased. M2 was re-measured unchanged,
affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48, needles (a), (c) and (d) and the
ported-file arms are unchanged, and the known non-source M2 lines remain twenty-five of the 134 M2 lines
(the sixteen listed below plus the nine shell text lines in `tests/native-abort-contract.sh`).

Only `tests/machine-await-contract.sh` adds marker lines; `tests/machine-await-contract.md`,
`LeanIn/Test/Control.lean`, `LeanIn/Exe/*.lean`, `LeanIn/Test/*.lean` and every other test fixture add
none, and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this edit. The added marker
lines in `tests/machine-await-contract.sh` are:

- M1 +11: the continuation lambdas at `:363`, `:509`, `:515`, `:523`, `:672`, `:1086`, `:1185`, `:1287`,
  `:1407`, `:1525` and `:1654` (the temporary caller's scripted operation, gate helpers, typed aborts and
  hand-written runner bodies);
- M2 +0: the fixture uses no direct `.step ` invocation;
- M3a +5: the typed `LeanIn.Task.EAsync IO.Error` declarations at `:1086`, `:1292`, `:1412`, `:1530` and
  `:1659` (the abort wrapper and the hand-written `runWithAbort` runners);
- M3b +6: the typed `LeanIn.Task.Async (Except IO.Error Unit)` declarations at `:671`, `:724`, `:773`,
  `:1184`, `:1226` and `:1344` (the scripted operation step, the parent-machine operation parameters
  and the scripted operation value).

The added lines are the public-API observation caller's genuine typed `Task.EAsync`/`Task.Async` programs
and continuation lambdas, not aliases or spellings distorted to avoid the census. The detector, affirmative
needles, ported-file arms and known non-source M2 rules are unchanged and all still hold. Measured on
2026-12-17.

### Re-pin (2026-12-16) — A197 group drain observation additions

The A197 group-route drain contract observation additions re-pinned the M3a and M3b totals on 2026-12-16,
measured on base `24d9501dbe3665a8013de676ebe4f7ac38006667` plus the working-tree S1/S2 changes
(`LeanIn/Runtime/Net.lean`, `LeanIn/Test/Control.lean`, `tests/drain-contract.md`, `tests/drain-contract.sh`).
Old → new values: M1 131 → 131, M2 134 → 134, M3a 513 → 515, M3b 253 → 255, sum 1031 → 1035; the old
M3a, M3b and sum values remain recorded here as withdrawn rather than erased. M1 and M2 were re-measured
unchanged, affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 48, needles (a), (c) and (d)
and the ported-file arms are unchanged, and the known non-source M2 lines remain twenty-five of the 134 M2
lines (the sixteen listed below plus the nine shell text lines in `tests/native-abort-contract.sh`).

Only `LeanIn/Test/Control.lean` adds marker lines; the new `tests/drain-contract.sh` carries 0/0/0/0 in
M1/M2/M3a/M3b, and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this edit. The
added marker lines in `LeanIn/Test/Control.lean` are:

- M3a +2: the typed `Task.EAsync` declarations `let bodyAsync : Task.EAsync IO.Error Unit := do` at
  `:16000` (`dcpSharedFiniteHandler`) and `:16052` (`dcpSharedUnboundedHandler`);
- M3b +2: the typed `Task.Async` declarations `let cleanupAsync : Task.Async Unit := do` at `:16008`
  (`dcpSharedFiniteHandler`) and `:16060` (`dcpSharedUnboundedHandler`);
- M1 +0 and M2 +0: the drain-contract observation drivers use no continuation lambda and no direct
  `.step ` invocation.

The added declarations are the public-API observation drivers' typed shared-body and cleanup
computations, not aliases or spellings distorted to avoid the census. The detector, affirmative needles,
ported-file arms and known non-source M2 rules are unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — DRAIN combinator observation additions

The DRAIN episode-drain combinator observation additions re-pinned the M3a total on 2026-12-16, measured
on base `b5d23e7d5781085198bfaa452b1230e7310e7d54` plus S1 commit
`31ad2b35d015efce1324ae0ff4563c716b381783` and S2 commit
`fd9b75b817f1e43b07eba391b946a773f1d755ed`, with the S3 documentation and census edits on top (they add
no marker lines in any scope file). Old → new values: M1 130 → 130, M2 125 → 125, M3a 501 → 512, M3b
245 → 245, sum 1001 → 1012; the old M3a and sum values remain recorded above as withdrawn rather than
erased. M1, M2 and M3b were re-measured unchanged, affirmative needle (b) (`LeanIn/Test/Control.lean`
M1) remains 47, and the known non-source M2 lines remain sixteen of the 125 M2 lines.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/drain-combinator-contract.sh` is new and carries
0/0/0/0 in M1/M2/M3a/M3b, and `tests/dogfood-census-contract.sh` carries 0/0/0/0 before and after this
edit. The added M3a lines in `LeanIn/Test/Control.lean` are:

- M3a +8 from S1: the typed `Task.EAsync IO.Error Unit` helpers at `:15179` (`drainGateMarker`) and
  `:15184` (`drainGateAwait`), and the typed `Task.EAsync IO.Error String` observation program
  declarations at `:15209` (DR1), `:15269` (DR2), `:15321` (DR3), `:15384` (DR4), `:15454` (DR5) and
  `:15554` (DR6);
- M3a +3 from S2: the typed `LeanIn.Task.EAsync IO.Error String` observation program declaration at
  `:15705` and its `acceptReq` helper at `:15706` in DR7, and the typed
  `LeanIn.Task.EAsync IO.Error String` observation program declaration at `:15785` in DR8.

The added lines are the public-API observation drivers and their typed helpers, not aliases or spellings
distorted to avoid the census. The detector, affirmative needles, ported-file arms and known non-source M2
rules are unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — merged M3C and A189 additions

The merged collector combining the M3C completion-callback work and the A189 cancellation work re-pinned
the four totals on 2026-12-16: M1 125 → 130, M2 106 → 125, M3a 483 → 501, M3b 227 → 245, sum
941 → 1001, with affirmative needle (b) at 47 in `LeanIn/Test/Control.lean`. The old totals remain
recorded above as withdrawn rather than erased; the detector, arms and needles are unchanged.

### Re-pin (2026-12-16)

The M3a total was re-pinned from 440 to 450 after measurement on the 0.20.0 line; the old value was pinned at
`d776e9b` and remains recorded here as withdrawn rather than erased. M1 (117), M2 (102) and M3b (221) were
re-measured unchanged; the ported-file arms, affirmative needles and known non-source M2 lines all still hold.
The ten added M3a lines landed after the pin on two of the four post-pin feature commits:
`8f0059d` added nine in `LeanIn/Exe/SelfStdioLineDriver.lean` (`:43`, `:123`, `:194`, `:226`, `:271`, `:348`,
`:389`, `:394`, `:432`) and was merged through `0cc8050`; `bd5acf7` added one in
`LeanIn/Exe/LoopBoundaryDriver.lean` (`:84`) and was merged through `c694478`. The other two named post-pin
commits, `d21827f` and `2260f6a`, added no M3a lines on the measured scope. Measured on 2026-12-16.

### Re-pin (2026-12-16) — M1 pairing-oracle additions

The M1 reference-CPS pairing-oracle additions re-pinned the four totals on 2026-12-16, measured on base
`335275db0d2047f8f732cf7fc52d538a5bfe8083` plus the reference-CPS pairing additions dated
2026-12-16. Old → new values: M1 117 → 119, M2 102 → 103, M3a 450 → 461, M3b 221 → 223, sum 890 → 906.

Only `LeanIn/Test/TracePairing.lean` adds marker lines; `LeanIn/Exe/TracePairing.lean` adds no marker lines.
The added marker lines in `LeanIn/Test/TracePairing.lean` are:

- M1 +2: the continuation lambdas in `shapeSpawnAwaitRef` and in `runFinalizerCompiled`
  (`shapeSpawnAwaitRef`'s genuine continuation lambda and the local program literal in `runFinalizerCompiled`);
- M2 +1: the direct `.step ` invocation in `shapeSpawnAwaitRef`;
- M3a +11: the declarations `shapeLinearRef`, `shapeResultRef`, `shapeTryCatchRef`, `shapeCalleeRef`,
  `shapeMachineCallRef`, `shapeSpawnChildRef`, `shapeSpawnAwaitRef`, `shapeFinalizerBodyRef`,
  `shapeFinalizerBodyRaiseRef`, `shapeFinalizerRef`, and the local `prog : LeanIn.Task.EAsync ...` in
  `runFinalizerCompiled`;
- M3b +2: the declarations `scripted` and `shapeFinalizerFinRef`.

The added reference CPS forms are genuine typed declarations, not aliases or spellings distorted to avoid the
census, and the spawn-await reference keeps its continuation lambda and direct step invocation. The detector,
affirmative needles, ported-file arms and known non-source M2 rules are unchanged and all still hold.

### Re-pin (2026-12-16) — M2 raise-pairing additions

The compiled-versus-reference raise-pairing additions re-pinned the M3a total on 2026-12-16, measured on
base `c121fa5926b935b466d2160f9a281941951feb81` plus the raise-pairing additions dated 2026-12-16.
Old → new values: M3a 461 → 464, sum 906 → 909; the old M3a and sum values remain recorded here as
withdrawn rather than erased. M1 (119), M2 (103) and M3b (223) were re-measured unchanged.

Only `LeanIn/Test/Control.lean` adds marker lines; no other file in the scope changes a marker count.
The three added M3a lines are the reference CPS declarations:

- M3a +3: `vePairHandlerSelectionRef` at `LeanIn/Test/Control.lean:12327`, `vePairRethrowRef` at
  `LeanIn/Test/Control.lean:12392`, and `vePairCloseTailRef` at `LeanIn/Test/Control.lean:12452`, each
  declared with the explicit signature `: LeanIn.Task.EAsync VePairError Unit`.

The added reference CPS forms are genuine typed declarations, not aliases or spellings distorted to avoid
the census. The detector, affirmative needles, ported-file arms and known non-source M2 rules are
unchanged and all still hold.

### Re-pin (2026-12-16) — parked-lane attach control additions

The parked-lane attach additions re-pinned the four totals on 2026-12-16, measured on merged collector
`384b56736658a342f49e928b1a9fcd578b808602` (merge `08dc609` of branch `wi/a195` over base
`335275db0d2047f8f732cf7fc52d538a5bfe8083` plus the reference-CPS pairing and raise-pairing additions).
Old → new values: M1 119 → 125, M2 103 → 106, M3a 464 → 483, M3b 223 → 227, sum 909 → 941.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/parked-lane-contract.sh` adds no marker lines.
The parked-lane observation drivers (`PK1`–`PK4`) and their typed helpers add M1 +6, M2 +3, M3a +19 and
M3b +4 in `LeanIn/Test/Control.lean`, including the six continuation lambdas counted by affirmative
needle (b), which moves from 36 to 42. The added forms are the public-API observation drivers, their
typed helper declarations and their direct step invocations, not aliases or spellings distorted to avoid
the census. The detector, affirmative needles, ported-file arms and known non-source M2 rules are
unchanged and all still hold. Measured on 2026-12-16.

### Re-pin (2026-12-16) — A189 S1 cancellation observation additions

The A189 S1 task-layer cancellation additions re-pinned the M2 and M3b totals on 2026-12-16, measured on
base `93842f38edf1c2c6e8eb16341ee243bf9ac43600` plus the A189 S1 `LeanIn/Test/Control.lean` additions.
Old → new values: M1 125 → 125, M2 106 → 109, M3a 483 → 483, M3b 227 → 234, sum 941 → 951. The old M2,
M3b and sum values remain recorded here as withdrawn rather than erased. M1 and M3a were re-measured
unchanged, and affirmative needle (b) (`LeanIn/Test/Control.lean` M1) remains 42.

Only `LeanIn/Test/Control.lean` adds marker lines; the new shell contracts
`tests/cancel-handler-contract.sh` and `tests/cancel-finalizer-contract.sh` add no marker lines in any
class, and `tests/dogfood-census-contract.sh` itself adds none. The added marker lines in
`LeanIn/Test/Control.lean` are:

- M2 +3: direct `.step` invocations at `:8692` and `:8701` in the CF7a script and `:8767` in the CH1
  never-parked control;
- M3b +7: typed `Task.Async` declarations at `:8519`, `:8540`, `:8564` in the CF7a script, `:8650`,
  `:8679`, `:8686` in the CH1 observation driver, and `:8764` in the CH1 never-parked control.

The CF7a and CH1 observation drivers are the public-API task-layer cancellation scripts that the new
task-layer cancellation contracts exercise; they are genuine typed `Task.Async` programs and direct
step invocations, not aliases or spellings distorted to avoid the census. M1 +0: the new driver lines use
no continuation lambdas, so the Control.lean M1 count and needle (b) stay at 42. The detector, affirmative
needles, ported-file arms and known non-source M2 rules are unchanged and all still hold. Measured on
2026-12-16.

### Re-pin (2026-12-16) — A189 S2 scoped-VM cancellation observation additions

The A189 S2 scoped-VM cancellation additions re-pinned the four totals on 2026-12-16, measured on base
`93842f38edf1c2c6e8eb16341ee243bf9ac43600` plus the A189 S1 and S2 `LeanIn/Test/Control.lean` additions,
and equivalently on `9fa4b92` plus the S2 changes. Old → new values: M1 125 → 129, M2 109 → 117,
M3a 483 → 499, M3b 234 → 244, sum 951 → 989. The old values remain recorded here as withdrawn rather than
erased. Affirmative needle (b) (`LeanIn/Test/Control.lean` M1) moves from 42 to 46.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/cancel-handler-contract.sh`,
`tests/cancel-finalizer-contract.sh` and `tests/dogfood-census-contract.sh` add no marker lines in any
class (each measured 0/0/0/0 before and after S2). The added marker lines in `LeanIn/Test/Control.lean` are:

- M1 +4: continuation lambdas at `:14094`, `:14301`, `:14322` in the CH2 launch/release scripts and
  `:14394` in the CH3 phase-d machine launch script;
- M2 +8: the `Ch2Refs.step` helper definition at `:14023` and its seven calls at `:14197`, `:14217`,
  `:14235`, `:14259`, `:14284`, `:14300`, `:14321`. These are Lean source lines matched by the as-is
  `\.step ` detector; none is a continuation invocation or a comment or string literal, and all remain
  in the count under the as-is line rule;
- M3a +16: typed `Task.EAsync` declarations and annotations at `:14031`, `:14093`, `:14094`, `:14198`,
  `:14218`, `:14236`, `:14260`, `:14286`, `:14301`, `:14322`, `:14384`, `:14393`, `:14394`, `:14489`,
  `:14493`, `:14683` (the CH2 setup records and scripts and the CH3 phase-d machine script);
- M3b +10: typed `Task.Async` declarations at `:14542`, `:14556`, `:14604`, `:14617`, `:14620`,
  `:14692`, `:14705`, `:14713`, `:14775`, `:14777` (the CH3 phase-c and phase-d scripts and driver run
  expressions).

The CH2 and CH3 observation drivers are the public-API scoped-VM cancellation scripts that the new
cancellation contracts exercise; they are genuine typed `Task.EAsync`/`Task.Async` programs and
continuation lambdas, not aliases or spellings distorted to avoid the census. No S2 addition is a
comment or string literal, so the known non-source M2 list below is unchanged. The detector,
affirmative needles, ported-file arms and known non-source M2 rules are unchanged and all still hold.
Measured on 2026-12-16.

### Re-pin (2026-12-16) — native select observation additions

The native heterogeneous select controls re-pinned the four totals on 2026-12-16, measured on base
`b5d23e7d5781085198bfaa452b1230e7310e7d54` plus the native-select control additions in
`LeanIn/Test/Control.lean` in worktree `wi/a170`. Old → new values: M1 130 → 131, M2 125 → 125,
M3a 501 → 502, M3b 245 → 251, sum 1001 → 1009. Affirmative needle (b) (`LeanIn/Test/Control.lean` M1)
moves from 47 to 48. The old totals remain recorded above as withdrawn rather than erased.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/dogfood-census-contract.sh` adds no marker
lines in any class. The added marker lines in `LeanIn/Test/Control.lean` are:

- M1 +1: the continuation lambda in the `selectAwaitJoin` gate helper at `:15198`;
- M2 +0: the select observation drivers use no direct `.step ` invocation;
- M3a +1: the typed `Task.EAsync` SL5 program declaration at `:15544`;
- M3b +6: typed `Task.Async` declarations at `:15197`, `:15210`, `:15290`, `:15361`, `:15448`,
  `:15537` (the gate helper, the SL1–SL4 drivers and the SL5 controller actor).

The select observation drivers are public-API scripts over fresh `HarnessClock`s and Join cells, with
the SL5 case using the two-worker metered executor; they are genuine typed `Task.Async`/`Task.EAsync`
programs and a continuation helper, not aliases or spellings distorted to avoid the census. The detector,
affirmative needles, ported-file arms and known non-source M2 rules are unchanged and all still hold.
This measurement is on the worktree base plus the select controls above, before the new select contract
shell fixtures land; re-measure DC1 when those fixtures are added.

### Re-pin (2026-12-16) — persistent-read probe observation additions

The persistent-read probe additions re-pinned the four totals on 2026-12-16, measured on the current tree
base `b5d23e7d5781085198bfaa452b1230e7310e7d54` plus the native-select and persistent-read probe controls in
`LeanIn/Test/Control.lean`, including the `tests/select-contract.sh` fixture from slice S1 (which has 0
matches in all four marker classes) and all other shell fixtures in scope. Old → new values: M1 131 → 131,
M2 125 → 125, M3a 502 → 502, M3b 251 → 253, sum 1009 → 1011. The old M3b and sum values remain recorded
above as withdrawn rather than erased. Affirmative needle (b) (`LeanIn/Test/Control.lean` M1) stays 48.

Only `LeanIn/Test/Control.lean` adds marker lines; `tests/select-contract.sh` and
`tests/dogfood-census-contract.sh` add no marker lines in any class (each measured 0/0/0/0). The added
marker lines in `LeanIn/Test/Control.lean` are:

- M1 +0: the persistent-read probe helpers and drivers use no continuation lambda;
- M2 +0: the persistent-read probe helpers and drivers use no direct `.step ` invocation;
- M3a +0: the persistent-read probe helpers and drivers declare no typed `Task.EAsync` program;
- M3b +2: typed `Task.Async` program declarations at `:15646` (`persistentReadPR1`) and `:15729`
  (`persistentReadPR2`), each `let program : Task.Async String := do`.

The persistent-read probe observation drivers and their `persistentReadLive`/`persistentReadWinner`
helpers are public-API scripts over a fresh `HarnessClock` and in-process `Join` cells; the repeated-cycle
driver's local `runCycles` recursion declares no additional typed marker line, and the two added
declarations are genuine typed `Task.Async` programs, not aliases or spellings distorted to avoid the
census. The detector, affirmative needles, ported-file arms and known non-source M2 rules are unchanged
and all still hold. Measured on 2026-12-16.

### Ported-file arms

The ported programs are fully machine-form, so their files carry no CPS markers; `HandlerService.lean` keeps its residue programs (`HS2`/`HS3`/`HS6`/`HS7` and the helpers they consume), so its arm is a pinned nonzero.

| file | M1 | M2 | M3a | M3b |
| --- | --- | --- | --- | --- |
| `LeanIn/Exe/AsyncFailure.lean` | 0 | 0 | 0 | 0 |
| `LeanIn/Exe/AsyncRelay.lean` | 0 | 0 | 0 | 0 |
| `LeanIn/Exe/HandlerService.lean` | 0 | 0 | 7 | 1 |

`HandlerService.lean`'s matching lines are `:47`, `:50`, `:66`, `:176`, `:235`, `:399`, `:434`: line `:47` carries both declarations (`liftA`), so it is one of the 7 M3a lines and the single M3b line; the remaining lines are the `liftIO`/`yield0` helpers (`:50`, `:66`) and the residue HS2/HS3/HS6/HS7 programs (`:176`, `:235`, `:399`, `:434`).

### Migrated-surface arms

The migrated-surface subset is the two executable files whose machine-expressible unpinned programs are now
compiled machines: `LeanIn/Exe/TcpClient.lean` and `LeanIn/Exe/StreamContract.lean`. These arms are distinct
from the fully-ported files above: neither executable is zero, because the deliberately resident CPS residue
recorded under "Why each residue program stays" remains in each file. The arms were measured on 2026-12-17 on
the final migrated-surface cutover tree based at `887a30cd5f3a371fd89f10f8ff584c6b5a744e2d` (total
M1 = 142, M2 = 134, M3a = 518, M3b = 261, sum 1055), with the per-file counts:

| file | M1 | M2 | M3a | M3b |
| --- | --- | --- | --- | --- |
| `LeanIn/Exe/TcpClient.lean` | 7 | 5 | 8 | 4 |
| `LeanIn/Exe/StreamContract.lean` | 3 | 3 | 13 | 1 |

The two per-file arms are pinned by the existing machine-form scenarios: `DC3` asserts the `TcpClient.lean`
arm 7/5/8/4 and `DC4` asserts the `StreamContract.lean` arm 3/3/13/1, each in the same fixture run as its
declaration-form checks. The combined migrated-surface subset check — scenario `DC5` over both files, their
subset sum 10/8/21/5, the two exact table rows above, and the migrated-surface subset residue reasons — is
pinned in the census fixture with same-run affirmative and synthetic detector-validity controls, and the
Running section lists `DC1`–`DC5`.

### Known non-source M2 lines

Forty-seven of the 166 M2 lines are not CPS source text and remain in the count under the as-is line rule: the sixteen listed below, the nine shell text lines in `tests/native-abort-contract.sh` (two `printf` diagnostic string literals at `:707` and `:711`, and seven lines in the NA1 detector's synthetic `#print` dump and near-miss heredoc at `:724`, `:742`, `:776`, `:805`, `:861`, `:895` and `:918`), and the 22 non-source lines in `tests/machine-bracket-contract.sh` (twelve expected-dump heredoc lines at `:624`, `:631`, `:798`, `:803`, `:825`, `:828`, `:833`, `:837`, `:840`, `:1231`, `:1234`, `:1394` and ten shell string/case-pattern literals at `:654`, `:719`, `:747`, `:925`, `:942`, `:1005`, `:1009`, `:1014`, `:1041`, `:1076`).

- three comment lines: `LeanIn/Test/Control.lean:7557`, `tests/join-fast-path.sh:29`, `tests/stop-drain-contract.sh:3381`;
- thirteen shell string literals: `tests/stop-drain-contract.sh:3384`, `tests/stop-drain-contract.sh:3387`, `tests/vm-errors-contract.sh:486`, `tests/vm-errors-contract.sh:509`, `tests/vm-errors-contract.sh:519`, and the eight MC3 detector/self-control string literals in `tests/machine-composition-contract.sh:644`, `:669`, `:733`, `:749`, `:756`, `:761`, `:768`, `:790`;
- twenty-two shell expected-dump/case-pattern lines in `tests/machine-bracket-contract.sh`: `:624`, `:631`, `:798`, `:803`, `:825`, `:828`, `:833`, `:837`, `:840`, `:1231`, `:1234`, `:1394`, `:654`, `:719`, `:747`, `:925`, `:942`, `:1005`, `:1009`, `:1014`, `:1041`, `:1076`.

The source-only alternative (M2 = 131 excluding comments, or 109 excluding comments and string literals) was considered and rejected: comment- and string-aware exclusion is fragile in shell heredoc text, while the as-is rule is mechanical and byte-reproducible. Any edit touching those lines updates the expected count in the same commit as the edit.

### Affirmative needles

The same run and the same detector evaluate four affirmative needles, each of which must report at least one hit before the absence arms and totals are read, so a detector that matches nothing cannot pass:

- **(a) `cpsEcho` M3a declaration at `LeanIn/Exe/DefuncEcho.lean:113`.** `grep -nE ': (LeanIn\.)?Task\.EAsync' LeanIn/Exe/DefuncEcho.lean` reports line 113, the `partial def cpsEcho … : Task.EAsync IO.Error Unit := do` declaration. The fixture checks that line 113 matches M3a and names `cpsEcho`.
- **(b) M1 = 58 in `LeanIn/Test/Control.lean`.** `grep -c '⟨fun' LeanIn/Test/Control.lean` reports `58` (for example `:1737`).
- **(c) 10 typed-declaration lines in `LeanIn/Test/AwaitControl.lean`** at `:411`, `:463`, `:499`, `:504`, `:567`, `:574`, `:583`, `:713`, `:779`, `:811`. `grep -nE ': (LeanIn\.)?Task\.EAsync|: (LeanIn\.)?Task\.Async' LeanIn/Test/AwaitControl.lean | cut -d: -f1` reports exactly those ten lines.
- **(d) Heredoc needle `tests/multi-chunk-read-contract.sh`.** M1 = 1 and M2 = 1, both at `:162`; M3a = 5 at `:151`, `:154`, `:157`, `:160`, `:199`:
  - `grep -n '⟨fun' tests/multi-chunk-read-contract.sh`
  - `grep -nE '\.step ' tests/multi-chunk-read-contract.sh`
  - `grep -nE ': (LeanIn\.)?Task\.EAsync' tests/multi-chunk-read-contract.sh`

---

## Why each residue program stays

The count above pins the end state; this section records the reason each named program stays in hand-written CPS form — the workplan §3 end-state inventory's reasons, from the census this item's plan delivers. Reason classes: N-VM (interpreted escape hatch), N-CTX (hand-written continuation, step or context manipulation), N-CANCEL (cancellation or stop control of a running computation), N-HET (mixed raise families or one-raise-type-per-family limits), N-SEL (heterogeneous select, registry or JoinSet), N-PIN (owner-lane pinned surfaces), N-API (service or shadow-API contracts returning Task.Async forms).

- `LeanIn/Exe/HandlerService.lean` — HS2, HS3, HS6 and HS7 stay CPS: HS2 needs raw drain spawn and direct gate resolution (N-CANCEL/N-CTX); HS3 the entry-cancel controls (N-API/N-CANCEL); HS6's subject is the CPS `Handler.io` bridge, another item's surface (N-API); HS7 the local owner/cancel controls (N-CTX/N-CANCEL). The typed helper lines the arms count (`liftA`, `liftIO`, `yield0`) are the residue programs' own support.
- `LeanIn/Exe/DefuncEcho.lean` — `cpsEcho` is expressible in the machine form but kept deliberately: it is the CPS reference semantics, the controls' harness, and the CPS arm of every standing measurement (bench cps/async/vm modes) — the no-surface-change rule keeps it. `vmEcho` needs the interpreted escape hatch (N-VM). `acceptLoop` is harness glue: direct `.run` dispatch, monad-lift, and a raw CPS spawn (N-API).
- `LeanIn/Test/AwaitControl.lean` — the four select bodies (SE1–SE4) and the helpers they consume stay CPS: two- and three-branch heterogeneous select over mixed payload types has no compiled equivalent (N-SEL/N-HET; N-CANCEL where the body cancels).
- `LeanIn/Async/Service.lean` — the service shell stays CPS: manual continuation routing through owner-stop registration, completion interception, and shadow-API return contracts (N-API/N-CTX/N-CANCEL/N-HET); the file is another item's surface and untouched by this item.
- The remaining counted lines across the other Exe, Test and tests files are cancellation/context probes, heterogeneous select/registry/JoinSet programs, pinned owner-lane surfaces, interpreted-VM escape hatches, and shadow-API shells — each named per anchor with its class in the census record this plan delivers; they are the interpreted VM's legitimate residue (workplan §3).

**Migrated-surface subset residue.** The entries below account for every remaining marker line and every
deliberately resident CPS program in `LeanIn/Exe/TcpClient.lean` and `LeanIn/Exe/StreamContract.lean`; the
remaining tree-wide counted lines keep the reason statements above, unchanged.

- `LeanIn/Exe/TcpClient.lean` (7/5/8/4) — migrated programs (`exchange` `:215`, `v6Program` `:238`,
  `hostProgram` `:252`, `reportConnect` `:272`, `refusedProgram` `:290`, `deadlineProgram` `:300`,
  `closeSerialProgram` `:1489`) are compiled machines and carry none of the four markers. The residue is:
  - **N-CTX — continuation/error adapters and raw composition:** `toNet` (`:71` M3a, `:73` M1/M2),
    `captureNet` (`:83` M3a, `:85` M1/M2), `mapConnectPinned` (`:513` M3a, `:515` M1/M2) and
    `captureConnectPinned` (`:546` M3a, `:548` M1/M2) hand-write the continuation and error-channel mapping
    between `IO.Error`, `Runtime.Io.ConnectFailure` and `LeanIn.Net.Error`; `signalBefore` (`:95` M3b,
    `:97` M1, `:99` M2) composes a raw signal resolve-then-step continuation, with `neverStop` (`:87–90`) and
    `awaitSignal` (`:101–106`) as its raw `Join`/`Cancel` support.
  - **N-API/N-CTX — typed `EAsync` adapter helpers:** `ioNet` (`:77` M3a) and `ioErr` (`:80` M3a) lift IO
    actions into typed `Task.EAsync` values used by the retained programs and drivers.
  - **N-CTX/N-API — raw actor item and runners:** `actorItem` (`:129–132`, M3b at `:130`) builds a raw
    scheduler item from a `Task.Async` computation and `pushActor` (`:134–137`) pushes it on a pinned lane for
    the retained pinned/stop test modes; `runTyped` (`:183` M3a) is the `Task.EAsync` runner for retained CPS
    modes; the default mode's inner program (`:1667` M3a) stays CPS because it is written in the
    `Net.Tcp.withClient` callback form and driven by a direct `Runtime.run`. `runMachine` (`:198–212`) and
    `runCarrierTyped` (`:172–181`) are machine/loop drivers, and `runV6` (`:265`), `runHost` (`:268`),
    `runRefused` (`:310`), `runDeadline` (`:313`) and `runCloseSerial` (`:1519`) are IO wrappers over the
    compiled machines.
  - **N-CTX/N-CANCEL — raw stop/cancellation choreography:** `runStop` (`:1419–1449`), `runCloseSaturated`
    (`:1454–1486`) and `runClose` (`:1522–1555`) stage parked reads, second-reader refusal, submission-queue
    saturation and close-join ordering with raw `Join`/`Cancel`/`Async.spawn` steps. `runClose`'s `readRun`
    (`:1530` M3b, `:1531` M1/M2) and `writeRun` (`:1535` M3b, `:1536` M1/M2) are hand-written continuation
    wrappers around the parked read and write operations.
  - **N-PIN — owner-lane capability modes:** `runPinnedHost` (`:318`), `runPinnedHostFail` (`:438`),
    `runPinnedHostStall` (`:456`), `runPinnedHostDeadline` (`:478`), `runPinnedHostEmpty` (`:490`),
    `runPinnedBody` (`:554`), `runPinnedBodyLost` (`:627`), `runPinnedBodyRefuse` (`:707`),
    `runPinnedBodyRetry` (`:1028`), `runPinnedRecvStop` (`:818`), `runPS1` (`:1133`), `runPS2` (`:1310`),
    `runPS3` (`:1366`), `runPhc1` (`:1559`) and `runPhc2` (`:1588`) drive `PinnedClient`/`connectPinned`
    owner-stop-capability surfaces that a non-pinned compiled machine's `awaitOp` context cannot supply (no
    owner identity or stop capability); `pinnedStreamRecv?` (`:1296–1304`) is the `PinnedClient.connectedStream`
    field lookup they consume. These programs carry no marker line of their own and are recorded by program and
    anchor.
  - **N-CTX/N-API — harness, resolver and predicate helpers:** `Event` (`:108–121`), `putOpt`/`takeOpt`
    (`:123–127`), the scripted resolvers (`:139–170`), `ipv6Loopback` (`:193–194`), `modeErrorName`/
    `modeErrorDetail` (`:51–67`), `modeHexDigit`/`modeHex` (`:502–511`), `causeText`/`connectFailureName`/
    `connectFailureDetail`/`pinnedRecvKind` (`:522–543`) are IO harnesses and record helpers, not
    machine-expressible programs.
- `LeanIn/Exe/StreamContract.lean` (3/3/13/1) — migrated programs (`fakeCloseRefusedProgram` `:240`,
  `fakeProgram` `:256`, `runTcpProgram` `:326`) are compiled machines and carry none of the four markers. The
  residue is:
  - **N-CTX/N-HET — adapters and capture:** `ioAct` (`:48` M3a), `netAct` (`:51` M3a), `toNet` (`:55` M3a,
    `:56` M1/M2) and `capture` (`:60` M3a, `:61` M1/M2) hand-write the continuation and raise-family mapping
    between `IO.Error`, `LeanIn.Net.Error` and value-carried `Except`.
  - **N-API/N-HET — `ConnectedStream` field implementations and test wrappers:** `Fake.read` (`:95` M3a),
    `Fake.write` (`:113` M3a), `Fake.flush` (`:123` M3a), `Fake.close` (`:130` M3a), `fakeStream` (`:137–141`),
    `capWrites` (`:185–195`), `capReads` (`:197–203`) and `pipeRecv?` (`:609–615`) implement or forward the
    `ConnectedStream` dictionary fields returning `Task.EAsync` and classify their typed carrier failures.
  - **N-HET — generic raise-family consumers:** `readExactlyAux`/`readExactly` (`:147–165`) and
    `writeAllAux`/`writeAll` (`:169–181`, M3a at `:180`) are parameterized by `ε` over the `ConnectedStream`
    dictionary, so they stay generic rather than fixed to one machine raise family.
  - **N-CTX/N-CANCEL — raw signal and pipe-loop stop choreography:** `tcpNeverStop` (`:207–210`),
    `signalBefore` (`:214` M3b, `:215` M1, `:217` M2), `awaitSignal` (`:219` M3a) and `pipeNeverStop`
    (`:602–605`) compose raw signal resolution and stop ordering; `PipeLatch` (`:534–547`), `PipeLoop`
    (`:551–555`), `startPipeLoop` (`:557–586`) and `stopPipeLoop` (`:588–600`) own the dedicated carrier-loop
    thread, virtual clock and harness-clock stop/reap.
  - **N-CTX/N-CANCEL — `runTcpRecv` inner program:** `runTcpRecv` (`:429–484`) keeps its inner program
    (`:431` M3a) in CPS for raw `signalBefore`/`Task.Async.spawn` stop choreography over the re-typed TCP
    stream dictionary.
  - **N-PIN — pinned consumer:** `pinnedProgram` (`:492` M3a) and `runPinned` (`:522–529`) run the owner-only
    `PinnedClient` chain on one `Runtime.runOn` because the pinned operations require the owner capability.
  - **N-CTX/N-CANCEL — dedicated pipe consumer:** `pipeProgram` (`:617–686`, M3a at `:618`) and `runPipe`
    (`:688–710`) drive the dedicated loop's shared resume and harness-clock advance/stop-first withdrawal
    paths.
  - **N-API — IO harnesses:** `runFake` (`:305–322`), `runTcp` (`:415–425`), `runStub` (`:714–722`),
    `freshFake` (`:227–234`), `reportCloseRefusal` (`:236–238`), `netName` (`:63–71`) and `yesNo` (`:205`) are
    IO wrappers and helpers; `runFake` and `runTcp` invoke the compiled `fakeCloseRefusedProgram`, `fakeProgram`
    and `runTcpProgram` machines.

---

## DC1 — the census count matches the pinned values

**Actor.** The fixture script reading the source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC1`, which runs the detector over the internal tree and the shell fixtures and asserts on its count record. Nothing reaches into private runtime internals and no executable is run.

**Given.** The repository tree, scanned under `LC_ALL=C` over `LeanIn/Exe/*.lean LeanIn/Test/*.lean tests/*.lean tests/*.sh` with the four marker commands above. The affirmative needles and the fifty-one known non-source M2 lines are part of the tree as stated.

**When.** The fixture runs the detector once over the scope, sums the four per-marker line counts, evaluates the four affirmative needles with the same detector, and then reads the totals and the ported-file arms.

**Then.** The four totals equal their pinned values (`M1 = 270`, `M2 = 302`, `M3a = 821`, `M3b = 568`); `LeanIn/Exe/AsyncFailure.lean` and `LeanIn/Exe/AsyncRelay.lean` are zero for all four markers; `LeanIn/Exe/HandlerService.lean` has `M1 = 0`, `M2 = 0`, `M3a = 7`, `M3b = 1`; and all four affirmative needles report their stated hits. On any divergence the fixture exits 1 with its own message naming the marker class (or needle) and the count it found against the count it expected - it never just prints a count. It exits 0 only when every total, arm and needle matches.

**Why.** The census claims a complete end state for the internal CPS programs that fit the compiled machine form. A pinned count makes that claim durable: an unrecorded port, a reverted program, or an edit touching a counted line diverges from the contract and names itself in the failure instead of silently changing the residue.

## Reachability

**Classification: `new surface`.**

The intended boundary — a scenario pinning the internal CPS census count — is genuinely absent at base `16f1878` under any name. Equivalent-exposure check: no existing fixture under `tests/` greps the source tree for CPS markers at base `16f1878`; a search of `tests/*.sh` for source-tree marker scans finds only linker response-file exclusions, and no census fixture exists.

**Base observation.** The detector run at base `16f1878` observed the pre-port totals `M1 = 117`, `M2 = 102`, `M3a = 445`, `M3b = 221`. At base the ported files carried `AsyncFailure.lean` M3a = 1, `AsyncRelay.lean` M3a = 1, and `HandlerService.lean` M3a = 10, M3b = 1 (other markers zero in those three files). The base totals differ from the pinned post-port values by exactly those five ported M3a markers (AsyncFailure `1 → 0`, AsyncRelay `1 → 0`, HandlerService `10 → 7`); M1, M2 and M3b are unchanged between base and the pinned end state. The same base run finds the needles' markers, which is the affirmative control that the detector counts CPS lines it can find.

No pre-fix red is reconstructed: the contract is pinned green on the final bytes.

## Count is a contract

The expected totals, ported-file arms and needle counts are contract values, not snapshots. If a later correction or port moves a file or program out of the CPS column, or an edit touches any counted line (including one of the fifty-one known non-source M2 lines), the expected values in this file and in `tests/dogfood-census-contract.sh` are updated in the same commit as the change that moved it. The fixture script itself is under the `tests/*.sh` scope and contains no line matching any of the four marker detectors.

## Running

```sh
nix develop -c bash tests/dogfood-census-contract.sh DC1
nix develop -c bash tests/dogfood-census-contract.sh DC2
nix develop -c bash tests/dogfood-census-contract.sh DC3
nix develop -c bash tests/dogfood-census-contract.sh DC4
nix develop -c bash tests/dogfood-census-contract.sh DC5
```

`DC1` pins the census totals, ported-file arms and affirmative needles. `DC2` asserts that the retired pinned-selection symbols and contract tokens are absent and that the retirement reason is recorded in the TCP client contract page, gated by same-run affirmative and synthetic detector-validity controls. `DC3` asserts that the migrated `TcpClient` programs carry authored `private async def` machine declarations, that their old plain `private def` declarations are absent, and that the retained per-file marker arm remains pinned, gated by same-run affirmative and synthetic detector-validity controls. `DC4` asserts the same machine-form, plain-def absence and retained per-file marker arm for the migrated `StreamContract` programs, gated by same-run affirmative and synthetic detector-validity controls. `DC5` pins the combined migrated-surface subset marker arms 10/8/21/5, the exact migrated-surface arms table rows, and the migrated-surface residue reasons, gated by same-run affirmative and synthetic detector-validity controls.

## Exit codes

| status | meaning |
| --- | --- |
| 0 | DC1: every total, ported-file arm and affirmative needle matches its pinned value. DC2: every absence assertion, retirement-content check and control holds. DC3: all seven machine declarations exist once, all seven plain-def forms are absent, the per-file marker arm equals 7/5/8/4, and all controls hold. DC4: all three machine declarations exist once, all three plain-def forms are absent, the per-file marker arm equals 3/3/13/1, and all controls hold. DC5: the migrated-surface arms and subset sum hold, the arms table rows and residue reasons are recorded, and all controls hold |
| 1 | the selected scenario's own Then failed: for DC1 a marker total, ported-file arm or needle count diverged from its pinned value, reported as a message naming the marker class (or needle) with the found and expected values; for DC2 an absence hit or missing required retirement-reason content, reported with the failed pattern, found count and offending `path:line` or missing content; for DC3/DC4 a declaration-form or plain-def absence mismatch or marker-arm divergence, reported with the name, marker class, found and expected values and any matching `path:line`; for DC5 a migrated-surface arm or subset-sum divergence or missing table heading/row/residue file name/class |
| 2 | setup failure: usage other than `DC1`, `DC2`, `DC3`, `DC4` or `DC5`, a missing or empty scope glob family, a missing or unreadable scan file, the detector itself failing to read a file, or a DC2/DC3/DC4/DC5 affirmative or synthetic detector-validity control failure |

Exit 1 is the scenario's own assertion failure; exit 2 is never a check result.

## Limits

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **As-is line rule.** The count is line-based and deliberately mechanical: the fifty-one documented non-source M2 lines (three comments, thirteen shell string literals, thirteen shell text lines in `tests/native-abort-contract.sh`, and twenty-two shell expected-dump/case-pattern lines in `tests/machine-bracket-contract.sh`) stay in the count, and a line carrying several occurrences of one marker counts once.
- **Marker lines, not semantic classification.** The detector counts the four syntactic marker lines; the census disposition of a program (ported, residue or expressible-but-kept) is recorded by the per-file arms and the pins, not inferred by the scan.
- **Affirmative control.** The four needles — `cpsEcho`, `Control.lean`'s M1 count, `AwaitControl.lean`'s typed declarations and the `multi-chunk-read-contract.sh` heredoc — run in the same invocation and gate the absence arms, so an empty or broken detector cannot pass by finding nothing.

---

## DC2 — the retired pinned-selection symbols and contract tokens are absent

**Actor.** The fixture script `tests/dogfood-census-contract.sh` invoked as scenario `DC2`, reading the repository source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC2` from the repository root, under `LC_ALL=C`. The scenario is a pure text scan: it reads files, runs no executable, opens no socket, reads no clock, and reaches no network or external system. It reaches only the repository's own tracked source and contract files named below.

**Given.** The repository tree, scanned under `LC_ALL=C` over every `*.lean` file under `LeanIn/` (recursive `LeanIn/**/*.lean`), `tests/tcp-client-contract.sh`, and `tests/tcp-client-contract.md`.

**When.** The fixture evaluates the same-run affirmative and synthetic detector-validity controls first, then runs the absence detectors and the retirement-reason content checks once.

**Then.** Scope A — Lean code scope, case-sensitive ERE over `LeanIn/**/*.lean`:

1. The retired combinator symbol is absent: `(^|[^A-Za-z0-9_])race2([^A-Za-z0-9_]|$)` reports **0 matching lines** across `LeanIn/**/*.lean`. The word boundary catches the base `def race2` definition in `LeanIn/Runtime/Net.lean` and every `Pinned.race2`/bare-`race2` definition or call site, while not matching the benign `trace2_unowned_failure_adoption_witness` near-miss.
2. The retired mode, runner and observer names are absent: `pinnedrace2|runPinnedRace2|race2ReadArm` reports **0 matching lines** across `LeanIn/**/*.lean`.
3. The retired fixture tokens are absent from `tests/tcp-client-contract.sh`: `PRS2|prs2|pinnedrace2` reports **0 matching lines** in that file.

Scope B — recorded retirement reason, positive content check in `tests/tcp-client-contract.md`:

4. The contract page contains a line matching `^## Retired: PRS2`, and contains at least one occurrence of `persistent-read-probe` (the replacement-contract pointer) and at least one occurrence of `Pinned.race2` (the named deleted combinator).

The fixture exits 0 only when assertions 1–4 all hold. Assertion failures are DC2's own Then: exit **1**, with a message naming the failed pattern and found count together with the offending `path:line` for absence hits, or naming the missing required content. Absence totals are read only after these same-run controls hold:

- **Positive symbol controls, same detectors and same scopes.** The same ERE detector over `LeanIn/**/*.lean` for `Pinned\.spawn` must report at least one hit, including a hit in `LeanIn/Runtime/Net.lean`; the same detector over `tests/tcp-client-contract.sh` for `PRS1` must report at least one hit.
- **Synthetic near-miss detector-validity controls.** The absence detectors are run over synthetic in-memory strings: lines containing each of `def race2`, `Runtime.Pinned.race2`, `pinnedrace2`, `runPinnedRace2` and `race2ReadArm` must each be flagged; benign lines containing `trace2_unowned_failure_adoption_witness` and `Pinned.spawn` must be unflagged by the race2 word-boundary detector; for the contract-script scope, synthetic `PRS2) prs2` and `pinnedrace2` must be flagged while `PRS1) prs1` is unflagged.
- A failed positive or synthetic control exits **2** with a setup/detector-invalid message naming the control, never 0.

**Why.** The transitional `Pinned.race2` combinator, its `tcpClient pinnedrace2` mode and scenario `PRS2` are retired at the 0.20.0 cutover. The absence assertions keep the deletion from being silently undone, and the content check keeps the retirement reason and its replacement pointer recorded.

**Mock/fake shape.** None. Pure text scan over repository files; synthetic near-miss inputs are in-memory shell variables; no executable under test, no socket, no network, no live clock.

**Reachability — Classification: `red`.**

**Base observation.** At base `236d214f32ff0eb432106a4fd5a706d10918a521`: `LeanIn/Runtime/Net.lean:1119` defines `def race2` inside `namespace Pinned` (docstring and private `onOwnerLane` at `:1071–1148`); `LeanIn/Exe/TcpClient.lean` calls `Runtime.Pinned.race2` at `:1110`, `:1196`, `:1281`, advertises the `pinnedrace2` mode in the header at `:42–43`, defines race2 helpers at `:471–577`, defines `runPinnedRace2` at `:1064–1370`, and dispatches `pinnedrace2` in `main`; `tests/tcp-client-contract.md` has the `PRS2` section at `:471–561` and no `## Retired: PRS2` heading; `tests/tcp-client-contract.sh` carries `PRS2` usage at `:27`, the PRS2 detector/self-test/function at `:1597–1813`, and dispatch at `:2074`. The same-run positive controls already hold at base (`Pinned.spawn` is present in `LeanIn/Runtime/Net.lean`; `PRS1` is present in `tests/tcp-client-contract.sh`), as do the synthetic detector controls.

**Expected own-Then failure.** Running DC2 against an isolated copy of base `236d214f32ff0eb432106a4fd5a706d10918a521` with only these contract bytes added exits **1** from assertions 1–4, naming the positive absence hits (for example `race2` at `LeanIn/Runtime/Net.lean:1119` and the `LeanIn/Exe/TcpClient.lean` call sites/mode/runner lines, the `PRS2`/`prs2` hits in `tests/tcp-client-contract.sh`, and the missing retirement-reason content in `tests/tcp-client-contract.md`). Exit 2, a skip, a missing fixture or any failure before these assertions is not a valid red.

**Limits.**

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **Case-sensitive line scan.** Each absence assertion is a case-sensitive ERE line count under `LC_ALL=C`; the word-boundary pattern deliberately matches neither the benign `trace2_unowned_failure_adoption_witness` nor the uppercase `runPinnedRace2` (the separate deleted-names pattern covers that name), and a line matching a pattern counts once.
- **Fixture hygiene.** `tests/dogfood-census-contract.sh` is inside DC1's `tests/*.sh` scan scope; its DC2 patterns, tokens and synthetic near-miss strings are assembled from split quoted fragments so the script's own bytes carry none of them contiguously and contribute 0/0/0/0 to the DC1 markers.
- **Affirmative control.** The same-run positive symbol controls and synthetic near-miss controls gate the absence readings, so a broken or empty detector exits 2 rather than passing by finding nothing.

---

## DC3 — the migrated TcpClient programs carry machine-form declarations

**Actor.** The fixture script `tests/dogfood-census-contract.sh` invoked as scenario `DC3`, reading the repository source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC3` from the repository root under `LC_ALL=C`. The scenario is a pure text scan: it reads repository files, runs no executable, opens no socket, reads no clock, and reaches no network or external system. It reads only `LeanIn/Exe/TcpClient.lean`, `LeanIn/Test/Control.lean`, `LeanIn/Exe/DefuncEcho.lean`, and its own fixture files.

**Given.** The repository tree at the working revision, scanned under `LC_ALL=C` over `LeanIn/Exe/TcpClient.lean` for the migrated name set `exchange`, `v6Program`, `hostProgram`, `reportConnect`, `refusedProgram`, `deadlineProgram` and `closeSerialProgram`, with the four DC1 marker patterns and `grep -c` line-count detector.

**When.** The fixture evaluates the same-run affirmative and synthetic detector-validity controls first, then checks each migrated name's machine-form declaration, each migrated name's plain-def absence, and the per-file marker arm once.

**Then.**

1. **Machine declarations present with authored `private async def` form.** For each name in the seven-name set, the line count matching the case-sensitive ERE `^private[[:space:]]+async[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/TcpClient.lean` is **exactly 1**. All seven names are evaluated; a mismatch reports the name, found count, expected `1`, and any matching `path:line`.
2. **Old plain-def declarations for migrated names are absent.** For each name in the seven-name set, the line count matching `^private[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/TcpClient.lean` is **0**; any hit reports the name, found count, expected `0`, and the matching `path:line`.
3. **Retained CPS per-file marker arm remains pinned.** Using the same four DC1 marker patterns and `grep -c` line-count detector over `LeanIn/Exe/TcpClient.lean` under `LC_ALL=C`, the counts equal **M1 = 7, M2 = 5, M3a = 8, M3b = 4**. Any divergence names the marker class, found and expected count.

The fixture exits **0** only when assertions 1–3 and all same-run controls hold; exits **1** for any assertion 1–3 failure; exits **2** for usage/setup/read errors or any control failure. Same-run controls, evaluated before the assertions:

- **Async-definition detector positive control.** The same declaration detector over `LeanIn/Test/Control.lean` for `miTwoWrapperHost` must report at least one hit (`private async def miTwoWrapperHost` at `LeanIn/Test/Control.lean:13282`).
- **Plain-definition detector positive control.** The same plain-def detector over `LeanIn/Exe/TcpClient.lean` for retained `runTyped` must report at least one hit (`private def runTyped` at `LeanIn/Exe/TcpClient.lean:183`).
- **Marker detector controls for assertion 3.** The four marker patterns are the DC1 patterns, gated in the same run by the existing marker affirmative controls (`LeanIn/Test/Control.lean` M1 = 58 and `LeanIn/Exe/DefuncEcho.lean:113` M3a `cpsEcho`) plus synthetic near-miss controls: an octal-assembled `⟨fun` line is flagged by M1 while `fun k ctx =>` is unflagged; `a.step k ctx` is flagged by M2 while `a.stepX k ctx` is unflagged; `let x : LeanIn.Task.EAsync IO.Error Unit` is flagged by M3a while `Except LeanIn.Net.Error Unit` is unflagged; `let x : LeanIn.Task.Async Unit` is flagged by M3b while `async def x` is unflagged.
- **Declaration synthetic near-miss controls.** Synthetic `private async def exchange (u : Unit)` is flagged by the async-def detector for `exchange`; `private def exchange (label : String)` is unflagged by the async-def detector and flagged by the plain-def detector for `exchange`; `private async def exchange` is unflagged by the plain-def detector; `private def x : LeanIn.Task.EAsync` is flagged by the M3a marker detector while benign `let x : Except LeanIn.Net.Error Unit` is unflagged. All synthetic strings and marker patterns are assembled from split fragments/`printf` escapes so the fixture's own bytes carry none of the scanned literals contiguously.

**Why.** The machine-migration change moves the bounded, unpinned `TcpClient` programs to compiled `async def` machines while preserving the retained CPS adapters and resident programs. Pinning both the authored machine declaration form and the absent plain-def form makes the migration durable and localizes any later reversion, while the per-file marker arm keeps the retained residue from drifting silently.

**Mock/fake shape.** None. Pure text scan over repository files; synthetic near-miss inputs are in-memory shell strings; no executable under test, no socket, no network, no live clock.

**Reachability — Classification: `red`.**

**Base observation.** At base `236d214f32ff0eb432106a4fd5a706d10918a521`, `LeanIn/Exe/TcpClient.lean` has plain `private def exchange` and `private def reportConnect` declarations (with `LeanIn.Task.EAsync` on the following signature line), and the `v6`, `host`, `refused`, `deadline` and `closeserial` mode programs are unnamed inline `do` bodies inside their `run*` wrappers. None of the seven names is declared `private async def`, and the plain-def detector finds `private def exchange` and `private def reportConnect`. At this base the per-file marker counts are M1 = 7, M2 = 5, M3a = 9, M3b = 4: the ninth M3a line is the race2-only `pinnedOwnerAsync` declaration that the race2 retirement change removes, so assertion 3 also diverges at base (found M3a = 9, expected 8). At the preceding revision `3f65d846ef6edd1786c20e7823831bdb1f434d84` the counts are 7/5/8/4 and assertion 3 holds while assertions 1–2 remain red. The same-run controls hold at base (`private async def miTwoWrapperHost` in `LeanIn/Test/Control.lean`, `private def runTyped` in `LeanIn/Exe/TcpClient.lean`, and the marker controls).

**Expected own-Then failure.** Running DC3 against an isolated copy of base `236d214f32ff0eb432106a4fd5a706d10918a521` with only these contract bytes added exits **1** from DC3's own assertions: assertion 1 reports `found=0 expected=1` for all seven names, assertion 2 reports `found=1 expected=0` for `exchange` and `reportConnect` with the offending `path:line`, and assertion 3 reports marker M3a `found=9 expected=8` (the race2-retirement line removal is not present at base). At the preceding revision `3f65d846ef6edd1786c20e7823831bdb1f434d84`, assertion 3 holds at 7/5/8/4 and assertions 1–2 fail the same way. A setup error (exit 2), a skip, a missing file, or a failure before these assertions is not a valid red.

**Limits.**

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **Authored declaration form.** Assertions 1–2 are line-anchored case-sensitive EREs over `LeanIn/Exe/TcpClient.lean`; a declaration split across lines, indented, or written with a different modifier is not counted as the authored `private async def` form.
- **Retained residue arm.** Assertion 3 pins only the four marker line classes over `LeanIn/Exe/TcpClient.lean`; it does not re-derive semantic residue classification, which stays in the census reasons section.
- **Fixture hygiene.** `tests/dogfood-census-contract.sh` is inside DC1's `tests/*.sh` scan scope; its DC3 marker patterns, declarations and synthetic near-miss strings are assembled from split fragments/`printf` escapes so the script's own bytes carry none of the scanned literals contiguously and contribute 0/0/0/0 to the DC1 markers.
- **Affirmative control.** The same-run declaration, marker and synthetic near-miss controls gate the assertions, so a broken or empty detector exits 2 rather than passing by finding nothing.

---

## DC4 — the migrated StreamContract programs carry machine-form declarations

**Actor.** The fixture script `tests/dogfood-census-contract.sh` invoked as scenario `DC4`, reading the repository source tree.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC4` from the repository root under `LC_ALL=C`. The scenario is a pure text scan: it reads repository files, runs no executable, opens no socket, reads no clock, and reaches no network or external system. It reads only `LeanIn/Exe/StreamContract.lean`, `LeanIn/Test/Control.lean`, `LeanIn/Exe/DefuncEcho.lean`, and its own fixture files.

**Given.** The repository tree at the working revision, scanned under `LC_ALL=C` over `LeanIn/Exe/StreamContract.lean` for the migrated name set `fakeCloseRefusedProgram`, `fakeProgram` and `runTcpProgram`, with the four DC1 marker patterns and `grep -c` line-count detector.

**When.** The fixture evaluates the same-run affirmative and synthetic detector-validity controls first, then checks each migrated name's machine-form declaration, each migrated name's plain-def absence, and the per-file marker arm once.

**Then.**

1. **Machine declarations present with authored `private async def` form.** For each name in the three-name set, the line count matching the case-sensitive ERE `^private[[:space:]]+async[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/StreamContract.lean` is **exactly 1**. All three names are evaluated; a mismatch reports the name, found count, expected `1`, and any matching `path:line`.
2. **Old plain-def declarations for migrated names are absent.** For each name in the three-name set, the line count matching `^private[[:space:]]+def[[:space:]]+<name>([^A-Za-z0-9_]|$)` in `LeanIn/Exe/StreamContract.lean` is **0**; any hit reports the name, found count, expected `0`, and the matching `path:line`.
3. **Retained CPS per-file marker arm remains pinned.** Using the same four DC1 marker patterns and `grep -c` line-count detector over `LeanIn/Exe/StreamContract.lean` under `LC_ALL=C`, the counts equal **M1 = 3, M2 = 3, M3a = 13, M3b = 1**. Any divergence names the marker class, found and expected count.

The fixture exits **0** only when assertions 1–3 and all same-run controls hold; exits **1** for any assertion 1–3 failure; exits **2** for usage/setup/read errors or any control failure. Same-run controls, evaluated before the assertions:

- **Async-definition detector positive control.** The same declaration detector over `LeanIn/Test/Control.lean` for `miTwoWrapperHost` must report at least one hit (`private async def miTwoWrapperHost` at `LeanIn/Test/Control.lean:13282`).
- **Plain-definition detector positive control.** The same plain-def detector over `LeanIn/Exe/StreamContract.lean` for retained `runTcpRecv` must report at least one hit (`private def runTcpRecv` at `LeanIn/Exe/StreamContract.lean:429`).
- **Marker detector controls for assertion 3.** The four marker patterns are the DC1 patterns, gated in the same run by the existing marker affirmative controls (`LeanIn/Test/Control.lean` M1 = 58 and `LeanIn/Exe/DefuncEcho.lean:113` M3a `cpsEcho`) plus synthetic near-miss controls: an octal-assembled `⟨fun` line is flagged by M1 while `fun k ctx =>` is unflagged; `a.step k ctx` is flagged by M2 while `a.stepX k ctx` is unflagged; `let x : LeanIn.Task.EAsync IO.Error Unit` is flagged by M3a while `Except LeanIn.Net.Error Unit` is unflagged; `let x : LeanIn.Task.Async Unit` is flagged by M3b while `async def x` is unflagged.
- **Declaration synthetic near-miss controls.** Synthetic `private async def runTcpProgram (u : Unit)` is flagged by the async-def detector for `runTcpProgram`; `private def runTcpProgram (port : UInt16)` is unflagged by the async-def detector and flagged by the plain-def detector for `runTcpProgram`; `private async def runTcpProgram` is unflagged by the plain-def detector; `let prog : LeanIn.Task.EAsync IO.Error Unit` is flagged by the M3a marker detector while benign `let prog : Except LeanIn.Net.Error Unit` is unflagged. All synthetic strings and marker patterns are assembled from split fragments/`printf` escapes so the fixture's own bytes carry none of the scanned literals contiguously.

**Why.** The StreamContract migration change moves the bounded, unpinned `StreamContract` programs to compiled `async def` machines while preserving the retained CPS programs (`Fake.*`, the generic read/write helpers, the adapters, `runTcpRecv`, `pinnedProgram`/`runPinned` and `pipeProgram`/`runPipe`). Pinning both the authored machine declaration form and the absent plain-def form makes the migration durable and localizes any later reversion, while the per-file marker arm keeps the retained residue from drifting silently.

**Mock/fake shape.** None. Pure text scan over repository files; synthetic near-miss inputs are in-memory shell strings; no executable under test, no socket, no network, no live clock.

**Reachability — Classification: `red`.**

**Base observation.** At base `236d214f32ff0eb432106a4fd5a706d10918a521`, `LeanIn/Exe/StreamContract.lean` has no `private async def` declarations named `fakeCloseRefusedProgram`, `fakeProgram` or `runTcpProgram`; the `fake`, `fake-close-refused` and `tcp` programs are inline `let prog : LeanIn.Task.EAsync ...` programs inside `runFake`/`runTcp`, and the per-file marker counts are **M1 = 3, M2 = 3, M3a = 16, M3b = 1**. The plain-def detector finds none of the three names, so assertion 2 holds at base. At the preceding revision `05b21aec65097b80eb78705199b9f18b80303fb3`, `StreamContract.lean` is unchanged for this subject: markers remain M1 = 3, M2 = 3, M3a = 16, M3b = 1 and none of the three `private async def` declarations exists. The same-run controls hold at base (`private async def miTwoWrapperHost` in `LeanIn/Test/Control.lean`, `private def runTcpRecv` in `LeanIn/Exe/StreamContract.lean`, and the marker controls).

**Expected own-Then failure.** Running DC4 against an isolated copy of base `236d214f32ff0eb432106a4fd5a706d10918a521` and likewise at the preceding revision `05b21aec65097b80eb78705199b9f18b80303fb3` with only these contract bytes added exits **1** from DC4's own assertions: assertion 1 reports `found=0 expected=1` for all three names, assertion 2 holds (`found=0 expected=0` for all three), and assertion 3 reports marker M3a `found=16 expected=13`. A setup error (exit 2), a skip, a missing file, or a failure before these assertions is not a valid red.

**Limits.**

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **Authored declaration form.** Assertions 1–2 are line-anchored case-sensitive EREs over `LeanIn/Exe/StreamContract.lean`; a declaration split across lines, indented, or written with a different modifier is not counted as the authored `private async def` form.
- **Retained residue arm.** Assertion 3 pins only the four marker line classes over `LeanIn/Exe/StreamContract.lean`; it does not re-derive semantic residue classification, which stays in the census reasons section.
- **Fixture hygiene.** `tests/dogfood-census-contract.sh` is inside DC1's `tests/*.sh` scan scope; its DC4 marker patterns, declarations and synthetic near-miss strings are assembled from split fragments/`printf` escapes so the script's own bytes carry none of the scanned literals contiguously and contribute 0/0/0/0 to the DC1 markers.
- **Affirmative control.** The same-run declaration, marker and synthetic near-miss controls gate the assertions, so a broken or empty detector exits 2 rather than passing by finding nothing.

---

## DC5 — the migrated-surface arms, table and residue reasons are pinned

**Actor.** The fixture script `tests/dogfood-census-contract.sh` invoked as scenario `DC5`, reading the repository source tree and its own contract page.

**Boundary.** One invocation of `nix develop -c bash tests/dogfood-census-contract.sh DC5` from the repository root under `LC_ALL=C`. The scenario is a pure text scan: it reads repository files, runs no executable, opens no socket, reads no clock, and reaches no network or external system. It reads only `LeanIn/Exe/TcpClient.lean`, `LeanIn/Exe/StreamContract.lean`, `LeanIn/Test/Control.lean`, `LeanIn/Exe/DefuncEcho.lean`, `LeanIn/Exe/HandlerService.lean` (record-content control), `tests/dogfood-census-contract.md`, and its own fixture files.

**Given.** The repository tree and contract page at the working revision, scanned under `LC_ALL=C` with the four DC1 marker patterns and `grep -c` line-count detector over the two migrated-surface files, and with exact content searches over `tests/dogfood-census-contract.md`.

**When.** The fixture evaluates the same-run marker, record-content and synthetic detector-validity controls first, then reads the two per-file marker arms and their combined subset sum, the migrated-surface arms heading and exact table rows, and the migrated-surface subset residue subsection once.

**Then.**

1. **Migrated-surface per-file marker arms.** Over `LeanIn/Exe/TcpClient.lean` the counts equal **M1 = 7, M2 = 5, M3a = 8, M3b = 4**; over `LeanIn/Exe/StreamContract.lean` they equal **M1 = 3, M2 = 3, M3a = 13, M3b = 1**; and the combined migrated-surface subset sum equals **M1 = 10, M2 = 8, M3a = 21, M3b = 5**. Any divergence names the file/arm and found vs expected count.
2. **Migrated-surface arms table recorded.** `tests/dogfood-census-contract.md` contains a line matching `^### Migrated-surface arms`, the exact table row `| \`LeanIn/Exe/TcpClient.lean\` | 7 | 5 | 8 | 4 |`, and the exact table row `| \`LeanIn/Exe/StreamContract.lean\` | 3 | 3 | 13 | 1 |`. Any absence names the missing heading or row.
3. **Residue reasons recorded for the migrated-surface subset.** The subsection of `tests/dogfood-census-contract.md` beginning at the line matching `^\*\*Migrated-surface subset residue\.\*\*` and ending before the next `^## ` heading (or EOF) contains both file names `LeanIn/Exe/TcpClient.lean` and `LeanIn/Exe/StreamContract.lean`, and at least one occurrence each of the reason-class tokens `N-PIN`, `N-CTX`, `N-CANCEL`, `N-HET` and `N-API`. Any missing file name or class is named in the failure.

The fixture exits **0** only when assertions 1–3 and all same-run controls hold; exits **1** for any assertion failure; exits **2** for usage/setup/read errors or any control failure. Same-run controls, evaluated before the assertions:

- **Marker affirmative controls.** The same four DC1 marker patterns report `LeanIn/Test/Control.lean` M1 = 58, and `LeanIn/Exe/DefuncEcho.lean:113` matches M3a and names `cpsEcho`.
- **Marker synthetic near-miss/benign controls.** An octal-assembled `⟨fun` line is flagged by M1 while `fun k ctx =>` is unflagged; `a.step k ctx` is flagged by M2 while `a.stepX k ctx` is unflagged; `let x : LeanIn.Task.EAsync IO.Error Unit` is flagged by M3a while `Except LeanIn.Net.Error Unit` is unflagged; `let x : LeanIn.Task.Async Unit` is flagged by M3b while `async def x` is unflagged.
- **Record-content affirmative control.** The same content search over `tests/dogfood-census-contract.md` finds the known retained `LeanIn/Exe/HandlerService.lean` residue entry under `## Why each residue program stays` and the known retained ported-file row `| \`LeanIn/Exe/HandlerService.lean\` | 0 | 0 | 7 | 1 |`.
- **Record-content synthetic near-miss control.** The subsection checker accepts a synthetic migrated-surface subsection containing both file names and all five reason classes, and rejects a synthetic near-miss subsection containing both file names but only four of the five classes, naming the missing class (`N-HET`). All synthetic strings/patterns are assembled from split fragments/`printf` escapes so the fixture's own bytes carry none of the scanned literals contiguously.

**Why.** The final migrated-surface census records the combined residue in one place: the per-file arms and their subset sum keep the migrated-surface counts from drifting, the arms table makes the pinned record reader-visible, and the residue subsection keeps the per-program reason classes present alongside the two files.

**Mock/fake shape.** None. Pure text scan over repository files; synthetic near-miss inputs are in-memory shell strings; no executable under test, no socket, no network, no live clock.

**Reachability — Classification: `red`.**

**Base observation.** At base `236d214f32ff0eb432106a4fd5a706d10918a521`, the migrated-surface per-file marker counts are `LeanIn/Exe/TcpClient.lean` **M1 = 7, M2 = 5, M3a = 9, M3b = 4** (the ninth M3a line is the race2-only `pinnedOwnerAsync` removed by the race2 retirement change; the TcpClient migration change leaves the arm at 7/5/8/4 after that removal) and `LeanIn/Exe/StreamContract.lean` **M1 = 3, M2 = 3, M3a = 16, M3b = 1** (three inline `let prog : LeanIn.Task.EAsync ...` programs removed by the StreamContract migration change), giving subset sum M1 = 10, M2 = 8, M3a = 25, M3b = 5. At base `tests/dogfood-census-contract.md` has no `### Migrated-surface arms` heading, no migrated-surface arms table rows for either file, and no `**Migrated-surface subset residue.**` subsection carrying both file names and the five reason classes; the known retained `HandlerService` controls are present. At the preceding revision `887a30cd5f3a371fd89f10f8ff584c6b5a744e2d` the per-file arms already equal 7/5/8/4 and 3/3/13/1, while the migrated-surface arms table and residue subsection are still absent, so the record-content assertions are red there.

**Expected own-Then failure.** Running DC5 against an isolated copy of base `236d214f32ff0eb432106a4fd5a706d10918a521` with only these contract bytes added exits **1** from DC5's own assertions: assertion 1 reports `LeanIn/Exe/TcpClient.lean` marker M3a `found=9 expected=8`, `LeanIn/Exe/StreamContract.lean` marker M3a `found=16 expected=13`, and subset marker M3a `found=25 expected=21`; assertions 2 and 3 report the missing migrated-surface arms heading/rows and missing residue subsection heading/file names/classes; all same-run controls pass. At the preceding revision `887a30cd5f3a371fd89f10f8ff584c6b5a744e2d`, assertion 1 holds and assertions 2–3 fail on the absent record content. A setup error (exit 2), a skip, a missing file, or a failure before these assertions is not a valid red.

**Limits.**

- **Pure text scan.** No executable under test, no socket, no external system, no live clock and no network is reached.
- **Line-anchored content match.** The table rows and subsection bounds are exact line matches under `LC_ALL=C`; a reformatted row, a renamed heading or a reason class moved outside the migrated-surface residue subsection does not satisfy the check.
- **Retained arm scope.** Assertion 1 pins the two migrated-surface files and their sum only; the tree-wide census totals remain pinned by `DC1`.
- **Fixture hygiene.** `tests/dogfood-census-contract.sh` is inside DC1's `tests/*.sh` scan scope; its DC5 marker patterns, content patterns and synthetic near-miss strings are assembled from split fragments/`printf` escapes so the script's own bytes carry none of the scanned literals contiguously and contribute 0/0/0/0 to the DC1 markers.
- **Affirmative control.** The marker, record-content and synthetic controls gate the assertions, so a broken or empty detector exits 2 rather than passing by finding nothing.
