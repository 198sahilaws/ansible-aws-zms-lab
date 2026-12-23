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

# Load the Terraform-injected env for manual runs. Under systemd the unit already
# provides these via EnvironmentFile, and estate.env is root-owned 0640 (the
# service user cannot read it) — so test readability, never abort on it.
ENV_FILE="${ANSIBLE_ESTATE_ENV:-/etc/ansible/estate.env}"
if [ -r "$ENV_FILE" ]; then
  set -a; . "$ENV_FILE"; set +a
fi

REPO_DIR="${CONTROL_REPO_DIR:-/opt/control-repo}"
cd "$REPO_DIR" || { echo "FATAL: cannot cd to $REPO_DIR"; exit 1; }
SELF="$(readlink -f "$0")"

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
  # --- ZMS microservices demo application ----------------------------------
  # Must follow the *-mariadb plays above: zms-app-db.yml expects
  # mariadb.service to already exist on the hosts it prepares.
  #
  # These three are the reason the app self-heals unattended. THIS array -- not
  # orchestrate.yml -- is what the hourly ansible-estate timer actually runs, so
  # a playbook missing here never runs on a schedule no matter what
  # orchestrate.yml imports. Keep the two lists in step when adding a playbook.
  #
  # All three are idempotent and fast on a converged estate: the seeder no-ops
  # once rows exist and pip no-ops once the venv is built. To stop deploying the
  # demo app on a schedule, delete these three lines; nothing else depends on
  # them.
  playbooks/zms-app-db.yml
  playbooks/zms-app-services.yml
  playbooks/zms-app-frontend.yml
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
  # NOT playbooks/zms-app-verify.yml -- it ends in an assert, so it would mark
  # the unit failed during a deliberate failure demo. Run it by hand.
)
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
