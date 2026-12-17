#!/usr/bin/env bash
#
# E2E suite: runs the image against a throwaway Dovecot IMAP server and
# verifies the full training/filtering behaviour:
#
#   phase 1: first run on a fresh volume learns/filters ALL messages
#   phase 2: a second run in the same container learns/filters only NEW mail
#   phase 3: a container recreate with the same volume learns/filters
#            nothing new (trackfiles survive container restarts)
#
# The test containers are defined declaratively in docker-compose.yml
# (same directory: dovecot-test, isbg-e2e, populate). This script is pure
# orchestration: image builds, cert generation, compose up/down, test
# phases, assertions and cleanup. Everything is created and destroyed by
# this script; set KEEP_WORK=1 to keep the containers/workdir for debugging
# (clean up manually afterwards).
#
# UX: every line is timestamped; long waits report progress (elapsed/timeout
# plus the container's latest log line) every 15s and print the last command
# output on timeout; container commands run with a hard timeout, so a hang
# can never block the suite silently.
#
# Needs: docker + docker compose (v2+). No host ports are required (all
# traffic stays inside the docker network). The TLS cert is generated with
# the image's own openssl, so no host openssl/python is needed either.

set -uo pipefail

# capture the spec dir BEFORE cd changes the cwd (dirname is relative)
SPEC_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SPEC_DIR/../../.." || exit 1

START_EPOCH=$(date +%s)

# test dependencies (compose file + dovecot fixtures) live in tests/test-dependencies/
TEST_DEPS_DIR="$PWD/tests/test-dependencies"
COMPOSE_FILE="$TEST_DEPS_DIR/docker-compose.yml"
BASE_IMAGE="docker-isbg:e2e-base"
CA_IMAGE="docker-isbg:e2e-ca"
ISBG_NAME="isbg-e2e"          # container_name in the compose file
DOVECOT_NAME="dovecot-test"   # must match testaccount.conf "server" + cert CN
# isbg's mutual-exclusion lockfile (inside the container/volume)
ISBG_LOCK="/var/lib/spamassassin/.cache/isbg/lock"

# test data counts (single source of truth for populate + assertions)
SPAM_COUNT=12
HAM_COUNT=8
INBOX_COUNT=5
ADD_SPAM=3
ADD_HAM=2
ADD_INBOX=3
LOG_INBOX_COUNT=3   # second account (log mailbox, spam handling off)
LOG_USER="log@example.test"

# wait budgets (seconds) — the first cycle includes sa-update, razor
# registration and per-message scanning, so keep these generous
WAIT_STARTUP=420
WAIT_SHORT=120
# progress feedback interval inside wait loops
PROGRESS_EVERY=15

WORK="$(mktemp -d)"
FAILED=0

# ---- output helpers (timestamped, so progress and hangs are visible) ----
ts() { date +%H:%M:%S; }
log()   { echo "[$(ts)] $*"; }
pass()  { log "PASS: $*"; }
fail()  { log "FAIL: $*"; FAILED=1; }
step()  { log "-- $*"; }
# progress messages for redirected commands go to stderr, so they stay
# visible on the console while the command's stdout lands in its log file
progress_msg() { echo "[$(ts)] $*" >&2; }

# compose helper — E2E_WORKDIR is interpolated into the compose file
compose() {
  E2E_WORKDIR="$WORK" docker compose -f "$COMPOSE_FILE" "$@"
}

# populate.py runs as a compose tool service (profile "tools") inside the
# docker network — no host ports, no host python needed.
# Usage: populate_run <host> <port> <action> [args...]
populate_run() {
  compose --profile tools run --rm populate "$@"
}

cleanup() {
  log "total runtime: $(( $(date +%s) - START_EPOCH ))s"
  if [ -n "${KEEP_WORK:-}" ]; then
    log "KEEP_WORK set — leaving containers/network/workdir in place"
    log "workdir: ${WORK}"
    return
  fi
  compose down --remove-orphans >/dev/null 2>&1 || true
  # fallback for leftovers from a crashed run (compose state lost)
  docker rm -f "$ISBG_NAME" "$DOVECOT_NAME" >/dev/null 2>&1 || true
  # $WORK/vol + $WORK/mail hold files owned by container uids (debian-spamd,
  # root). On Linux runners a plain `rm -rf` hits "Permission denied", so
  # remove the contents via a root container FIRST (needs the image to still
  # exist), then drop the (now empty, runner-owned) tree.
  if docker image inspect "$BASE_IMAGE" >/dev/null 2>&1; then
    docker run --rm -v "$WORK:/work" --entrypoint sh "$BASE_IMAGE" \
      -c 'rm -rf /work' >/dev/null 2>&1 || true
  fi
  docker rmi "$BASE_IMAGE" "$CA_IMAGE" >/dev/null 2>&1 || true
  rm -rf "$WORK" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# dump_state prints the current container state (for failure diagnosis)
dump_state() {
  log "---- state dump (compose) ----"
  compose ps -a 2>&1 | sed 's/^/   /' || true
  log "---- state dump (docker ps -a) ----"
  docker ps -a --format '{{.Names}}: {{.Status}}' 2>&1 | sed 's/^/   /' || true
}

# container_running <name>
container_running() {
  [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]
}

# wait_isbg_idle <timeout_s>
# isbg uses a lockfile as a mutex between concurrent runs: a run creates it
# at startup and removes it on exit, and a second run refuses to start while
# it exists ("Lock file is present"). The container's own startup runs
# (learnSpam/findSpam) and our docker-exec runs share this lockfile. Phase
# assertions match isbg's EARLY log lines (e.g. "Got N mails to check",
# logged before the scan), so a container-side isbg run can still be in
# flight when the next phase starts. This waits until the lockfile is gone,
# i.e. until no isbg run holds the lock.
wait_isbg_idle() {
  local timeout="$1" i=0
  while [ "$i" -lt "$timeout" ]; do
    if ! docker exec "$ISBG_NAME" test -f "$ISBG_LOCK" 2>/dev/null; then
      return 0   # lock released — no isbg run in progress
    fi
    sleep 2
    i=$((i + 2))
  done
  return 1
}

# wait_until <timeout_s> <desc> <cmd> [progress_cmd]
# Polls <cmd> every 3s up to <timeout>. Every PROGRESS_EVERY seconds it
# reports elapsed/timeout and — if <progress_cmd> is given — evaluates it
# and shows its output as a live hint (e.g. the container's latest log
# line). On timeout the last command output is printed, so silent failures
# (e.g. a malformed command) become visible instead of mystery timeouts.
wait_until() {
  local timeout="$1" desc="$2" cmd="$3" progress_cmd="${4:-}"
  local i=0 hint out=""
  while [ "$i" -lt "$timeout" ]; do
    if out=$(eval "$cmd" 2>&1); then
      if [ "$i" -gt 0 ]; then
        log "ready after ${i}s: ${desc}"
      fi
      return 0
    fi
    if [ "$i" -gt 0 ] && [ $((i % PROGRESS_EVERY)) -eq 0 ]; then
      if [ -n "$progress_cmd" ]; then
        hint=$(eval "$progress_cmd" 2>/dev/null) || hint="(unavailable)"
        hint=${hint:0:110}
        log "waiting for ${desc} (${i}s/${timeout}s) | latest: ${hint}"
      else
        log "waiting for ${desc} (${i}s/${timeout}s)"
      fi
    fi
    sleep 3
    i=$((i + 3))
  done
  log "TIMEOUT after ${timeout}s waiting for: ${desc}"
  if [ -n "$out" ]; then
    log "last command output:"
    echo "$out" | tail -5 | sed 's/^/   /'
  fi
  return 1
}

# run_bounded <timeout_s> <desc> <cmd...>
# Runs <cmd> in the background with a hard timeout and periodic progress
# (every 30s, on stderr), so a hung container command can never block the
# suite silently. Redirect the caller's stdout to a log file as needed;
# progress messages stay visible on the console (stderr).
run_bounded() {
  local timeout="$1" desc="$2"; shift 2
  local i=0 stat timed_out=0 pid rc
  "$@" &
  pid=$!
  while :; do
    stat=$(ps -p "$pid" -o stat= 2>/dev/null) || stat=""
    if [ -z "$stat" ]; then
      break                     # process gone
    fi
    case "$stat" in
      Z*) break ;;              # zombie = exited but not reaped yet
    esac
    if [ "$i" -ge "$timeout" ]; then
      timed_out=1
      progress_msg "TIMEOUT: ${desc} still running after ${timeout}s — killing it"
      kill "$pid" 2>/dev/null
      break
    fi
    if [ "$i" -gt 0 ] && [ $((i % 30)) -eq 0 ]; then
      progress_msg "still running: ${desc} (${i}s/${timeout}s)"
    fi
    sleep 3
    i=$((i + 3))
  done
  wait "$pid" 2>/dev/null
  rc=$?
  if [ "$timed_out" -eq 1 ]; then
    return 1
  fi
  return "$rc"
}

# log_has <container> <pattern>
# Herestring-based (no pipe) so pipefail cannot produce SIGPIPE races
# (shellcheck SC2337) when grep -q exits early.
log_has() {
  grep -q "$2" <<<"$(docker logs "$1" 2>&1)"
}

step "check docker compose availability"
if ! docker compose version >/dev/null 2>&1; then
  fail "docker compose (v2+) is required"
  exit 1
fi
pass "docker compose available"

# clean leftovers from a previous crashed run
compose down --remove-orphans >/dev/null 2>&1 || true
docker rm -f "$ISBG_NAME" "$DOVECOT_NAME" >/dev/null 2>&1 || true

step "build image under test (cold cache: a few minutes)"
if ! docker build -t "$BASE_IMAGE" . >/dev/null 2>&1; then
  fail "image build"
  docker build -t "$BASE_IMAGE" . 2>&1 | tail -20   # show the error
  exit 1
fi
pass "image builds"

step "generate TLS cert (one-shot via the image's openssl; build-time setup)"
mkdir -p "$WORK/ssl" "$WORK/vol" "$WORK/mail"
chmod 777 "$WORK/mail"   # dovecot's imap process runs as uid 1000 (vmail)
if ! docker run --rm -v "$WORK:/work" --entrypoint openssl "$BASE_IMAGE" \
    req -x509 -newkey rsa:2048 -keyout /work/ssl/dovecot.key \
    -out /work/ssl/dovecot.pem -days 1 -nodes \
    -subj "/CN=${DOVECOT_NAME}" \
    -addext "subjectAltName=DNS:${DOVECOT_NAME}" >/dev/null 2>&1; then
  fail "cert generation"
  exit 1
fi
pass "cert generated"

step "build CA-trust image (imapfilter verifies TLS certificates)"
cat > "$WORK/Dockerfile.ca" <<EOF
FROM ${BASE_IMAGE}
COPY ssl/dovecot.pem /usr/local/share/ca-certificates/dovecot-test.crt
RUN update-ca-certificates
EOF
if ! docker build -q -t "$CA_IMAGE" -f "$WORK/Dockerfile.ca" "$WORK" >/dev/null 2>&1; then
  fail "CA image build"
  exit 1
fi
pass "CA image builds"

step "start dovecot mock IMAP server (compose)"
log "starting ${DOVECOT_NAME} ..."
if ! compose up -d dovecot-test >/dev/null 2>&1; then
  fail "dovecot start"
  compose logs dovecot-test 2>&1 | tail -5
  exit 1
fi
if ! wait_until 90 "dovecot accepting IMAP logins" \
    "populate_run \$DOVECOT_NAME 143 probe" \
    "docker logs --tail 1 \$DOVECOT_NAME 2>&1"; then
  fail "dovecot did not become ready"
  compose logs dovecot-test 2>&1 | tail -10
  dump_state
  exit 1
fi
pass "dovecot ready"

step "populate test messages (${SPAM_COUNT} spam, ${HAM_COUNT} ham, ${INBOX_COUNT} inbox)"
if ! populate_run "$DOVECOT_NAME" 143 initial "$SPAM_COUNT" "$HAM_COUNT" "$INBOX_COUNT"; then
  fail "populate initial"
  exit 1
fi
pass "messages populated"

step "populate log-mailbox account (${LOG_INBOX_COUNT} inbox mails, spam handling off, no spam folder)"
if ! populate_run "$DOVECOT_NAME" 143 logseed "$LOG_INBOX_COUNT"; then
  fail "populate log account"
  exit 1
fi
pass "log account populated"

# ---------------------------------------------------------------- phase 1
step "phase 1: first run on fresh volume (learns/filters everything)"
log "starting ${ISBG_NAME} ..."
if ! compose up -d isbg-e2e >/dev/null 2>&1; then
  fail "isbg start"
  dump_state
  exit 1
fi
# fail fast if the container is not running (instead of waiting blind)
if ! wait_until 30 "isbg container running" "container_running \$ISBG_NAME"; then
  fail "isbg container did not start"
  docker logs --tail 20 "$ISBG_NAME" 2>&1 | sed 's/^/   /' || true
  dump_state
  exit 1
fi

# Wait for the LAST learning marker ("hams learned"): the ham isbg runs
# after the spam isbg, so grepping for both counts right after "spams
# learned" could race the ham marker (intermittent CI failures).
if ! wait_until "$WAIT_STARTUP" "first learning run (spams+hams)" \
    "log_has \$ISBG_NAME 'hams learned'" \
    "docker logs --tail 1 \$ISBG_NAME 2>&1"; then
  fail "first learning run"
  docker logs "$ISBG_NAME" 2>&1 | tail -10
  dump_state
else
  logs=$(docker logs "$ISBG_NAME" 2>&1)
  if grep -qE "[0-9]+/${SPAM_COUNT} spams learned" <<<"$logs"; then
    pass "trained ${SPAM_COUNT} spams (all new)"
  else
    fail "spam training count (expected tolearn=${SPAM_COUNT})"
  fi
  if grep -qE "[0-9]+/${HAM_COUNT} hams learned" <<<"$logs"; then
    pass "trained ${HAM_COUNT} hams (all new)"
  else
    fail "ham training count (expected tolearn=${HAM_COUNT})"
  fi
fi

if wait_until "$WAIT_STARTUP" "first filtering run" \
    "log_has \$ISBG_NAME 'mails to check'" \
    "docker logs --tail 1 \$ISBG_NAME 2>&1"; then
  logs=$(docker logs "$ISBG_NAME" 2>&1)
  # inbox mails + ham-folder mails moved to inbox by the trainer
  expected_filter=$((INBOX_COUNT + HAM_COUNT))
  if grep -q "Got ${expected_filter} mails to check" <<<"$logs"; then
    pass "filtered ${expected_filter} inbox mails (all new)"
  else
    fail "filter count (expected Got ${expected_filter})"
  fi
else
  fail "first filtering run"
fi

if wait_until "$WAIT_SHORT" "container healthy" \
    '[ "$(docker inspect --format "{{.State.Health.Status}}" "$ISBG_NAME")" = "healthy" ]'; then
  pass "healthcheck reports healthy"
else
  fail "healthcheck did not become healthy"
fi

# --- log-mailbox account (spamHandling=no, NO folders.spam) ---
# Regression guard: accounts with spam handling disabled must validate
# without folders.spam (only folders.inbox is required) and must never
# trigger an isbg run. Before the fix, validateFolders rejected such
# accounts with "missing or empty required setting(s): folders.spam".
step "phase 1: log-mailbox account (no spam handling, no spam folder)"
if wait_until "$WAIT_SHORT" "log account mailLifetime marker" \
    "log_has \$ISBG_NAME '0 old mails deleted'" \
    "docker logs --tail 1 \$ISBG_NAME 2>&1"; then
  pass "log account processed mailLifetime without a spam folder"
else
  fail "log account: '0 old mails deleted' marker missing (account skipped?)"
fi
logs=$(docker logs "$ISBG_NAME" 2>&1)
if grep -q "ERROR: Skipping account" <<<"$logs"; then
  fail "an account was skipped with an error"
  grep "ERROR: Skipping account" <<<"$logs" | sed 's/^/   /'
else
  pass "no account skipped with an error"
fi
if grep -q "$LOG_USER" <<<"$logs"; then
  fail "isbg ran for the log account (spam handling must be off)"
  grep "$LOG_USER" <<<"$logs" | head -3 | sed 's/^/   /'
else
  pass "isbg never ran for the log account"
fi

# ---------------------------------------------------------------- phase 2
step "phase 2: second run in the same container (only new mail)"
populate_run "$DOVECOT_NAME" 143 add SPAM "$ADD_SPAM"   >/dev/null
populate_run "$DOVECOT_NAME" 143 add HAM "$ADD_HAM"    >/dev/null
populate_run "$DOVECOT_NAME" 143 add INBOX "$ADD_INBOX" >/dev/null

# The container's startup findSpam may still be scanning (holding isbg's
# lockfile) — phase 1's assertions matched isbg's early "Got N mails" line,
# not its completion. Starting our own isbg run now would fail with
# "Lock file is present" (seen in CI). Wait for the lock to be released.
if ! wait_isbg_idle 180; then
  fail "phase 2: isbg still holding the lockfile (container-side run not finished)"
  dump_state
  exit 1
fi

log "running spam trainer (bounded 300s) ..."
# 2>&1: isbg's summary/trackfile lines go to stderr (python logging) —
# they must land in the log file the assertions grep
run_bounded 300 "spam trainer run" \
  docker exec "$ISBG_NAME" /usr/bin/imapfilter \
  -c /root/imapfilter/spamTrainer.lua >"$WORK/trainer2.log" 2>&1
if grep -qE "[0-9]+/${ADD_SPAM} spams learned" "$WORK/trainer2.log"; then
  pass "second run trained only the ${ADD_SPAM} new spams"
else
  fail "second run spam count (expected tolearn=${ADD_SPAM})"
  tail -5 "$WORK/trainer2.log"
fi
if grep -qE "[0-9]+/${ADD_HAM} hams learned" "$WORK/trainer2.log"; then
  pass "second run trained only the ${ADD_HAM} new hams"
else
  fail "second run ham count (expected tolearn=${ADD_HAM})"
fi
# trackfiles must keep the old uids (only new uids get processed)
if grep -q "Writing pastuids for folder spam: ${SPAM_COUNT} origpastuids" "$WORK/trainer2.log"; then
  pass "trackfile kept the ${SPAM_COUNT} old spam uids"
else
  fail "trackfile lost old spam uids"
fi

log "running spam filter (bounded 300s) ..."
run_bounded 300 "spam filter run" \
  docker exec "$ISBG_NAME" /usr/bin/imapfilter \
  -c /root/imapfilter/spamFilter.lua >"$WORK/filter2.log" 2>&1
expected_filter2=$((ADD_INBOX + ADD_HAM))
if grep -q "Got ${expected_filter2} mails to check" "$WORK/filter2.log"; then
  pass "second filter run checked only the ${expected_filter2} new inbox mails"
else
  fail "second filter count (expected Got ${expected_filter2})"
  tail -5 "$WORK/filter2.log"
fi

# ---------------------------------------------------------------- phase 3
step "phase 3: container recreate with same volume (nothing new)"
log "recreating ${ISBG_NAME} ..."
if ! compose up -d --force-recreate --no-deps isbg-e2e >/dev/null 2>&1; then
  fail "isbg recreate"
  dump_state
  exit 1
fi
if ! wait_until 30 "recreated container running" "container_running \$ISBG_NAME"; then
  fail "recreated container did not start"
  dump_state
  exit 1
fi

# Wait for the LAST learning marker ("hams learned") so both counts are
# guaranteed to be in the log before grepping (see phase 1 note).
if ! wait_until "$WAIT_STARTUP" "recreated learning run (spams+hams)" \
    "log_has \$ISBG_NAME 'hams learned'" \
    "docker logs --tail 1 \$ISBG_NAME 2>&1"; then
  fail "recreated learning run"
  docker logs "$ISBG_NAME" 2>&1 | tail -10
  dump_state
else
  logs=$(docker logs "$ISBG_NAME" 2>&1)
  if grep -q "0/0 spams learned" <<<"$logs"; then
    pass "recreated container re-learned no spams"
  else
    fail "recreated spam count (expected 0/0)"
  fi
  if grep -q "0/0 hams learned" <<<"$logs"; then
    pass "recreated container re-learned no hams"
  else
    fail "recreated ham count (expected 0/0)"
  fi
fi

if wait_until "$WAIT_SHORT" "recreated filtering run" \
    "log_has \$ISBG_NAME 'mails to check'" \
    "docker logs --tail 1 \$ISBG_NAME 2>&1"; then
  logs=$(docker logs "$ISBG_NAME" 2>&1)
  if grep -q "Got 0 mails to check" <<<"$logs"; then
    pass "recreated container filtered no new inbox mails"
  else
    fail "recreated filter count (expected Got 0)"
  fi
else
  fail "recreated filtering run"
fi

# Global re-check over ALL phases: no account may ever be skipped with a
# validation/runtime error (the log-mailbox regression must not reappear in
# later startup runs either).
if log_has "$ISBG_NAME" "ERROR: Skipping account"; then
  fail "an account was skipped with an error during the run"
  docker logs "$ISBG_NAME" 2>&1 | grep "ERROR: Skipping account" | sed 's/^/   /'
fi

echo
if [ "$FAILED" -ne 0 ]; then
  log "final state (run FAILED):"
  dump_state
  echo "E2E: FAILED"
  exit 1
fi
echo "E2E: all phases passed"
exit 0