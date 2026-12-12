#!/usr/bin/env bash
#
# Service-affinity contract: one local service handler keeps its post-await continuation on the carrier its
# first step fired on.
#
# The check drives the public boundary — the `controls` executable's
# `--service-affinity-contract SA1` mode — and asserts on the records that
# boundary produced in one process. The scenario uses runtime carriers, executor
# items and one-shot events only: no live clock, no network, no model call.
#
# A failure before the scenario's own assertions — the executable did not build
# or run, the baseline header is absent, a record is absent or repeated, a field
# is empty or malformed — is a setup error with exit 2. An assertion that does
# not hold exits 1 with its own text. The watchdog only bounds the invocation; it
# reads no clock towards any relation.
#
# Usage, from the repository root:
#   nix develop -c bash tests/service-affinity-contract.sh SA1
#
# SA1's accepted-entry shapes are recorded as separate one-line records beside the three accepted arms and the
# refused-fence literal, which stay exactly as the accepted-gate assertion above reads them:
#
#   serviceAffinityFenceOutstanding|outstanding=<n>
#   serviceAffinitySynthetic|published=<list>|faults=<n>|outstanding=<n>
#   serviceAffinityNoCap|route=ordinary|handlerStarts=<n>|faultKind=<closed|userError|other>|faults=<n>|outstanding=<n>
#   serviceAffinityNoCap|route=affine|handlerStarts=<n>|faultKind=<closed|userError|other>|faults=<n>|outstanding=<n>
#   serviceAffinityHeldPublication|handlerDone=<n>|livePublished=<list>|published=<list>|outstandingDuring=<n>|faultKind=<closed|userError|other>|faults=<n>|lateAcceptedBefore=<n>|lateAcceptedAfter=<n>|outstanding=<n>
#   serviceAffinityRethrowGuard|propagated=<n>|error=<text>|faultKind=<publish|closed|other>|faults=<n>|outstanding=<n>
#   serviceAffinityCommitRethrow|propagated=<n>|error=<text>|faultsBefore=<n>|faultsAfter=<n>|commitFaultDelta=<n>|outstanding=<n>
#
# `serviceAffinitySynthetic` is a genuinely synthetic (`executorToken = none`) publication through the shared
# publish path. The two `serviceAffinityNoCap` records stage a runtime context (`executorToken = some`,
# `ownerStop = none`) before the ordinary and the Local/affine launch, so `handlerStarts` counts the user handler's
# first step and `faults` counts the closed `IO.Error` delivered through `Fault.handler`. The held-publication
# record stages the handler completing before the stop while its publication is held, then reads the
# `.publishing -> .done` failure, the ignored late callback, and the outstanding count without awaiting a drain.
# `serviceAffinityCommitRethrow` is the typed callback-then-throw case: the publisher calls its result
# continuation (committing the accepted publication) and then throws the unique
# `SA1_COMMIT_RETHROW_SENTINEL`. `propagated` is 1 when that exact exception reached the public caller, `error` is
# its text; `faultsBefore` / `faultsAfter` / `commitFaultDelta` calibrate the same reporter through a
# same-run positive Fault control, and `outstanding` is the service's count. The check requires the unchanged sentinel, no
# fault reclassification (so no `Fault.handler` fallback), one committed publication, and a drained
# entry.
#
# The `Local.onOwner` stop/callback scenario is contracted in `tests/stop-drain-contract.md`/`.sh`, not in this
# SA1 path; this file reads only the records it already asserts.
#
#
# `serviceAffinityRethrowGuard` is the throwing-reporter case: a synchronous synthetic publication fault whose
# existing `Fault` reporter throws the unique `SA1_RETHROW_GUARD_SENTINEL` error after the completion has started.
# `propagated` is 1 when that exact exception reached the public caller, `error` is its text, `faultKind` is the
# category the fixture reported (an ordinary application publication error is `publish`), and `faults` /
# `outstanding` are the service's counts. The check requires the exact sentinel unchanged, one reported fault of
# the publication kind, and a drained entry with nothing outstanding.

set -uo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root" || {
  printf 'setup error: cannot enter %s\n' "$repo_root" >&2
  exit 2
}

watchdog_seconds="${LEANIN_WATCHDOG:-300}"
failures=0
out=""
record=""

fail() {
  printf '%s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  return 1
}

setup_error() {
  printf 'setup error: %s\n' "$1" >&2
  shift
  for detail in "$@"; do printf '  %s\n' "$detail" >&2; done
  exit 2
}

field() {
  printf '%s\n' "$record" | tr '|' '\n' | sed -n "s/^$1=//p"
}

# is_nat <value> <field> <label>: a field the scenario compares must be a natural number.
is_nat() {
  case "$1" in
  '' | *[!0-9]*) setup_error "the $3 record's $2 is not a natural number: '$1'" "record: $record" ;;
  esac
}

# expect <field> <value> <what>
expect() {
  local got
  got="$(field "$1")"
  if [ "$got" != "$2" ]; then
    fail "$3: $1=$got, expected $2" "record: $record"
    return 1
  fi
  return 0
}

# one_record <prefix>: like `one_arm`, for a record family the fixture prints once.
one_record() {
  local prefix="$1" matching count
  matching="$(printf '%s\n' "$out" | grep "^$prefix|" || true)"
  count="$(printf '%s\n' "$matching" | grep -c . || true)"
  [ "$count" -eq 1 ] ||
    setup_error "expected exactly one $prefix record, found $count" "output: $out"
  record="$(printf '%s\n' "$matching" | head -1)"
}

# one_arm <label>: set `record` to this arm's single record, or fail as setup if it is absent or repeated.
one_arm() {
  local label="$1" matching count
  matching="$(printf '%s\n' "$out" | grep "^serviceAffinity|arm=$label|" || true)"
  count="$(printf '%s\n' "$matching" | grep -c . || true)"
  [ "$count" -eq 1 ] ||
    setup_error "expected exactly one $label record, found $count" "output: $out"
  record="$(printf '%s\n' "$matching" | head -1)"
}

# run_mode <id> <record prefix>
run_mode() {
  local id="$1" prefix="$2" status records
  lake build controls >/dev/null 2>&1 ||
    setup_error "the controls executable did not build" "invocation: lake build controls"
  out="$(timeout "$watchdog_seconds" ./.lake/build/bin/controls --service-affinity-contract "$id" 2>&1)"
  status=$?
  if [ "$status" -eq 124 ]; then
    setup_error "the service affinity contract $id did not finish within ${watchdog_seconds}s" \
      "invocation: ./.lake/build/bin/controls --service-affinity-contract $id"
  fi
  [ "$status" -eq 0 ] ||
    setup_error "the service affinity contract $id exited $status" "output: $out"
  case "$out" in
  *"controls for the bridge axioms"*) : ;;
  *) setup_error "the controls executable did not print its baseline header" \
       "stdout began: $(printf '%s' "$out" | head -c 200)" ;;
  esac
  records="$(printf '%s\n' "$out" | grep -c "^$prefix|" || true)"
  [ "$records" -eq 3 ] ||
    setup_error "expected exactly three $prefix records, found $records" "output: $out"
}

sa1() {
  run_mode SA1 serviceAffinity
  local refused_fence refused_count
  refused_fence="$(printf '%s\n' "$out" | grep '^serviceAffinityRefusedFence|' || true)"
  refused_count="$(printf '%s\n' "$refused_fence" | grep -c . || true)"
  [ "$refused_count" -eq 1 ] ||
    setup_error "expected exactly one refused-fence record, found $refused_count" "output: $out"
  [ "$refused_fence" = "serviceAffinityRefusedFence|worker=1|fence=refused|released=1|joined=1" ] ||
    fail "SA1 Then: the refused fence did not release the blocked carrier before stop/join" "record: $refused_fence"
  local ok=0 actors actor_count w0 w1 label before after flag published faults outstanding
  actors="$(printf '%s\n' "$out" | grep '^serviceAffinityActors|' || true)"
  actor_count="$(printf '%s\n' "$actors" | grep -c . || true)"
  [ "$actor_count" -eq 1 ] ||
    setup_error "expected exactly one serviceAffinityActors record, found $actor_count" "output: $out"
  record="$actors"
  w0="$(field worker0Index)"
  w1="$(field worker1Index)"
  is_nat "$w0" worker0Index actors
  is_nat "$w1" worker1Index actors
  [ "$w0" -ne "$w1" ] ||
    setup_error "the two started carriers share worker index $w0" "record: $record"

  for label in candidate baseline foreign; do
    one_arm "$label"
    before="$(field beforeWorker)"
    after="$(field afterWorker)"
    is_nat "$before" beforeWorker "$label"
    is_nat "$after" afterWorker "$label"
    [ "$before" = "$w0" ] || [ "$before" = "$w1" ] ||
      setup_error "the $label record's beforeWorker=$before is not a started carrier" "record: $record"
    [ "$after" = "$w0" ] || [ "$after" = "$w1" ] ||
      setup_error "the $label record's afterWorker=$after is not a started carrier" "record: $record"

    flag="$(field continuationOnHandlerCarrier)"
    if [ "$after" -eq "$before" ]; then
      [ "$flag" = "true" ] ||
        setup_error "the $label record's continuationOnHandlerCarrier=$flag contradicts beforeWorker=$before afterWorker=$after" \
          "record: $record"
    else
      [ "$flag" = "false" ] ||
        setup_error "the $label record's continuationOnHandlerCarrier=$flag contradicts beforeWorker=$before afterWorker=$after" \
          "record: $record"
    fi

    if [ "$label" = "candidate" ] && [ "$after" -ne "$before" ]; then
      fail "SA1 Then: candidate afterWorker=$after, beforeWorker=$before: the post-await continuation did not return to the handler's carrier" \
        "record: $record"
      ok=1
    fi
    if [ "$label" != "candidate" ] && [ "$after" -eq "$before" ]; then
      fail "SA1 control: $label afterWorker=$after, beforeWorker=$before: the shared-resume arm resumed on the handler's carrier" \
        "record: $record"
      ok=1
    fi

    published="$(field published)"
    faults="$(field faults)"
    outstanding="$(field outstanding)"
    expect published "[7]" "SA1 Then: $label published the handler's answer" || ok=1
    expect faults "0" "SA1 Then: $label reported no fault" || ok=1
    expect outstanding "0" "SA1 Then: $label drained with nothing outstanding" || ok=1
  done

  # The refused-fence flow's accepted unit: read after the refusal, without awaiting a drain. The fixture
  # prints this one record; the refused-fence literal above is unchanged.
  one_record "serviceAffinityFenceOutstanding"
  expect outstanding "0" "SA1 Then: the refused-fence route left accepted work outstanding" || ok=1

  # (1) A genuinely synthetic context (`executorToken = none`) keeps the shared `s.publish` success path: the
  # handler's answer is published, no fault is reported, and nothing is outstanding.
  one_record "serviceAffinitySynthetic"
  expect published "[7]" "SA1 Then: the synthetic publication did not publish the handler's answer" || ok=1
  expect faults "0" "SA1 Then: the synthetic publication reported a fault" || ok=1
  expect outstanding "0" "SA1 Then: the synthetic publication left accepted work outstanding" || ok=1

  # (2) A runtime context with `executorToken = some` and no owner-stop capability fails through
  # `Completion.fail`/`Fault.handler` before either launch starts. Both the ordinary and the affine route print
  # one record; neither handler may have started.
  local nocap ordinary affine routes
  nocap="$(printf '%s\n' "$out" | grep '^serviceAffinityNoCap|' || true)"
  [ "$(printf '%s\n' "$nocap" | grep -c . || true)" -eq 2 ] ||
    setup_error "expected exactly two serviceAffinityNoCap records (ordinary and affine route)" "output: $out"
  ordinary="$(printf '%s\n' "$nocap" | grep '|route=ordinary|' || true)"
  affine="$(printf '%s\n' "$nocap" | grep '|route=affine|' || true)"
  [ "$(printf '%s\n' "$ordinary" | grep -c . || true)" -eq 1 ] && [ "$(printf '%s\n' "$affine" | grep -c . || true)" -eq 1 ] ||
    setup_error "the serviceAffinityNoCap records do not name one ordinary and one affine route" \
      "output: $out"
  for routes in "$ordinary" "$affine"; do
    record="$routes"
    is_nat "$(field handlerStarts)" handlerStarts "no-cap route"
    is_nat "$(field faults)" faults "no-cap route"
    is_nat "$(field outstanding)" outstanding "no-cap route"
    expect handlerStarts "0" "SA1 Then: a missing-capability route started its user handler" || ok=1
    expect faultKind "closed" "SA1 Then: the missing-capability route did not report the closed IO error through Fault.handler" || ok=1
    expect faults "1" "SA1 Then: the missing-capability route did not settle exactly one failure" || ok=1
    expect outstanding "0" "SA1 Then: the missing-capability route left accepted work outstanding" || ok=1
  done

  # (3) An owner-stop refusal while the publication is held takes `.publishing -> .done`: the closed IO error is
  # reported through `Fault.handler`, a later publication callback is ignored, nothing is published, and nothing
  # is outstanding. `handlerDone = 1` is the staged order: the handler completed before the stop.
  one_record "serviceAffinityHeldPublication"
  is_nat "$(field handlerDone)" handlerDone "held publication"
  is_nat "$(field outstandingDuring)" outstandingDuring "held publication"
  is_nat "$(field faults)" faults "held publication"
  is_nat "$(field lateAcceptedBefore)" lateAcceptedBefore "held publication"
  is_nat "$(field lateAcceptedAfter)" lateAcceptedAfter "held publication"
  is_nat "$(field outstanding)" outstanding "held publication"
  [ "$(field handlerDone)" = "1" ] ||
    setup_error "the held-publication handler did not complete before the stop" "record: $record"
  expect livePublished "[7]" "SA1 Then: the live control did not publish its answer before the stop" || ok=1
  expect outstandingDuring "1" "SA1 Then: the accepted held entry was not counted outstanding during publication" || ok=1
  [ "$(field lateAcceptedBefore)" -ge 1 ] ||
    setup_error "the late-delivery closure had no pre-stop acceptance baseline" "record: $record"
  expect faultKind "closed" "SA1 Then: the held publication's refusal is not the closed IO error" || ok=1
  expect faults "1" "SA1 Then: the held publication did not settle exactly one failure" || ok=1
  # Relational bindings: the held phase must not append a second value beyond the live control's answer, and
  # resolving the held cell after the stop must not move the late-delivery acceptance count.
  [ "$(field published)" = "$(field livePublished)" ] ||
    assertion_failed "the held publication appended a value beyond the live control" \
      "livePublished=$(field livePublished)" "published=$(field published)" "record: $record" || ok=1
  [ "$(field lateAcceptedAfter)" = "$(field lateAcceptedBefore)" ] ||
    assertion_failed "resolving the held cell after the stop changed the late-delivery acceptance count" \
      "lateAcceptedBefore=$(field lateAcceptedBefore)" "lateAcceptedAfter=$(field lateAcceptedAfter)" \
      "record: $record" || ok=1
  expect outstanding "0" "SA1 Then: the held publication left accepted work outstanding" || ok=1

  # (4) A throwing `Fault` reporter for a synchronous synthetic publication fault: the exact unchanged exception
  # propagates after the completion starts, the fault is reported in the publication category exactly once, and
  # the entry is drained with nothing outstanding.
  one_record "serviceAffinityRethrowGuard"
  is_nat "$(field propagated)" propagated "rethrow guard"
  is_nat "$(field faults)" faults "rethrow guard"
  is_nat "$(field outstanding)" outstanding "rethrow guard"
  expect propagated "1" "SA1 Then: the reporter's exception did not propagate to the public caller" || ok=1
  expect error "SA1_RETHROW_GUARD_SENTINEL" "SA1 Then: the reporter's exception did not propagate unchanged" || ok=1
  expect faultKind "publish" "SA1 Then: the rethrow fault was not reported in the publication category" || ok=1
  expect faults "1" "SA1 Then: the rethrow guard did not report exactly one fault" || ok=1
  expect outstanding "0" "SA1 Then: the rethrow guard left accepted work outstanding" || ok=1

  # (5) The typed callback-then-throw case: the publisher calls its result continuation (committing the
  # accepted result) and then throws. The same-run positive-Fault control through the same reporter gives the
  # nonzero `faultsBefore`; the case's own fault count must not move (`commitFaultDelta = 0`), so the throw is
  # not reclassified as a competing Fault.
  one_record "serviceAffinityCommitRethrow"
  is_nat "$(field propagated)" propagated "commit rethrow"
  is_nat "$(field faultsBefore)" faultsBefore "commit rethrow"
  is_nat "$(field faultsAfter)" faultsAfter "commit rethrow"
  is_nat "$(field commitFaultDelta)" commitFaultDelta "commit rethrow"
  is_nat "$(field outstanding)" outstanding "commit rethrow"
  [ "$(field faultsBefore)" -ge 1 ] ||
    setup_error "the same-run positive-Fault control did not increment the reporter" \
      "faultsBefore=$(field faultsBefore)" "record: $record"
  [ "$(field faultsAfter)" -eq "$(( $(field faultsBefore) + $(field commitFaultDelta) ))" ] ||
    setup_error "the record's fault delta does not bind to the before/after operands" \
      "faultsBefore=$(field faultsBefore)" "faultsAfter=$(field faultsAfter)" \
      "commitFaultDelta=$(field commitFaultDelta)" "record: $record"
  expect propagated "1" "SA1 Then: the commit-wins sentinel did not propagate unchanged" || ok=1
  expect error "SA1_COMMIT_RETHROW_SENTINEL" "SA1 Then: the propagated error is not the unique commit sentinel" || ok=1
  expect commitFaultDelta "0" "SA1 Then: the commit-wins case was reclassified as a competing Fault" || ok=1
  expect outstanding "0" "SA1 Then: the commit-wins case left accepted work outstanding" || ok=1

  [ "$ok" -eq 0 ] && printf 'service-affinity-contract|SA1|ok|candidate beforeWorker=%s afterWorker=%s\n' \
    "$(printf '%s\n' "$out" | grep '^serviceAffinity|arm=candidate|' | head -1 | tr '|' '\n' | sed -n 's/^beforeWorker=//p')" \
    "$(printf '%s\n' "$out" | grep '^serviceAffinity|arm=candidate|' | head -1 | tr '|' '\n' | sed -n 's/^afterWorker=//p')"
  return "$ok"
}

for id in "$@"; do
  case "$id" in
  SA1) sa1 || failures=$((failures + 1)) ;;
  *) setup_error "unknown scenario: $id" "expected SA1" ;;
  esac
done

[ "$failures" -eq 0 ] || exit 1
exit 0
