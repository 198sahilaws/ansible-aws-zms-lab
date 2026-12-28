#!/usr/bin/env bash
#
# collect-debug.sh - Gather Ansible failure diagnostics from the ZMS AWS control node.
#
# Produces a timestamped tarball under /tmp containing cloud-init logs, the
# Ansible/collection state, config, dynamic-inventory + connectivity checks,
# IAM-role (IMDSv2)/DNS/egress probes, SSH-key metadata, the estate logs, and the
# systemd unit status/journals.
#
# Usage:
#   ./collect-debug.sh              # collect what the current user can read
#   sudo ./collect-debug.sh         # also capture root-owned logs/keys/journals
#
# SECURITY: the bundle may contain identifiers (account id, region, secret name,
# host names, IPs) but deliberately avoids secrets - it never prints the SSH
# private key or the consolidated Secrets Manager secret value, only captures the
# IMDSv2 IAM role name + creds-endpoint HTTP status (not the credentials), never
# runs a playbook or `ansible-inventory --list` (which would resolve aws_secret
# lookups), and runs a final redaction pass. Still, review the tarball before
# sharing it externally.

set -o pipefail

# ---------------------------------------------------------------- config -----
REPO_DIR="${CONTROL_REPO_DIR:-/opt/control-repo}"
ENV_FILE="/etc/ansible/estate.env"
LOG_DIR="/var/log/ansible"
KEY_FILE="/etc/ansible/keys/ansible_rsa"
IMDS="http://169.254.169.254"
TS="$(date -u +%Y%m%d-%H%M%SZ)"
HOST="$(hostname -s 2>/dev/null || hostname)"
OUT_DIR="/tmp/ansible-debug-${HOST}-${TS}"
REPORT="${OUT_DIR}/report.txt"
# Private from the start. Run with sudo, this copies root-only logs and
# journals into /tmp; with the default umask (022) the folder and tarball were
# world-readable to every account on the node. The bundle is handed back to
# the invoking user at the end (see the chown below), so scp still works.
umask 077
mkdir -p "$OUT_DIR"

# System Ansible (installed via apt); include /usr/local/bin just in case.
# Disable the shared log so collection stays read-only and avoids the
# not-writeable warning.
export PATH="/usr/local/bin:/usr/bin:${PATH}"
# The syntax checks and connectivity probes below import Python from the repo's
# collections/ tree. Run as root, Python would drop root-owned __pycache__
# directories in there, and a later `ansible-galaxy collection install
# --upgrade` as ubuntu cannot delete them. Same rule as the git note in
# section 12: this script must leave the checkout exactly as it found it.
export PYTHONDONTWRITEBYTECODE=1
export ANSIBLE_LOG_PATH="${OUT_DIR}/ansible-collect.log"

# Collecting a bundle must not change the node it is inspecting.
#
# ansible.cfg sets fact_caching = jsonfile with fact_caching_connection =
# /var/tmp/ansible_facts. The systemd units run as User=ubuntu, but this script
# is normally run with sudo — so every ansible/ansible-inventory/ansible-playbook
# probe below would create that directory as root:root the first time, and from
# then on the ubuntu-owned converge cannot write it:
#   [WARNING]: 'jsonfile' cache, configured path (/var/tmp/ansible_facts) does
#   not have necessary permissions (rwx), disabling plugin
# On ip-10-188-30-54 that warning appeared 9 times in one converge, and it began
# immediately after the first debug bundle was collected. Fact caching was then
# silently off for every run, so the estate re-gathered facts from scratch each
# time. Pin this process to the in-memory cache so it touches nothing on disk.
#
# KEEP THIS. It was nearly deleted on 2026-10-16 as dead weight, on the
# reasoning that ansible.cfg had no `gathering = smart` so the on-disk cache
# was written and never read — protecting a cache that bought nothing. That
# reasoning expired in the same change that found it: `gathering = smart` is
# now set, the cache IS read, and converge.sh's 27 separate ansible-playbook
# processes depend on it. One sudo-run debug bundle without this line would
# hand the cache directory to root and silently take fact caching away from
# every converge after it — the exact regression described above, now with a
# real cost attached.
export ANSIBLE_CACHE_PLUGIN=memory
[ -f "$ENV_FILE" ] && { set -a; . "$ENV_FILE" 2>/dev/null || true; set +a; }
# export, not a plain assignment. runsh() below executes `bash -lc`, and the
# probes that need a region reference it as \${REGION} so it expands in that
# CHILD shell, where a non-exported variable does not exist. The symptom is
# maximally confusing: the header prints "region : eu-west-3" correctly (parent
# shell) while the egress probe on the same page prints "REGION unset" (child).
export REGION="${AWS_REGION:-${AWS_DEFAULT_REGION:-}}"

# --------------------------------------------------------------- helpers -----
section() { printf '\n\n========== %s ==========\n' "$*" >>"$REPORT"; }
run() {   # run <label> <cmd...>
  local label="$1"; shift
  printf '\n$ %s\n' "$label" >>"$REPORT"
  timeout 60 "$@" >>"$REPORT" 2>&1 || printf '[exit %s / not available]\n' "$?" >>"$REPORT"
}
runsh() { # runsh <label> <shell string>
  local label="$1"; shift
  printf '\n$ %s\n' "$label" >>"$REPORT"
  timeout 120 bash -lc "$*" >>"$REPORT" 2>&1 || printf '[exit %s / not available]\n' "$?" >>"$REPORT"
}
copy() {  # copy <src> [destname]
  local src="$1"; local dst="${2:-$(basename "$1")}"
  # Distinguish "does not exist" from "exists but unreadable". The old code
  # printed "not readable (try sudo)" for both, which is actively misleading:
  # on a node where bootstrap.yml has not run yet, /var/log/ansible/ansible.log
  # simply does not exist, and the bundle reported a permissions problem — as
  # root. That cost real time in the 2026-09-14 review.
  if [ ! -e "$src" ]; then
    printf '  does not exist: %s\n' "$src" >>"$REPORT"
  elif [ ! -r "$src" ]; then
    printf '  exists but not readable (try sudo): %s\n' "$src" >>"$REPORT"
  else
    # -L: copy what a symlink points at. /etc/os-release and /etc/resolv.conf
    # are relative links (../usr/lib/os-release, ../run/systemd/resolve/...),
    # so `cp -a` put dangling links in the bundle instead of the files.
    cp -aL "$src" "${OUT_DIR}/${dst}" 2>/dev/null \
      && printf '  collected: %s\n' "$src" >>"$REPORT" \
      || printf '  could not copy: %s\n' "$src" >>"$REPORT"
  fi
}

{
  echo "ZMS AWS control-node Ansible debug bundle"
  echo "generated : $(date -u) (UTC)"
  echo "user      : $(id -un) (uid $(id -u))"
  echo "host      : $(hostname -f 2>/dev/null || hostname)"
  echo "repo_dir  : ${REPO_DIR}"
  echo "region    : ${REGION:-<unset>}"
} >"$REPORT"

# 1) host / OS
section "HOST / OS"
run "uname -a" uname -a
copy /etc/os-release os-release
run "uptime" uptime
runsh "disk usage" "df -h / /var /opt 2>/dev/null"
runsh "memory" "free -h 2>/dev/null"

# 2) cloud-init (first-boot control-node bootstrap)
section "CLOUD-INIT"
run "cloud-init status --long" cloud-init status --long
copy /var/log/cloud-init-output.log cloud-init-output.log
copy /var/log/cloud-init.log cloud-init.log
# Everything the control node's first-boot bootstrap does (apt, the Ansible
# PPA, pip, git clone, Galaxy) logs here, not to cloud-init-output.log: the
# script runs from a retry timer, not from cloud-init itself.
copy /var/log/zms-control-bootstrap.log zms-control-bootstrap.log
run "bootstrap retry timer" systemctl status zms-control-bootstrap.timer --no-pager

# 3) Ansible + Python environment
section "ANSIBLE / PYTHON ENVIRONMENT"
runsh "which ansible*" "command -v ansible ansible-playbook ansible-galaxy ansible-inventory 2>&1"
run "ansible --version" ansible --version
runsh "pip (ansible/boto/winrm pkgs)" "python3 -m pip list 2>/dev/null | grep -Ei 'ansible|boto3|botocore|pywinrm|requests|resolvelib|cryptography' || echo 'pip list not available'"
runsh "installed collections" "ansible-galaxy collection list 2>&1"
# Directly diagnose the two common import root causes: amazon.aws needs boto3/
# botocore; the Windows (WinRM) path needs pywinrm.
printf '\n$ python import check (boto3 / winrm)\n' >>"$REPORT"
timeout 30 python3 - >>"$REPORT" 2>&1 <<'PY' || printf '[python not available]\n' >>"$REPORT"
# Versions and paths matter here: cloud-init pip-installs a pinned boto3 into
# /usr/local beside the apt copy, and amazon.aws warns below 1.35.0.
mods = ['boto3', 'botocore', 'winrm']
for m in mods:
    try:
        mod = __import__(m)
        print('ok  ', m, getattr(mod, '__version__', '?'), getattr(mod, '__file__', ''))
    except Exception as e:
        print('FAIL', m, '->', repr(e))
PY

# 4) configuration
section "CONFIGURATION"
copy "${REPO_DIR}/ansible.cfg" ansible.cfg
copy "${REPO_DIR}/inventory/aws_ec2.yml" aws_ec2.yml
runsh "effective config (changed only)" "cd '${REPO_DIR}' && ansible-config dump --only-changed 2>&1 | head -n 80"
if [ -r "$ENV_FILE" ]; then
  printf '\n--- %s (names only; no secrets by design) ---\n' "$ENV_FILE" >>"$REPORT"
  cat "$ENV_FILE" >>"$REPORT" 2>/dev/null
  cp -a "$ENV_FILE" "${OUT_DIR}/estate.env" 2>/dev/null
else
  printf '\n%s not readable (try sudo)\n' "$ENV_FILE" >>"$REPORT"
fi

# 5) dynamic inventory (structure only - never --list/--vars, they resolve creds)
section "INVENTORY (structure only)"
runsh "ansible-inventory --graph" "cd '${REPO_DIR}' && ansible-inventory --graph 2>&1"

# 6) AWS IAM role via IMDSv2 (role name + HTTP status only, never the credentials)
#
# The probes below were rewritten as if/elif/else on 2026-10-16. They used the
# same `<guard> && <probe> || echo '<guard failed>'` shape already called out
# for the DNS probes in section 8 — which is not an if/else. When the guard
# PASSES and the probe then fails, the `||` branch fires anyway and the bundle
# reports the guard's message. The practical effect was that expired or absent
# credentials were reported as "aws CLI not installed", and a describe-secret
# the role has no permission for was reported as "ANSIBLE_SECRET_NAME unset".
# Both send whoever reads the bundle after entirely the wrong problem.
section "AWS IAM ROLE (IMDSv2)"
runsh "IMDSv2 token (status)" "curl -s -o /dev/null -w 'HTTP %{http_code}\n' -X PUT '${IMDS}/latest/api/token' -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' --max-time 10 || echo 'IMDS unreachable'"
runsh "attached IAM role name" "T=\$(curl -s -X PUT '${IMDS}/latest/api/token' -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' --max-time 10); curl -s -H \"X-aws-ec2-metadata-token: \$T\" --max-time 10 '${IMDS}/latest/meta-data/iam/security-credentials/' 2>&1 || echo 'no instance role / IMDS unreachable'"
runsh "role creds endpoint (status only, NOT the creds)" "T=\$(curl -s -X PUT '${IMDS}/latest/api/token' -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' --max-time 10); R=\$(curl -s -H \"X-aws-ec2-metadata-token: \$T\" --max-time 10 '${IMDS}/latest/meta-data/iam/security-credentials/'); if [ -z \"\$R\" ]; then echo 'no role attached'; else curl -s -o /dev/null -w 'HTTP %{http_code}\n' -H \"X-aws-ec2-metadata-token: \$T\" --max-time 10 \"${IMDS}/latest/meta-data/iam/security-credentials/\$R\" || echo \"role '\$R' attached but creds endpoint unreachable (curl exit \$?)\"; fi"
runsh "sts get-caller-identity (identifiers only)" "if command -v aws >/dev/null 2>&1; then aws sts get-caller-identity ${REGION:+--region $REGION} 2>&1 || echo \"aws CLI present but sts call failed (exit \$?) -- see the error above\"; else echo 'aws CLI not installed'; fi"

# 7) Secrets Manager reachability (describe metadata only - never the value)
section "SECRETS MANAGER (metadata only)"
runsh "ANSIBLE_SECRET_NAME set?" "[ -n \"\${ANSIBLE_SECRET_NAME:-}\" ] && echo \"ANSIBLE_SECRET_NAME=\${ANSIBLE_SECRET_NAME}\" || echo 'ANSIBLE_SECRET_NAME NOT set'"
runsh "describe-secret (no value)" "if ! command -v aws >/dev/null 2>&1; then echo 'aws CLI not installed'; elif [ -z \"\${ANSIBLE_SECRET_NAME:-}\" ]; then echo 'ANSIBLE_SECRET_NAME unset -- estate.env not loaded?'; else aws secretsmanager describe-secret --secret-id \"\$ANSIBLE_SECRET_NAME\" ${REGION:+--region $REGION} 2>&1 | head -n 40; fi"

# 8) DNS + egress
section "DNS / NETWORK EGRESS"
copy /etc/resolv.conf resolv.conf
# These two probes used the shape
#   [ -n "$REGION" ] && <probe> || echo 'REGION unset'
# which is not an if/else. If REGION IS set and the probe merely fails (curl
# timeout, DNS miss), the `||` branch fires too and the bundle claims the region
# is unset. That destroyed the diagnostic value of the line: on the
# ip-10-188-30-54 bundle it was impossible to tell whether the export fix had
# shipped or whether secretsmanager was simply unreachable. Report the child
# shell's view of REGION outright, then probe separately.
runsh "REGION as seen by the probe subshell" "printf 'REGION=[%s]\n' \"\${REGION:-}\"; [ -n \"\${REGION:-}\" ] || echo 'EMPTY -- estate.env not loaded, or REGION not exported by this script'"
runsh "resolve pypi" "getent hosts pypi.org || echo 'getent failed (exit '\$?')'"
runsh "resolve secretsmanager endpoint" "if [ -n \"\${REGION:-}\" ]; then getent hosts \"secretsmanager.\${REGION}.amazonaws.com\" || echo 'no A/AAAA record (getent exit '\$?')'; else echo 'skipped: REGION empty'; fi"
runsh "egress -> pypi (status)" "curl -s -o /dev/null -w 'HTTP %{http_code}\n' --max-time 12 https://pypi.org/simple/ || echo 'no egress'"
runsh "egress -> secretsmanager (status)" "if [ -n \"\${REGION:-}\" ]; then curl -s -o /dev/null -w 'HTTP %{http_code}\n' --max-time 12 \"https://secretsmanager.\${REGION}.amazonaws.com\" || echo 'unreachable (curl exit '\$?')'; else echo 'skipped: REGION empty'; fi"

# 9) SSH key (metadata only, never the contents)
section "SSH KEY (metadata only)"
runsh "key file perms/owner" "ls -l '${KEY_FILE}' 2>&1 || echo 'key file missing (bootstrap.yml not run?)'"
runsh "key fingerprint" "ssh-keygen -lf '${KEY_FILE}' 2>&1 || echo 'cannot read fingerprint'"

# 10) estate logs
section "ANSIBLE LOGS"
copy "${LOG_DIR}/ansible.log" ansible.log
copy "${LOG_DIR}/converge-status.log" converge-status.log
copy "${LOG_DIR}/converge-failures.log" converge-failures.log
# Same guard-shape fix as section 6, with an extra wrinkle: the `|| echo` here
# could never fire at all, because the last command in the pipeline is `tail`,
# which exits 0 on empty input. So a clean log produced a silent, empty
# section, while an unreadable one produced the same silence — the two states
# that matter most were indistinguishable. Separate them explicitly.
runsh "recent failures in ansible.log" "if [ ! -r '${LOG_DIR}/ansible.log' ]; then echo 'ansible.log missing or not readable (try sudo)'; else M=\$(tail -n 600 '${LOG_DIR}/ansible.log' | grep -iE 'fatal|failed=|unreachable|error|traceback' | tail -n 120); if [ -n \"\$M\" ]; then printf '%s\n' \"\$M\"; else echo 'log readable, no matching lines in the last 600 -- clean'; fi; fi"

# 11) systemd units + journals
section "SYSTEMD (timers + services)"
run "list-timers" systemctl list-timers "ansible-*" --all --no-pager
for u in ansible-bootstrap ansible-estate; do
  run "status ${u}.service" systemctl status "${u}.service" --no-pager -l
  runsh "journal ${u} (last 200)" "journalctl -u ${u}.service -n 200 --no-pager 2>&1 || echo 'no journal access (try sudo)'"
done

# 12) control repo state + syntax check
section "CONTROL REPO"
# --no-optional-locks: a plain `git status` refreshes and REWRITES .git/index
# whenever file stat data has changed. Run as root under the umask 077 above,
# that left .git/index owned by root with mode 0600, and from then on every git
# command the ubuntu service user ran failed with
#   fatal: .git/index: index file open failed: Permission denied
# so ansible-bootstrap.service failed every tick and the node stopped pulling
# the repo (webapp control node, 24-28 Dec 2026). This flag makes status
# read-only. Collecting a bundle must never change the thing it is reporting on.
runsh "git log/status" "cd '${REPO_DIR}' && git -c safe.directory='${REPO_DIR}' log --oneline -n 5 2>&1; echo '---'; git --no-optional-locks -c safe.directory='${REPO_DIR}' status -s 2>&1"
runsh "site.yml --syntax-check" "cd '${REPO_DIR}' && ansible-playbook site.yml --syntax-check 2>&1 | tail -n 40"
runsh "orchestrate.yml --syntax-check" "cd '${REPO_DIR}' && ansible-playbook orchestrate.yml --syntax-check 2>&1 | tail -n 40"

# 13) live reachability (default verbosity; credentials are NOT printed)
section "CONNECTIVITY PROBE (best-effort)"
# No -o: ansible-core 2.21 deprecates it (and the oneline callback) for removal
# in 2.23. The default output is a few lines per host, hence tail -n 200.
runsh "ping Linux (SSH)" "cd '${REPO_DIR}' && timeout 90 ansible os_linux -m ansible.builtin.ping 2>&1 | tail -n 200 || echo 'skipped/failed'"
runsh "ping Windows (WinRM)" "cd '${REPO_DIR}' && timeout 120 ansible os_windows -m ansible.windows.win_ping 2>&1 | tail -n 200 || echo 'skipped/failed'"

# ----------------------------------------------- redact + package (safety) ---
# Defense in depth: scrub anything that looks like a token/secret value.
find "$OUT_DIR" -type f -print0 2>/dev/null | xargs -0 -r sed -i -E \
  -e 's/(access_token"?[[:space:]]*[:=][[:space:]]*"?)[A-Za-z0-9._-]+/\1<REDACTED>/g' \
  -e 's/(Bearer )[A-Za-z0-9._+/=-]+/\1<REDACTED>/g' \
  -e 's/([Pp]assword"?[[:space:]]*[:=][[:space:]]*"?)[^",[:space:]]+/\1<REDACTED>/g' \
  -e 's/("?SecretAccessKey"?[[:space:]]*[:=][[:space:]]*"?)[A-Za-z0-9/+=]+/\1<REDACTED>/g' \
  -e 's/("?SessionToken"?[[:space:]]*[:=][[:space:]]*"?)[A-Za-z0-9/+=._-]+/\1<REDACTED>/g' \
  -e 's/(aws_secret_access_key[[:space:]]*=[[:space:]]*)[A-Za-z0-9/+=]+/\1<REDACTED>/g' \
  2>/dev/null || true

TARBALL="/tmp/ansible-debug-${HOST}-${TS}.tar"
tar -cf "$TARBALL" -C "$(dirname "$OUT_DIR")" "$(basename "$OUT_DIR")" 2>/dev/null
# Under sudo, hand the private (0700/0600) bundle to the user who asked for it,
# so they can copy it off without sudo. Nobody else can read it.
if [ "$(id -u)" -eq 0 ] && [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != root ]; then
  chown -R "${SUDO_USER}:" "$OUT_DIR" "$TARBALL" 2>/dev/null || true
fi

echo
echo "Ansible debug bundle written:"
echo "  folder : $OUT_DIR"
echo "  tarball: $TARBALL"
echo
echo "Copy it off the node, e.g. from your workstation:"
echo "  scp -i <key>.pem -o ProxyJump=ubuntu@<bastion-ip> ubuntu@$(hostname -s):$TARBALL ."
echo "  # or via SSM:  aws ssm start-session --target <control-instance-id>"
echo
echo "Review before sharing (contains account id / region / secret-name identifiers)."
echo "Re-run with sudo to include root-owned logs, keys, and journals."
