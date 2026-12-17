#!/usr/bin/env bash
#
# Image suite: builds the image from the repo Dockerfile and asserts the
# expected slimmed state plus runtime basics.
#
# The per-container assertions live in assertions.sh (same directory),
# which is mounted into the built image and executed there (avoids quoting
# hell and keeps the assertions readable).

set -uo pipefail

# capture the spec dir BEFORE cd changes the cwd (dirname is relative)
SPEC_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SPEC_DIR/../../.." || exit 1

IMAGE="docker-isbg:test-image"
# Size guard: the slimmed image is ~318 MB (3.18e8 bytes) on arm64; other
# architectures vary by a few MB. 400 MB catches regressions (the pre-slimming
# image was 442 MB).
SIZE_LIMIT=400000000

FAILED=0

cleanup() {
  docker rmi "$IMAGE" >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "-- build"
if ! docker build -t "$IMAGE" .; then
  echo "   FAIL: image build"
  exit 1
fi
echo "   PASS: image builds"

echo "-- image size guard"
SIZE=$(docker image inspect --format '{{.Size}}' "$IMAGE")
if [ "$SIZE" -lt "$SIZE_LIMIT" ]; then
  echo "   PASS: image size ${SIZE} bytes < ${SIZE_LIMIT}"
else
  echo "   FAIL: image size ${SIZE} bytes >= ${SIZE_LIMIT} (regression?)"
  FAILED=1
fi

echo "-- container assertions"
if ! docker run --rm --entrypoint bash \
    -v "$SPEC_DIR:/specs:ro" "$IMAGE" /specs/assertions.sh; then
  FAILED=1
fi

if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
echo
echo "All image checks passed."
exit 0