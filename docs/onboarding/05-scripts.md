# 5. The scripts

Four Bash scripts glue systemd to Ansible:

| Script | Called by | Job |
|---|---|---|
| `scripts/converge.sh` | `ansible-estate.service` | Run the 24 scheduled playbooks, each in its own process, under the lock |
| `scripts/reconverge.sh` | `ansible-bootstrap.service` | Reset the repo to origin, then run `bootstrap.yml`, under the lock |
| `scripts/estate-shell.sh` | humans, with `sudo` | Give a manual run the same environment the timers get |
| `scripts/notify-result.sh` | both services' `ExecStopPost=` | Record the result, alert on failure |

`collect-debug.sh` and `flow-test.sh` are out of scope for this pass.

---

## 5.1 `scripts/converge.sh`

### Block: header and shell options

*`scripts/converge.sh` — lines 1–21*

```bash
#!/usr/bin/env bash
# converge.sh — the estate convergence runner (what ansible-estate.service runs).
#
# WHY THIS EXISTS (instead of pointing systemd straight at orchestrate.yml):
# orchestrate.yml chains playbooks with import_playbook, so they share ONE
# ansible-playbook process. If any play ends with all its hosts failed, Ansible
# prints "NO MORE HOSTS LEFT" and aborts the whole run — every later playbook is
# skipped. In practice one broken role (or unreachable Windows) stopped the
# entire estate from converging.
#
# This runner executes each playbook as its OWN ansible-playbook invocation, so a
# failure is contained: it is recorded, and the remaining playbooks still run.
# The script exits non-zero at the end if anything failed, so systemd still
# reports the unit as failed and notify-result.sh logs/alerts — but only AFTER
# giving every role a chance to converge.
#
# Usage:
#   ./converge.sh                 # full estate
#   ./converge.sh --linux         # Linux chain only
#   ./converge.sh --windows       # Windows chain only
set -o pipefail
```


**What.** Explains why the script exists, its three usages, and sets `pipefail` (a pipeline fails
if any command in it fails).

**Why the script exists.** `orchestrate.yml` runs everything in one `ansible-playbook` process. If
any play ends with all its hosts failed, Ansible prints `NO MORE HOSTS LEFT` and skips every later
playbook. One broken role, or unreachable Windows, used to stop the whole estate converging. Running
each playbook separately contains the failure. The script still exits non-zero at the end so
systemd marks the unit failed.

> **Rule:** a failure in one playbook must never stop the others from running, but must still be
> reported as a failed converge.

**Gotcha.** There is deliberately no `set -e` (exit on first error) or `set -u` (error on unset
variables). The loop below has to keep going after a failed `ansible-playbook`.

### Block: load the environment for manual runs

*`scripts/converge.sh` — lines 23–29*

```bash
# Load the Terraform-injected env for manual runs. Under systemd the unit already
# provides these via EnvironmentFile, and estate.env is root-owned 0640 (the
# service user cannot read it) — so test readability, never abort on it.
ENV_FILE="${ANSIBLE_ESTATE_ENV:-/etc/ansible/estate.env}"
if [ -r "$ENV_FILE" ]; then
  set -a; . "$ENV_FILE"; set +a
fi
```


**What.** If `estate.env` is readable, `set -a` marks every variable it defines for export, the
file is sourced (`.`), and `set +a` turns auto-export off again.

**Why "readable", not "exists".** The file is `0640 root:root`. Under systemd it is already loaded
by `EnvironmentFile=` (as root, before dropping to `ubuntu`), and `ubuntu` cannot read it. Testing
`-r` makes the script use the injected environment instead of failing.

**Gotcha.** Run by hand as `ubuntu`, the file is unreadable and **silently skipped**, so the
inventory widens to every estate in the region (§3.1). Use `estate-shell.sh`.

### Block: repo directory and self path

*`scripts/converge.sh` — lines 31–33*

```bash
REPO_DIR="${CONTROL_REPO_DIR:-/opt/control-repo}"
cd "$REPO_DIR" || { echo "FATAL: cannot cd to $REPO_DIR"; exit 1; }
SELF="$(readlink -f "$0")"
```


**What.** `cd` into the repo (default `/opt/control-repo`) so `ansible.cfg` is found, and record
this script's absolute path in `SELF` for the re-exec below.

### Block: why there is a lock

*`scripts/converge.sh` — lines 35–56*

```bash
# ONE ANSIBLE RUN AT A TIME on this node (ported from the Azure lab).
#
# reconverge.sh (ansible-bootstrap.timer, every half converge interval) runs
# `git reset --hard origin/<branch>` and `ansible-galaxy collection install
# --upgrade` in this repo. Without a lock it could do that halfway through this
# converge (which can run for an hour), so later playbooks would come from a
# newer commit and modules would load from a collection tree that was being
# rewritten. Both scripts take this lock; reconverge.sh skips its tick when we
# hold it, and we wait for it. scripts/flow-test.sh waits for it too, so a flow
# test never probes hosts that a converge is changing.
#
# The lock file sits in .git, which git never touches and the service user
# owns: in a world-writable directory such as /run/lock, Ubuntu's
# fs.protected_regular stops root opening a lock file ubuntu created.
#
# flock -o: the lock is held by the flock process, NOT inherited by the script.
# Otherwise the ssh ControlPersist masters ansible leaves behind for 60 s would
# keep holding it after the converge ends.
LOCK_FILE="${ANSIBLE_LOCK_FILE:-$REPO_DIR/.git/zms-ansible.lock}"
LOCK_WAIT_SECONDS="${LOCK_WAIT_SECONDS:-900}"
SSH_KEY_FILE="${ANSIBLE_SSH_KEY_FILE:-/etc/ansible/keys/ansible_rsa}"
KEY_WAIT_SECONDS="${KEY_WAIT_SECONDS:-900}"
```


**What.** Comment plus four settings: the lock file path, how long to wait for it (900 s), the SSH
key path, and how long to wait for the key (900 s). All can be overridden from the environment.

**Why a lock (rule R7).** `reconverge.sh` runs `git reset --hard` and a Galaxy install in this
directory. Halfway through an hour-long converge, later playbooks would come from a newer commit
and modules would load from a collection tree being rewritten.

**Why in `.git`.** Git never touches files it does not know about inside `.git`, and `ubuntu` owns
it. In a world-writable directory like `/run/lock`, Ubuntu's `fs.protected_regular` stops root from
opening a file another user created there, so a root-run tool could not take the lock.

**Why `flock -o`.** `-o` closes the lock file descriptor before running the command, so the lock is
held only by the `flock` process itself. Without it, the SSH `ControlPersist` processes Ansible
leaves behind for 60 s (§2.1) would inherit the descriptor and keep the lock after the converge.

### Block: wait for the key, then re-run self under the lock

*`scripts/converge.sh` — lines 57–80*

```bash
if [ -z "${ZMS_ANSIBLE_LOCKED:-}" ]; then
  # First boot: cloud-init enables both timers together. Wait for bootstrap.yml
  # to write the SSH key, WITHOUT the lock (bootstrap needs it to write the
  # key), instead of converging an estate we cannot log in to and then idling
  # for an hour.
  waited=0
  while [ ! -s "$SSH_KEY_FILE" ] && [ "$waited" -lt "$KEY_WAIT_SECONDS" ]; do
    [ "$waited" -eq 0 ] && echo "Waiting up to ${KEY_WAIT_SECONDS}s for ansible-bootstrap to write $SSH_KEY_FILE"
    sleep 15
    waited=$((waited + 15))
  done
  if [ ! -s "$SSH_KEY_FILE" ]; then
    echo "FATAL: $SSH_KEY_FILE is missing or empty after ${KEY_WAIT_SECONDS}s. bootstrap.yml writes it from the consolidated secret: journalctl -u ansible-bootstrap.service"
    exit 1
  fi
  export ZMS_ANSIBLE_LOCKED=1
  rc=0
  flock -o -w "$LOCK_WAIT_SECONDS" -E 75 "$LOCK_FILE" /bin/bash "$SELF" "$@" || rc=$?
  if [ "$rc" -eq 75 ]; then
    echo "FATAL: another Ansible run held $LOCK_FILE for ${LOCK_WAIT_SECONDS}s; not converging. The next timer tick retries."
    exit 1
  fi
  exit "$rc"
fi
```


**What.** This is a re-entry pattern. On the first entry `ZMS_ANSIBLE_LOCKED` is empty, so the
script:
1. polls every 15 s, up to 900 s, for the SSH key file to exist and be non-empty (`-s`);
2. gives up with a clear message if it never appears;
3. exports `ZMS_ANSIBLE_LOCKED=1` and runs **itself again** under
   `flock -o -w 900 -E 75 <lockfile> /bin/bash <self> <args>`. `-w 900` waits up to 900 s for the
   lock; `-E 75` makes `flock` exit with 75 if it timed out (so a timeout can be told apart from
   the converge's own exit codes);
4. the inner copy sees `ZMS_ANSIBLE_LOCKED=1`, skips this block and does the real work;
5. the outer copy maps 75 to a clear error and otherwise passes the inner exit code through.

**Why wait for the key without the lock.** On first boot both timers start together. `bootstrap.yml`
(under the lock, via `reconverge.sh`) writes the key. If converge took the lock first and waited
for the key inside it, the bootstrap could never take the lock to write it. Waiting first also
avoids "converging" an estate it cannot log in to and then idling for an hour.

**Gotchas.**
- If `ZMS_ANSIBLE_LOCKED` is already set in the caller's environment, the key wait **and the lock
  are skipped**. Nothing sets it except these two scripts, but do not export it in a shell you then
  use for manual runs.
- Worst case before any playbook runs: 15 min for the key plus 15 min for the lock, out of the
  unit's 60 min `TimeoutStartSec` (§6).

### Block: blast-radius settings

*`scripts/converge.sh` — lines 82–108*

```bash
# Blast-radius controls, overridable from the unit or the environment.
#
# Read the two together. max_fail_percentage aborts a play when the failed
# share of the CURRENT BATCH is strictly greater than the percentage, and then
# stops every remaining batch. Ansible's own serial "50%" rounds DOWN
# (ansible's pct_to_int: 9 hosts -> 4, 4, 1; 5 hosts -> 2, 2, 1), so on a
# lab-sized estate one failed host was 25-100% of its batch and ended the
# Linux baseline for everyone. (An earlier comment here said serial rounds UP
# and that 50% of nine hosts was a batch of five; it is four.)
#
# site.yml's Linux play therefore no longer uses these two values raw. It
# loads vars/rolling.yml, which turns them into even batches of at least two
# hosts and raises the threshold just enough that ONE failure in a batch is
# always tolerated; two or more still stop the play. Ten or more hosts at 50%
# get exactly the 20% asked for here. Same as the Azure lab.
#
# The Windows baseline play still uses the raw values, so the five-host
# Windows pool in examples/adds still aborts on a single failure; that is
# accepted, because the Windows chain is the AD chain.
#
# Raising the batch widens the blast radius of a bad change in exchange; the
# ceiling on that is deliberate: this never goes to 100%.
#
# ansible-estate.service sets both of these as Environment= and the values
# there must stay in step with these defaults.
ROLLING_BATCH="${ROLLING_BATCH:-50%}"
MAX_FAIL_PCT="${MAX_FAIL_PCT:-20}"
```


**What.** Two settings, defaults `50%` and `20`, passed to every playbook as `-e rolling_batch=…`
and `-e max_fail_pct=…`.

**Why.** The long comment is the history behind `vars/rolling.yml` (§4.4), and corrects an earlier
comment that claimed `serial` rounds up. Raising the batch size makes a bad change hit more hosts at
once; the comment says it is never to go to 100 %.

> **Rule:** `Environment=ROLLING_BATCH` / `MAX_FAIL_PCT` in `ansible-estate.service` must equal the
> defaults here. Nothing checks this.

**Gotcha.** `-e` (extra vars) has the highest precedence in Ansible. Any play or role that defines
its own `rolling_batch` or `max_fail_pct` is overridden on every scheduled run.

### Block: the Linux run list

*`scripts/converge.sh` — lines 110–155*

```bash
# Baseline first, then the Linux role services (independent of AD), then the
# Windows AD chain. Same order and intent as orchestrate.yml — see the design
# rules documented there. Full OS upgrades (ubuntu-setup / amazonlinux-setup) are
# deliberately NOT here: they reboot hosts and belong in a maintenance window.
LINUX_PLAYS=(
  # MUST be first: RHEL 8 ships Python 3.6, which ansible-core cannot use on a
  # managed node. This raw-based playbook installs python3.11 before any
  # Python-dependent task (including fact gathering) is attempted.
  playbooks/rhel8-python-bootstrap.yml
  site.yml
  playbooks/ubuntu-apache2.yml
  playbooks/amazonlinux-httpd.yml
  playbooks/sles-apache2.yml
  playbooks/rhel-httpd.yml
  playbooks/ubuntu-mysql.yml
  playbooks/amazonlinux-mysql.yml
  playbooks/sles-mariadb.yml
  playbooks/rhel-mariadb.yml
  playbooks/linux-fileshare.yml
  playbooks/linux-client.yml
  # --- Service desk (Flask + MySQL across the Ubuntu web/middleware/db trio) -
  # Must follow ubuntu-mysql.yml above: servicedesk-db.yml expects mysql.service
  # to already exist on the host it prepares. db -> middleware -> web -> client
  # is the only valid order, and each step depends on the one before it:
  #   db          creates the schema and the grant for the middleware host
  #   middleware  creates the tables and seeds them; it holds the credentials
  #   web         renders pages from the middleware over HTTP on :8091
  #   client      sends traffic at the web tier on :8090
  # Run web before middleware and its health check reports a 503 naming an
  # unreachable middleware — correct, but a wasted converge.
  #
  # NOT servicedesk-app.yml. That file still exists as a compatibility alias
  # that imports the middleware and web plays; listing it here as well would
  # deploy both tiers twice on every converge.
  #
  # All four are idempotent and fast on a converged estate: CREATE TABLE IF
  # NOT EXISTS is a no-op, pip no-ops once the venv is built, and the seeder
  # exits without writing once tickets exist. To stop deploying the service
  # desk on a schedule, delete these four lines; nothing else depends on them.
  playbooks/servicedesk-db.yml
  playbooks/servicedesk-middleware.yml
  playbooks/servicedesk-web.yml
  playbooks/servicedesk-client.yml
  # NOT playbooks/servicedesk-verify.yml -- it ends in asserts, so it would
  # mark the unit failed during a deliberate failure demo. Run it by hand.
)
```


**What.** A Bash array of 16 playbook paths, in order. `#` lines inside the parentheses are
comments, not elements.

**Why this order.** Interpreter bootstrap first (§4.2), baseline second, then services, then the
Service Desk in its fixed tier order. The `servicedesk-verify.yml` exclusion is deliberate: it ends
in assertions and would fail the unit during an intentional failure demo.

> **Rule:** to stop the Service Desk deploying on a schedule, delete its four lines. Nothing else
> depends on them.

**Gotchas.**
- ⚠ **Flag (stale comment):** line 130 calls the Service Desk "the Ubuntu web/middleware/db
  trio", and line 131 says it needs `mysql.service` from `ubuntu-mysql.yml`. The plays now target
  `role_<tier> & os_linux` on any distro, and the database role probes for MariaDB as well as MySQL.
  The ordering requirement (database server playbooks before `servicedesk-db.yml`) still holds.
- Rule R5: this array and `orchestrate.yml` must match by hand.

### Block: the Windows run list

*`scripts/converge.sh` — lines 156–170*

```bash
WINDOWS_PLAYS=(
  playbooks/windows-adds.yml
  # Additional WRITABLE domain controllers (role_adc). Must follow windows-adds
  # (it promotes into the forest that play creates) and precede windows-rodc (an
  # RODC replicates from a writable DC). NOT the same as role_dc: windows-adds
  # CREATES a forest on every role_dc host, so a second Role=dc host would build
  # a second forest rather than joining the first.
  playbooks/windows-adc.yml
  playbooks/windows-domain-join.yml
  playbooks/windows-rodc.yml
  playbooks/windows-iis.yml
  playbooks/windows-share.yml
  playbooks/windows-python.yml
  playbooks/windows-client.yml
)
```


**What.** Eight playbooks in AD dependency order.

**Why the ADC comment.** `windows-adds.yml` *creates a new forest* on every `role_dc` host. A second
DC must therefore be tagged `Role=adc`, not `dc`, or it would build a second, separate forest.

> **Rule:** exactly one `Role=dc` host per estate; at most one `adc` and one `rodc`. Terraform
> validates this; `windows-adds.yml` asserts it.

### Block: argument parsing

*`scripts/converge.sh` — lines 172–198*

```bash
usage() {
  echo "Usage: ${0##*/} [--linux|--windows]" >&2
  echo "  (no argument runs the full estate: Linux chain then Windows AD chain)" >&2
}

# The catch-all MUST be an error, not a fallback to the full estate. Until
# 2026-10-16 the default arm ran LINUX_PLAYS + WINDOWS_PLAYS, so a typo
# (./converge.sh --linuxx) silently ran all 27 playbooks INCLUDING the Windows
# AD chain against an operator who had asked for Linux only. "No argument"
# is now its own arm, so only a bare invocation gets the full estate.
if [ "$#" -gt 1 ]; then
  echo "FATAL: too many arguments (expected at most one, got $#)" >&2
  usage
  exit 2
fi

case "${1:-}" in
  "")        PLAYS=("${LINUX_PLAYS[@]}" "${WINDOWS_PLAYS[@]}") ;;
  --linux)   PLAYS=("${LINUX_PLAYS[@]}") ;;
  --windows) PLAYS=("${WINDOWS_PLAYS[@]}") ;;
  -h|--help) usage; exit 0 ;;
  *)
    echo "FATAL: unknown argument '$1'" >&2
    usage
    exit 2
    ;;
esac
```


**What.** At most one argument. No argument → both lists. `--linux` / `--windows` → one list. Help
prints usage. Anything else → exit 2.

**Why.** Before `b2553b9` (2026-10-19) the catch-all arm ran everything, so a typo like `--linuxx`
quietly ran the Windows AD chain for an operator who had asked for Linux only.

**Gotcha.** ⚠ **Flag (stale count):** the comment says "all 27 playbooks". It is 24 now.

### Block: the run loop

*`scripts/converge.sh` — lines 200–217*

```bash
FAILED=()
PASSED=()

for play in "${PLAYS[@]}"; do
  [ -f "$play" ] || { echo "SKIP (missing): $play"; continue; }
  echo "=============================================================="
  echo ">>> $play"
  echo "=============================================================="
  if ansible-playbook "$play" \
        -e "rolling_batch=${ROLLING_BATCH}" \
        -e "max_fail_pct=${MAX_FAIL_PCT}"; then
    PASSED+=("$play")
  else
    rc=$?
    echo "!!! FAILED (exit ${rc}): $play — continuing with the remaining playbooks"
    FAILED+=("$play")
  fi
done
```


**What.** For each playbook path: skip it with a `SKIP (missing)` line if the file does not exist;
otherwise run `ansible-playbook` with the two extra vars and record it as passed or failed. In the
`else` branch, `$?` is still the exit status of the `ansible-playbook` condition.

> **Rule (decided 2026-12-27):** a playbook file that does not exist is skipped, not counted as a
> failure. This is intended behaviour.

**Gotcha.** Because a skip leaves the converge green, a typo in either run list or a renamed
playbook shows up only as one `SKIP (missing)` line in the journal. After editing the run lists,
read the converge summary or `journalctl -u ansible-estate.service | grep SKIP`.

### Block: summary and exit code

*`scripts/converge.sh` — lines 219–229*

```bash
echo
echo "================= CONVERGE SUMMARY ================="
printf 'passed : %s\n' "${#PASSED[@]}"
for p in "${PASSED[@]}"; do printf '   ok   %s\n' "$p"; done
printf 'failed : %s\n' "${#FAILED[@]}"
for p in "${FAILED[@]}"; do printf '   FAIL %s\n' "$p"; done
echo "==================================================="

# Non-zero if anything failed, so systemd + notify-result.sh still flag it.
[ "${#FAILED[@]}" -eq 0 ] || exit 1
exit 0
```


**What.** Prints passed and failed lists, then exits 1 if anything failed, else 0.

**Context.** systemd records the exit code; `notify-result.sh` reads it as `SERVICE_RESULT` /
`EXIT_STATUS`.

---

## 5.2 `scripts/reconverge.sh`

### Block: header and strict mode

*`scripts/reconverge.sh` — lines 1–6*

```bash
#!/usr/bin/env bash
# reconverge.sh — cloud-init hook / systemd-timer entry point for the control
# node (Document 1 scaffolding). Pulls the control repo, refreshes collections,
# then re-applies bootstrap to itself. bootstrap.yml resolves the single
# consolidated credentials secret and writes the SSH key from it.
set -euo pipefail
```


**What.** Strict mode: `-e` exit on any failing command, `-u` error on unset variables, `pipefail`.

**Why strict here and not in `converge.sh`.** This script is a straight sequence. If the repo
cannot be updated, running `bootstrap.yml` from a half-updated tree is worse than stopping.

### Block: load the environment

*`scripts/reconverge.sh` — lines 8–19*

```bash
# Load the Terraform-injected environment (AWS_REGION, ANSIBLE_SECRET_NAME,
# CONTROL_REPO_DIR) for MANUAL runs. Under systemd the unit already injects these
# via EnvironmentFile (read as root), and estate.env is root-owned 0640 — so the
# 'ansible' service user CANNOT read it. Test readability (-r), not existence
# (-f): if unreadable we simply rely on the already-injected environment instead
# of aborting under 'set -e'.
ENV_FILE="${ANSIBLE_ESTATE_ENV:-/etc/ansible/estate.env}"
if [ -r "$ENV_FILE" ]; then
  set -a
  . "$ENV_FILE"
  set +a
fi
```


**What.** Same readable-only sourcing as `converge.sh`.

**Gotcha.** ⚠ **Flag (stale comment):** it calls the service user `'ansible'`. The units run as
`ubuntu`.

### Block: repo dir, self path, lock

*`scripts/reconverge.sh` — lines 21–41*

```bash
REPO_DIR="${CONTROL_REPO_DIR:-/opt/control-repo}"
SELF="$(readlink -f "$0")"

# One Ansible run at a time on this node: everything below rewrites the repo
# and its collections, which an estate converge in progress is reading. If
# converge.sh holds the lock, skip this tick rather than wait (a converge can
# run for an hour; the key and collections are already in place from the last
# refresh, and the timer comes back in half a converge interval). converge.sh
# never takes the lock before the SSH key exists, so a first boot is not
# blocked. See the lock notes in scripts/converge.sh. Same as the Azure lab.
LOCK_FILE="${ANSIBLE_LOCK_FILE:-$REPO_DIR/.git/zms-ansible.lock}"
if [ -z "${ZMS_ANSIBLE_LOCKED:-}" ]; then
  export ZMS_ANSIBLE_LOCKED=1
  rc=0
  flock -o -n -E 75 "$LOCK_FILE" /bin/bash "$SELF" "$@" || rc=$?
  if [ "$rc" -eq 75 ]; then
    echo "An estate converge holds $LOCK_FILE; skipping this repo refresh. The next ansible-bootstrap.timer tick runs it."
    exit 0
  fi
  exit "$rc"
fi
```


**What.** Same re-entry pattern as `converge.sh`, with one difference: `flock -n` (non-blocking).
If the lock is held, `flock` exits 75 at once, and the script prints a message and exits **0**.

**Why skip instead of wait.** A converge can run for an hour. The key and collections are already in
place from the previous refresh, and the bootstrap timer comes back in half a converge interval.
Exiting 0 keeps a busy lock from being reported as a failed bootstrap.

**Context.** There is no first-boot deadlock: `converge.sh` never takes the lock before the key
exists, and the key is written by this script's `bootstrap.yml`.

### Block: ignore the exec bit

*`scripts/reconverge.sh` — lines 43–62*

```bash
cd "${REPO_DIR}"

# The control node's bootstrap runs `chmod +x /opt/control-repo/scripts/*.sh`
# after cloning. Those files are 100644 in the repo, so the chmod flips them to
# 100755 and git reports them as modified forever — every debug bundle shows
#   M scripts/collect-debug.sh
#   M scripts/reconverge.sh
# which looks like someone edited the node by hand. It is only the exec bit.
#
# It is not cosmetic, and it has already cost a full estate outage. On
# ip-10-188-30-54 (2026-09-14) origin moved 068e812..87cebeb, that commit touched
# scripts/collect-debug.sh, and the pull refused:
#   error: Your local changes to the following files would be overwritten by merge:
#           scripts/collect-debug.sh
#   Aborting
# Under `set -e` this script then exited 1 before ansible-playbook bootstrap.yml
# ever ran, so /etc/ansible/keys/ansible_rsa was never written and every
# subsequent estate converge failed with UNREACHABLE on all three Linux hosts.
# The reported error named a debug script nobody had edited.
git config core.fileMode false
```


**What.** `core.fileMode false` tells Git to ignore permission changes when comparing files.

**Why.** The recorded incident: on 2026-09-14 the cloud-init's `chmod +x scripts/*.sh` made Git see
every script as modified; an upstream change to one of them made `git pull` refuse; under `set -e`
the script exited before `bootstrap.yml`; the key was never written; every converge failed with
UNREACHABLE. The error message named a debug script nobody had touched.

**Gotcha.** ⚠ **Flag (stale comment, now belt-and-braces):** the comment says the scripts are
`100644` in the repo. At `9dd0b5b` all six are recorded as `100755`, so the chmod no longer changes
anything and this setting no longer prevents a real problem. It is harmless to keep.

### Block: hard reset to origin

*`scripts/reconverge.sh` — lines 64–80*

```bash
# Bring the working tree to exactly origin/<branch>, rather than merging into it.
#
# `git pull --ff-only` is the wrong verb for this machine. The control node is a
# pure CONSUMER of the repo — nothing here is ever authored locally, and anything
# that differs is drift to be discarded, not work to be preserved. A pull refuses
# to proceed whenever the tree is dirty for any reason (the exec bit above, a
# half-finished hand edit during debugging, a partially-applied file), which
# converts a cosmetic difference into a total converge failure. reset --hard
# cannot get stuck in that state, and it is what the Terraform cloud-init
# bootstrap script already does for the same repo, so the two entry points now
# behave identically.
#
# If you need to test a local change on the node, expect it to be erased at the
# next timer tick. Commit and push instead.
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
git fetch --prune origin
git reset --hard "origin/${BRANCH}"
```


**What.** Fetches from `origin` (pruning deleted branches) and moves the working tree to exactly
`origin/<current branch>`, discarding anything different.

> **Rule (R9):** the control node only consumes this repo. Any local change is drift and is erased
> at the next tick. To test a change on the node, commit and push it.

**Why `reset --hard` instead of `pull`.** A pull refuses to proceed on a dirty tree, turning a
cosmetic difference into a total converge failure. A reset cannot get stuck that way, and it is
what the Terraform cloud-init already does, so both entry points behave the same.

**Gotchas.**
- If `git fetch` fails (GitHub outage, DNS, NAT gateway down), `set -e` ends the script **before**
  `bootstrap.yml` runs. The existing key and collections stay in place, so this is usually
  harmless, but a rotated SSH key would not be picked up until fetch works again.
- The control node clones `github.com/zms-pm-specialist/ansible-aws-zms-lab`. Local clones push to
  `198sahilaws/ansible-aws-zms-lab`. **A fix pushed only to the second never reaches a control
  node.**
- On a detached HEAD, `rev-parse --abbrev-ref HEAD` prints `HEAD` and the reset target becomes
  `origin/HEAD`. Not expected on a node built by cloud-init.

### Block: restore the exec bit

*`scripts/reconverge.sh` — lines 82–89*

```bash
# reset --hard rewrites these at their recorded mode, and with core.fileMode
# false that means 644 — so the exec bit the bootstrap applied is stripped on
# every converge. The systemd units are immune (they invoke `/bin/bash <script>`
# deliberately), but a human typing ./scripts/collect-debug.sh is not. Re-apply.
# The permanent fix is to record the bit in git itself, once, from a workstation:
#   git update-index --chmod=+x scripts/*.sh && git commit -m 'mark scripts executable'
# after which this line becomes a no-op.
chmod +x scripts/*.sh 2>/dev/null || true
```


**What.** `chmod +x` on every script, ignoring errors.

**Why.** For humans who type `./scripts/x.sh`. The systemd units call `/bin/bash <script>` and do
not need the bit.

**Gotcha.** ⚠ **Flag (redundant now):** the "permanent fix" the comment describes (record `+x` in
Git) has been done, so this line is a no-op.

### Block: why collections are not installed here

*`scripts/reconverge.sh` — lines 91–104*

```bash
# Collections are NOT refreshed here. They used to be, with an
#   ansible-galaxy collection install --upgrade -r requirements.yml
# immediately above — but bootstrap.yml's "Install required collections" task
# runs the identical command moments later in the ansible-playbook call below,
# so every bootstrap tick paid for two full galaxy resolutions against the
# network. At a 30-minute cadence that is 96 redundant installs a day.
#
# The playbook's copy is the one that survives, for two reasons: it reports
# changed/ok in the play output where anyone reading a converge log will see
# it, and it is still correct when bootstrap.yml is run by hand without this
# script. The bare-node chicken-and-egg that motivated doing it in the shell
# first is already handled a layer down — the control node's cloud-init runs
# `ansible-galaxy collection install -r requirements.yml -p collections`
# before this script ever executes (see modules/ansible-control/cloud-init.yaml).
```


**What.** Comment only. The Galaxy install used to be here as well as in `bootstrap.yml`. It was
removed in `b2553b9` because the two ran back to back. At a 30-minute cadence that is 48 ticks a
day, each paying for two Galaxy resolutions: 96 installs, of which 48 were redundant. (The comment
calls all 96 "redundant"; the arithmetic says half.)

### Block: run the self-converge

*`scripts/reconverge.sh` — lines 106–109*

```bash
# AWS_REGION and ANSIBLE_SECRET_NAME are injected into the environment by the
# control node's cloud-init (Terraform module.secrets / ansible-control). The
# IAM GetSecretValue policy is scoped to that one secret ARN.
ansible-playbook bootstrap.yml
```


**What.** Runs `bootstrap.yml` (§4.6).

### Block: trailing comment

*`scripts/reconverge.sh` — lines 111–113*

```bash
# To converge the estate on a schedule, a second timer can run:
#   ansible-playbook site.yml --check --diff   # alert on drift, then enforce
#   ansible-playbook site.yml
```


⚠ **Flag (stale comment):** it suggests that "a second timer can run" `site.yml` on a schedule.
That timer exists (`ansible-estate.timer`) and runs `converge.sh`, not `site.yml`.

---

## 5.3 `scripts/estate-shell.sh`

### Block: header and strict mode

*`scripts/estate-shell.sh` — lines 1–24*

```bash
#!/usr/bin/env bash
# estate-shell.sh — run Ansible by hand on the control node with exactly the
# environment the systemd units see.
#
# WHY. /etc/ansible/estate.env is 0640 root:root (Terraform's cloud-init writes
# it that way): systemd reads it as root before dropping to the ubuntu user,
# but ubuntu itself cannot. So a manual `ansible-playbook` run as ubuntu has no
# AWS_REGION, no ANSIBLE_SECRET_NAME and no ANSIBLE_ESTATE: inventory/aws_ec2.yml
# then falls back to every ManagedBy=Terraform instance in the account (other
# deployments' hosts included), and every secret lookup fails. converge.sh
# only sources the file when it is readable, so it does not help either. This
# script reads the file as root, exports it, and drops to the service user in
# the repo directory. Same script as the Azure lab's.
#
# Usage (on the control node):
#   sudo /opt/control-repo/scripts/estate-shell.sh                 # interactive shell
#   sudo /opt/control-repo/scripts/estate-shell.sh ansible-inventory --graph
#   sudo /opt/control-repo/scripts/estate-shell.sh ansible-playbook playbooks/servicedesk-verify.yml
#   sudo /opt/control-repo/scripts/estate-shell.sh scripts/converge.sh --linux
#
# Runs as ubuntu, never as root: the SSH key, fact cache and log directory are
# owned by ubuntu, and a root run would leave root-owned files behind that the
# next timer run cannot write (see the fact-cache note in collect-debug.sh).
set -euo pipefail
```


**What.** Explains the problem and lists the four ways to use it.

**Why.** `ubuntu` cannot read `estate.env`, so a manual run as `ubuntu` has no region, no secret
name and no estate filter: the inventory sees every managed instance in the region and every secret
lookup fails. Running as root would read the file but leave root-owned fact-cache and log files
behind that the next timer run cannot overwrite. This script reads the file as root, then drops to
`ubuntu` with that environment.

### Block: preconditions

*`scripts/estate-shell.sh` — lines 26–37*

```bash
ENV_FILE="${ANSIBLE_ESTATE_ENV:-/etc/ansible/estate.env}"
SERVICE_USER="${ANSIBLE_SERVICE_USER:-ubuntu}"

if [ "$(id -u)" -ne 0 ]; then
  echo "Run with sudo: estate.env is readable by root only." >&2
  exit 1
fi
if [ ! -r "$ENV_FILE" ]; then
  echo "Cannot read $ENV_FILE. Has the control node's cloud-init finished?" >&2
  echo "  sudo cloud-init status --long; sudo tail -n 50 /var/log/zms-control-bootstrap.log" >&2
  exit 1
fi
```


**What.** Must be run as root (via `sudo`), and `estate.env` must be readable. Otherwise it explains
what to check.

### Block: export the environment

*`scripts/estate-shell.sh` — lines 39–49*

```bash
set -a
# shellcheck disable=SC1090
. "$ENV_FILE"
set +a

# boto3 and the AWS CLI read AWS_DEFAULT_REGION as well as AWS_REGION; set both
# so an ad-hoc `aws ...` or python3 -c 'import boto3' in this shell agrees with
# the inventory.
if [ -n "${AWS_REGION:-}" ] && [ -z "${AWS_DEFAULT_REGION:-}" ]; then
  export AWS_DEFAULT_REGION="$AWS_REGION"
fi
```


**What.** Sources `estate.env` with auto-export, then also sets `AWS_DEFAULT_REGION` from
`AWS_REGION` if missing, so the AWS CLI and boto3 agree with the inventory.

### Block: repo dir and HOME

*`scripts/estate-shell.sh` — lines 51–55*

```bash
REPO_DIR="${CONTROL_REPO_DIR:-/opt/control-repo}"
cd "$REPO_DIR"

USER_HOME="$(getent passwd "$SERVICE_USER" | cut -d: -f6)"
export HOME="${USER_HOME:-/home/$SERVICE_USER}"
```


**What.** `cd` into the repo and set `HOME` to `ubuntu`'s home, looked up with `getent`.

**Why.** Under `sudo`, `HOME` may still point at root's home, and tools that write to `~` (Galaxy's
cache, SSH) would write there as `ubuntu` and fail.

### Block: drop privileges and run

*`scripts/estate-shell.sh` — lines 57–62*

```bash
# runuser without --login keeps the environment built above.
if [ "$#" -gt 0 ]; then
  exec runuser -u "$SERVICE_USER" -- "$@"
fi
echo "Estate shell: ${ANSIBLE_ESTATE:-?} (region ${AWS_REGION:-?}) as $SERVICE_USER in $REPO_DIR. Exit to leave."
exec runuser -u "$SERVICE_USER" -- bash --norc -i
```


**What.** With arguments: replace this process (`exec`) with the command, run as `ubuntu` through
`runuser`. Without arguments: an interactive `bash` as `ubuntu`, without reading `.bashrc`.

**Why `runuser` without `--login`.** A login shell would reset the environment and lose everything
just exported.

**Gotcha.** `bash --norc` means none of `ubuntu`'s aliases or prompt customisations. This is on
purpose: the environment is exactly the timers' environment.

---

## 5.4 `scripts/notify-result.sh`

### Block: header and inputs

*`scripts/notify-result.sh` — lines 1–14*

```bash
#!/usr/bin/env bash
# systemd ExecStopPost hook. Records each converge's result to a persistent log,
# and on failure to a dedicated failures log (so a CloudWatch alarm / cron can
# watch a single file) and optionally publishes to SNS. Called with one arg: the
# label ("bootstrap" or "estate"). Always exits 0 so it never alters the unit's
# own result.
set -u

LABEL="${1:-ansible}"
LOG_DIR="${ANSIBLE_LOG_DIR:-/var/log/ansible}"
RESULT="${SERVICE_RESULT:-unknown}"   # systemd: 'success' or e.g. 'exit-code'
STATUS="${EXIT_STATUS:-?}"            # systemd: numeric exit status
TS="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
HOST="$(hostname)"
```


**What.** Runs as `ExecStopPost=` after either service finishes, with one argument naming which
(`bootstrap` or `estate`). systemd passes `SERVICE_RESULT` (`success`, `exit-code`, `timeout`…) and
`EXIT_STATUS` to post-stop commands. Only `-u` is set, and the script always exits 0.

**Why always 0.** A failing `ExecStopPost=` command (one not prefixed with `-`) can mark the unit
failed. Recording the result must never change it.

### Block: append to the status log

*`scripts/notify-result.sh` — lines 16–17*

```bash
mkdir -p "$LOG_DIR" 2>/dev/null || true
echo "$TS ${LABEL} result=${RESULT} exit=${STATUS} host=${HOST}" >> "$LOG_DIR/converge-status.log" 2>/dev/null || true
```


**What.** One line per run to `/var/log/ansible/converge-status.log`. Every command is guarded with
`|| true` so a full disk or missing directory is ignored.

### Block: on failure, the failures log

*`scripts/notify-result.sh` — lines 19–21*

```bash
if [ "$RESULT" != "success" ]; then
  echo "$TS ${LABEL} FAILED (exit=${STATUS}) — inspect: journalctl -u ansible-${LABEL}.service" \
    >> "$LOG_DIR/converge-failures.log" 2>/dev/null || true
```


**What.** On any result other than `success`, one line to `converge-failures.log`, with the
`journalctl` command to read the details.

**Why a separate file.** A CloudWatch alarm or a cron job can watch one small file.

### Block: optional SNS alert

*`scripts/notify-result.sh` — lines 23–42*

```bash
  # Optional alert: set ANSIBLE_ALERT_SNS_TOPIC_ARN in /etc/ansible/estate.env.
  # Region comes from AWS_REGION (Terraform injects it into estate.env). Do NOT
  # hardcode a region fallback — a wrong region silently publishes nowhere. If
  # AWS_REGION is unset, extract it from the topic ARN (arn:aws:sns:<region>:...).
  if [ -n "${ANSIBLE_ALERT_SNS_TOPIC_ARN:-}" ] && command -v aws >/dev/null 2>&1; then
    SNS_REGION="${AWS_REGION:-$(echo "$ANSIBLE_ALERT_SNS_TOPIC_ARN" | cut -d: -f4)}"
    if [ -n "$SNS_REGION" ]; then
      aws sns publish \
        --region "$SNS_REGION" \
        --topic-arn "$ANSIBLE_ALERT_SNS_TOPIC_ARN" \
        --subject "Ansible ${LABEL} converge FAILED on ${HOST}" \
        --message "$(tail -n 40 "$LOG_DIR/converge-failures.log" 2>/dev/null)" \
        >/dev/null 2>&1 || true
    else
      echo "$TS ${LABEL} SNS alert skipped: no AWS_REGION and none in topic ARN" \
        >> "$LOG_DIR/converge-failures.log" 2>/dev/null || true
    fi
  fi
fi
exit 0
```


**What.** If `ANSIBLE_ALERT_SNS_TOPIC_ARN` is set and the `aws` CLI exists, publish the last 40
lines of the failures log to that SNS topic. The region comes from `AWS_REGION`, or else from the
fourth `:`-separated field of the topic ARN, never from a hard-coded default.

**Why no default region.** A wrong region publishes nowhere, silently.

**Gotcha.** ⚠ **Flag (inert as provisioned):** nothing the lab builds makes this path work.
Terraform writes no `ANSIBLE_ALERT_SNS_TOPIC_ARN` into `estate.env`, the control node's IAM role
grants no `sns:Publish`, and cloud-init does not install the AWS CLI. With all errors sent to
`/dev/null` and `|| true`, a half-configured alert (topic set, permission missing) fails without a
trace. To use it you would need to add all three. *Whether the Ubuntu AMI ships an `aws` binary
was not checked.*
