#!/usr/bin/env bash
#
# Lint suite: hadolint (Dockerfile) + shellcheck (all shell scripts).
# Runs entirely in throwaway containers; needs only docker.
#
# Notes:
# - hadolint uses the repo-root .hadolint.yaml, which documents the few
#   deliberately ignored rules (floating helper-package versions, etc.).
# - shellcheck enforces severity=warning and above. Info-level style notes
#   (SC2086 quoting, SC1091 unsourced files) are not enforced.

set -uo pipefail

cd "$(dirname "$0")/../../.." || exit 1

HADOLINT_IMAGE="hadolint/hadolint:latest-alpine"
SHELLCHECK_IMAGE="koalaman/shellcheck:stable"

FAILED=0

echo "-- hadolint (Dockerfile)"
if docker run --rm -v "$PWD:/mnt" "$HADOLINT_IMAGE" \
    hadolint --config /mnt/.hadolint.yaml /mnt/Dockerfile; then
  echo "   PASS"
else
  echo "   FAIL"
  FAILED=1
fi

echo "-- shellcheck (all shell scripts, severity=warning and above)"
# collect the files to check (repo paths contain no spaces)
shell_files=""
for f in scripts/*.sh tests/test.sh tests/specs/*/*.sh; do
  shell_files="${shell_files} /mnt/${f}"
done
# shellcheck disable=SC2086  # intentional word splitting into arguments
if docker run --rm -v "$PWD:/mnt" "$SHELLCHECK_IMAGE" \
    --severity=warning $shell_files; then
  echo "   PASS"
else
  echo "   FAIL"
  FAILED=1
fi

exit $FAILED