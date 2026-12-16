#!/usr/bin/env bash
#
# docker_isbg test entry point.
#
# Usage:
#   tests/test.sh             # run all suites (lint, image, e2e)
#   tests/test.sh lint        # run a single suite
#   tests/test.sh image e2e   # run selected suites
#   tests/test.sh all         # explicitly run all suites
#
# Each suite is self-contained in tests/specs/<name>/ (script + fixtures).
# Requirements: docker + docker compose (v2+). The e2e suite builds the
# image and starts throwaway containers; everything is cleaned up
# afterwards (KEEP_WORK=1 keeps it for debugging).

set -uo pipefail

cd "$(dirname "$0")" || exit 1

SPECS="lint image e2e"

if [ "$#" -eq 1 ] && [ "$1" = "all" ]; then
  # shellcheck disable=SC2086
  set -- $SPECS
fi
if [ $# -eq 0 ]; then
  # shellcheck disable=SC2086
  set -- $SPECS
fi

# validate suite names
for spec in "$@"; do
  case " $SPECS " in
    *" $spec "*) ;;
    *)
      echo "Unknown suite: $spec (available: $SPECS, all)" >&2
      exit 2
      ;;
  esac
done

RESULTS=""
FAILED=0

for spec in "$@"; do
  echo
  echo "=================================================================="
  echo "== Suite: $spec  [$(date +%H:%M:%S)]"
  echo "=================================================================="
  if bash "specs/$spec/run.sh"; then
    RESULTS="${RESULTS}  ${spec}: PASS"
  else
    RESULTS="${RESULTS}  ${spec}: FAIL"
    FAILED=1
  fi
done

echo
echo "=================================================================="
echo "== Summary  [$(date +%H:%M:%S)]"
echo "=================================================================="
if [ -n "$RESULTS" ]; then
  echo "$RESULTS"
fi
exit $FAILED