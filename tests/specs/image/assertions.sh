#!/usr/bin/env bash
#
# Assertions that run INSIDE the built image (mounted by test-image.sh).
# Each check prints PASS/FAIL; the script exits non-zero if any check fails.
#
# Covers: removed packages, venv state (pip dropped, isbg intact), kept
# license files, removed dev files, and a spamd start+scan smoke test.

set -uo pipefail

FAILED=0
CHECKS=0

check() {
  # check <description> <command...>
  local desc="$1"
  shift
  CHECKS=$((CHECKS + 1))
  if "$@" >/dev/null 2>&1; then
    echo "   PASS: ${desc}"
  else
    echo "   FAIL: ${desc}"
    FAILED=1
  fi
}

# predicate helpers (used as check arguments)
not_installed() {
  ! grep -q '^ii' <<<"$(dpkg -l "$1" 2>/dev/null)"
}

file_count_eq() {
  # file_count_eq <expected> <find-args...>
  local expected="$1"
  shift
  local actual
  actual=$(find "$@" 2>/dev/null | wc -l | tr -d ' ')
  [ "$actual" -eq "$expected" ]
}

file_count_ge() {
  local expected="$1"
  shift
  local actual
  actual=$(find "$@" 2>/dev/null | wc -l | tr -d ' ')
  [ "$actual" -ge "$expected" ]
}

echo "== packages removed from the image =="
check "cron not installed"              not_installed cron
check "libdbd-mysql-perl not installed" not_installed libdbd-mysql-perl
check "python3-pip not installed"       not_installed python3-pip
check "python3-venv not installed"      not_installed python3-venv
check "python3-setuptools not installed" not_installed python3-setuptools

echo "== venv state =="
check "no pip scripts in venv/bin"      bash -c '! ls /usr/local/pythonVenv/bin/pip* >/dev/null 2>&1'
check "venv python cannot import pip"   bash -c '! /usr/local/pythonVenv/bin/python -c "import pip" >/dev/null 2>&1'
check "isbg CLI runs"                   /usr/local/pythonVenv/bin/isbg --version
check "isbg module imports"             /usr/local/pythonVenv/bin/python -c 'import isbg'

echo "== runtime components =="
check "Mail::SpamAssassin loads"        perl -MMail::SpamAssassin -e 1
check "Razor2 plugin loads"             perl -MMail::SpamAssassin::Plugin::Razor2 -e 1
check "spamc runs"                      spamc --version
check "sa-learn runs"                   sa-learn --version
check "pyzor present"                   bash -c 'command -v pyzor'
check "razor-admin present"             bash -c 'command -v razor-admin'
check "imapfilter present"              bash -c 'command -v imapfilter'
check "imapfilter lua scripts present"  bash -c '[ -f /root/imapfilter/spamTrainer.lua ] && [ -f /root/imapfilter/spamFilter.lua ] && [ -f /root/imapfilter/confLoader.lua ]'
check "startup scripts present"         bash -c '[ -x /root/startup.sh ] && [ -x /root/status.sh ]'

echo "== file slimming kept correct =="
check "copyright/license files kept"    file_count_ge 100 /usr/share/doc -type f -name copyright
check "perl dev headers/pod removed"    file_count_eq 0 /usr/lib -path '*/perl/*' -name '*.h'
check "perl pod docs removed"           file_count_eq 0 /usr/lib -path '*/perl/*' -name '*.pod'
check "man pages removed"               bash -c '[ ! -d /usr/share/man ]'
check "apt lists removed"               bash -c '[ ! -d /var/lib/apt/lists ] || [ -z "$(ls -A /var/lib/apt/lists 2>/dev/null)" ]'

echo "== spamd smoke test =="
if bash -c '
  chown -R debian-spamd /var/lib/spamassassin 2>/dev/null
  mkdir -p /var/lib/spamassassin/.spamassassin
  chown -R debian-spamd /var/lib/spamassassin
  echo "OPTIONS=\"--allow-tell --create-prefs --max-children 5 --helper-home-dir=/var/lib/spamassassin --username=debian-spamd --syslog=stderr \"" >> /etc/default/spamd
  service spamd start >/dev/null 2>&1
  sleep 3
  su -c "printf \"Subject: lunch\n\nmeet at noon?\n\" | spamc" debian-spamd 2>&1 | grep -q "X-Spam-Status"
'; then
  CHECKS=$((CHECKS + 1))
  echo "   PASS: spamd starts and returns X-Spam-Status"
else
  CHECKS=$((CHECKS + 1))
  echo "   FAIL: spamd starts and returns X-Spam-Status"
  FAILED=1
fi

echo
echo "Image checks: ${CHECKS} total, failed: ${FAILED}"
[ "$FAILED" -eq 0 ] || exit 1
exit 0