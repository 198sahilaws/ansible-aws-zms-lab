#!/usr/bin/env bash
# reconverge.sh — cloud-init hook / systemd-timer entry point for the control
# node (Document 1 scaffolding). Pulls the control repo, refreshes collections,
# then re-applies bootstrap to itself. bootstrap.yml resolves the single
# consolidated credentials secret and writes the SSH key from it.
set -euo pipefail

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
    # Exit 75, not 0. The unit lists 75 in SuccessExitStatus, so systemd still
    # treats a skip as success, but notify-result.sh can now log it as
    # result=skipped instead of result=success. With exit 0, a node whose every
    # real refresh failed still logged a "success" whenever an estate run
    # overlapped, which made a four-day outage look intermittent.
    echo "An estate converge holds $LOCK_FILE; skipping this repo refresh. The next ansible-bootstrap.timer tick runs it."
    exit 75
  fi
  exit "$rc"
fi

cd "${REPO_DIR}"

# Every git command below needs to read and rewrite .git/index. If something run
# as root has taken it over (a root `git status` rewrites it as root:root 0600),
# git dies with only "fatal: .git/index: index file open failed: Permission
# denied". Under the timer, ansible-bootstrap.service's ExecStartPre hands the
# tree back to ubuntu before this script starts; this catches a manual run and
# says what to do. Root passes -r/-w on anything, so a root run is not stopped.
if [ -e .git/index ] && { [ ! -r .git/index ] || [ ! -w .git/index ]; }; then
  echo "FATAL: $(id -un) cannot read or write ${REPO_DIR}/.git/index ($(stat -c '%U:%G %a' .git/index)). Something ran git here as another user." >&2
  echo "  Fix: sudo chown -R ubuntu:ubuntu ${REPO_DIR}   (the next ansible-bootstrap.timer tick also does this)" >&2
  exit 1
fi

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

# reset --hard rewrites these at their recorded mode, and with core.fileMode
# false that means 644 — so the exec bit the bootstrap applied is stripped on
# every converge. The systemd units are immune (they invoke `/bin/bash <script>`
# deliberately), but a human typing ./scripts/collect-debug.sh is not. Re-apply.
# The permanent fix is to record the bit in git itself, once, from a workstation:
#   git update-index --chmod=+x scripts/*.sh && git commit -m 'mark scripts executable'
# after which this line becomes a no-op.
chmod +x scripts/*.sh 2>/dev/null || true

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

# AWS_REGION and ANSIBLE_SECRET_NAME are injected into the environment by the
# control node's cloud-init (Terraform module.secrets / ansible-control). The
# IAM GetSecretValue policy is scoped to that one secret ARN.
ansible-playbook bootstrap.yml

# To converge the estate on a schedule, a second timer can run:
#   ansible-playbook site.yml --check --diff   # alert on drift, then enforce
#   ansible-playbook site.yml
