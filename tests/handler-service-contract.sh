#!/usr/bin/env bash
# Handler-service acceptance fixture: build `handlerService` and assert the record of one scenario (or all).
#
# Exit 2 is a setup failure (the executable did not build). Exit 1 is a scenario's own outcome: a missing or
# mismatched record, a non-zero executable status, or the 30 s watchdog firing. The executable drives a
# HarnessClock and scripted handles only; no live clock and no network.
set -u
here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"

if ! lake build handlerService >/dev/null 2>&1; then
  echo "handler-service: setup failure — handlerService did not build" >&2
  exit 2
fi

case "${1:-all}" in
  HS1|hs1) name=hs1; id=HS1 ;;
  HS2|hs2) name=hs2; id=HS2 ;;
  HS3|hs3) name=hs3; id=HS3 ;;
  HS4|hs4) name=hs4; id=HS4 ;;
  HS5|hs5) name=hs5; id=HS5 ;;
  HS6|hs6) name=hs6; id=HS6 ;;
  HS7|hs7) name=hs7; id=HS7 ;;
  all)    name=;    id=all ;;
  *)
    echo "handler-service: unknown scenario '$1' (HS1–HS7, or no argument)" >&2
    exit 2 ;;
esac

out="$(timeout 30 ./.lake/build/bin/handlerService $name)"
rc=$?
printf '%s\n' "$out"
if [ "$rc" -eq 124 ]; then
  echo "handler-service: the 30 s watchdog fired — a drain or a retirement did not reach its bound" >&2
  exit 1
fi

case "$id" in
  HS1) expected='HS1|published=[req!]|at=5000000|outstanding=0|faults=0' ;;
  HS2) expected='HS2|pendingHeld=1|drainEarly=false|publishStarted=true|pendingPublishing=1|drainWhilePublishing=false|drained=true|published=[hold!]|outstanding=0|faults=0' ;;
  HS3) expected='HS3|canceled=true|retired=true|publishedCanceled=[]|pendingCanceled=0|retiredControl=true|publishedControl=[control!]|pendingControl=0|at=0|faults=0' ;;
  HS4) expected='HS4|published=[req-pong]|outstanding=0|faults=0' ;;
  HS5) expected='HS5|published=[ok!]|faults=[handler]|outstanding=0' ;;
  HS6) expected='HS6|published=[io!]|faults=0|outstanding=0' ;;
  HS7) expected='HS7|accepted=2|full=1|pendingBefore=2|published=2|hasA=true|hasB=true|hasC=false|outstanding=0|faults=0' ;;
  all) expected='handler-service|ran=hs1,hs2,hs3,hs4,hs5,hs6,hs7|ok=true' ;;
esac

if ! printf '%s\n' "$out" | grep -qxF "$expected"; then
  echo "handler-service: $id did not produce the promised record (expected: $expected)" >&2
  exit 1
fi
if [ "$rc" -ne 0 ]; then
  echo "handler-service: $id exited $rc" >&2
  exit 1
fi

echo "handler-service: $id ok"
exit 0
