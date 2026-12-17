# Automated Tests

This directory contains the automated test suites for docker_isbg. They run
**both locally and in GitHub Actions** (`.github/workflows/test.yml`) — the
CI pipeline calls the exact same entry point.

## Structure

```
tests/
├── test.sh                  # entry point: ./test.sh [lint|image|e2e|all]
├── specs/                   # one folder per suite (test definitions)
│   ├── lint/
│   │   └── run.sh           # hadolint + shellcheck (in throwaway containers)
│   ├── image/
│   │   ├── run.sh           # builds the image + size guard
│   │   └── assertions.sh    # checks executed INSIDE the built image
│   └── e2e/
│       └── run.sh           # orchestration: build, phases, assertions, cleanup
└── test-dependencies/       # infrastructure the suites need
    ├── docker-compose.yml   # e2e test containers (declaratively defined)
    └── dovecot/             # mock IMAP server fixtures + populate tool
```

`test.sh` dispatches to `specs/<name>/run.sh`. To add a suite: create
`specs/<name>/run.sh` and add the name to `SPECS` in `test.sh` (and a step
in the CI workflow). Suites that need containers/fixtures add them to
`test-dependencies/`.

## Requirements

- A running Docker daemon + Docker Compose (v2+; preinstalled on GitHub
  Actions runners and in Docker Desktop)
- Nothing else: TLS certs are generated with the image's own `openssl`, and
  the test-message populate tool runs as a compose service inside the docker
  network. No host `openssl`/`python` needed.

## Running locally

```bash
tests/test.sh                # all suites (lint, image, e2e)
tests/test.sh lint           # single suite
tests/test.sh image e2e      # selected suites
```

Each suite exits non-zero on failure; `test.sh` prints a timestamped
summary. For debugging a failed e2e run, set `KEEP_WORK=1` to keep the
containers, network and workdir in place (clean up manually afterwards):

```bash
KEEP_WORK=1 tests/test.sh e2e
```

## Suites

### `lint` (~30 s)

- **hadolint** on the `Dockerfile` (uses the repo-root `.hadolint.yaml`,
  which documents the few deliberately ignored rules)
- **shellcheck** (severity `warning` and above) on `scripts/*.sh` and all
  test scripts

Both run in throwaway containers — no local tool installation needed.

### `image` (~3-5 min, dominated by the build)

Builds the image from the repo `Dockerfile`, then asserts:

- **size guard**: image < 400 MB (regression guard; the slimmed image is
  ~318 MB, the pre-slimming image was 442 MB)
- removed packages are gone (`cron`, `libdbd-mysql-perl`, `python3-pip`,
  `python3-venv`, `python3-setuptools`)
- venv state: pip dropped, `isbg` CLI + module still work
- runtime components present and functional (`Mail::SpamAssassin`, Razor2
  plugin, `spamc`, `sa-learn`, `pyzor`, `razor-admin`, `imapfilter`, lua
  scripts, startup scripts)
- license (`copyright`) files kept, perl dev headers/pod + man pages removed
- `spamd` starts and returns `X-Spam-Status` for a scanned message

### `e2e` (~5-10 min)

Full behaviour test against a throwaway **Dovecot 2.4.5** IMAP server. The
test containers are defined declaratively in
`test-dependencies/docker-compose.yml` (pinned image — the config in
`dovecot/` matches 2.4.x syntax):

- `dovecot-test` — mock IMAP server
- `isbg-e2e` — the image under test (built by the script: base image +
  test CA trust store)
- `populate` — one-shot tool service (profile `tools`) that seeds test
  messages inside the docker network

`specs/e2e/run.sh` is pure orchestration (`docker compose up/down`,
phases, assertions, cleanup):

1. **Phase 1** — fresh volume: the first run learns all seeded messages
   (12 spam, 8 ham) and filters all inbox messages (5 + the 8 ham-folder
   mails the trainer moves to the inbox); healthcheck turns `healthy`.
   A **second account** (`logaccount.conf`: `spamHandling: "no"`, only
   `folders.inbox`, `mailLifetime` + `deleteMail`) guards the regression
   that accounts without spam handling must validate **without**
   `folders.spam` and never trigger an isbg run.
2. **Phase 2** — after adding 3 spam + 2 ham + 3 inbox messages, a second
   run in the same container trains/filters **only the new mail** (and the
   trackfiles keep the old uids).
3. **Phase 3** — after a container **recreate** with the same volume, the
   startup run learns/filters **nothing new** (trackfiles survive).

The TLS cert for imapfilter's certificate verification is generated per run
and added to a derived test image's trust store. All test messages have
unique bodies so SpamAssassin duplicate detection can't skew the counts.

Everything is cleaned up on exit (containers, network, images, workdir).

### Test output and feedback

All output is timestamped. Long wait phases report progress every 15 s
(elapsed/total time plus the container's latest log line) and print the
last command output on timeout, so you can see whether the test is alive
and why a wait failed. Container commands (e.g. the trainer run) execute
with a hard timeout (300 s) and periodic progress messages — a hung test
can no longer block the suite silently. Containers are checked to be
running before long waits begin (fail-fast instead of waiting blind), and
failures print a state dump (`compose ps` / `docker ps -a`) for diagnosis.

## CI

`.github/workflows/test.yml` runs the three suites as separate steps on
pushes to `main`/`dev`/`test` and on pull requests targeting `main`/`dev`.
The job has a 30-minute timeout.