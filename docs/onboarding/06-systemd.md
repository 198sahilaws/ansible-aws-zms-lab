# 6. systemd units and the environment file

The control node's cloud-init copies `systemd/*.service` and `*.timer` into `/etc/systemd/system/`
and enables the two timers. A **timer** unit starts the **service** unit of the same name on a
schedule. Both services are `Type=oneshot`: systemd starts the command, waits for it to exit, and
records the result.

> **Rule:** the schedule in these files is only the default. Terraform's `reconverge_minutes`
> (15–1440, default 60) is applied as drop-in files that override the intervals. The repo's unit
> files themselves are never edited on the node.

---

## 6.1 `systemd/ansible-bootstrap.service`

### Block: unit ordering

*`systemd/ansible-bootstrap.service` — lines 1–4*

```ini
[Unit]
Description=Ansible control-node self-converge (reconverge.sh -> bootstrap.yml)
Wants=network-online.target
After=network-online.target
```


**What.** Wait for the network to be up before starting. `Wants=` pulls in
`network-online.target`; `After=` orders this unit after it.

### Block: service definition

*`systemd/ansible-bootstrap.service` — lines 6–21*

```ini
[Service]
Type=oneshot
User=ubuntu
WorkingDirectory=/opt/control-repo
# Leading '-' makes the file OPTIONAL. Without it the unit fails to start with
# a bare "Failed to load environment files" if /etc/ansible/estate.env is
# missing — which is exactly the state on a node whose cloud-init was
# interrupted, i.e. the node that most needs its bootstrap to run and write
# that file. The script tolerates unset vars; a hard dependency on the file is
# a deadlock, not a safety check.
EnvironmentFile=-/etc/ansible/estate.env
# Invoke via /bin/bash so a lost execute bit (e.g. after a fresh git clone on a
# filesystem that dropped the mode) can't cause a systemd 203/EXEC failure.
ExecStart=/bin/bash /opt/control-repo/scripts/reconverge.sh
# Record result to /var/log/ansible and alert on failure.
ExecStopPost=/bin/bash /opt/control-repo/scripts/notify-result.sh bootstrap
```


**What.** Runs `reconverge.sh` once as `ubuntu`, in the repo directory, with the variables from
`estate.env`, then runs `notify-result.sh bootstrap` whatever the outcome.

**Why the `-` on `EnvironmentFile`.** It makes the file optional. A node whose cloud-init was
interrupted has no `estate.env`, and without the `-` the unit would refuse to start at all, so the
one process that might recover the node could never run.

**Why `/bin/bash <script>`.** If the execute bit is lost, a direct `ExecStart=<script>` fails with
systemd's `203/EXEC`. Calling the interpreter explicitly does not need the bit.

**Context.** systemd reads `EnvironmentFile=` as root before switching to `User=ubuntu`, which is
how `ubuntu`'s processes get variables from a file `ubuntu` cannot read.

**Gotcha.** No `TimeoutStartSec`, and for `Type=oneshot` systemd disables the start timeout by
default, so this unit can run indefinitely. A hung `git fetch` would hold the lock until it
finishes. *Whether any hang has been seen in practice is not recorded.*

## 6.2 `systemd/ansible-bootstrap.timer`

*`systemd/ansible-bootstrap.timer` — whole file, 16 lines*

```ini
[Unit]
Description=Periodically re-apply the control node's own configuration

[Timer]
# Monotonic schedule: 2 minutes after boot, then every 30 minutes of uptime.
#
# No Persistent=true. It was set here until 2026-10-16 and did nothing:
# systemd only honours Persistent= for calendar timers (OnCalendar=), where
# it means "if the machine was off when this was due, run it at next boot".
# A monotonic timer has no missed wall-clock occurrence to catch up on — the
# clock restarts at boot, and OnBootSec= already covers the start-up case.
OnBootSec=2min
OnUnitActiveSec=30min

[Install]
WantedBy=timers.target
```


**What.** 2 minutes after boot, then 30 minutes after the service was last activated.
`WantedBy=timers.target` means "enable" attaches it to the normal timer set.

**Why no `Persistent=true`.** It only applies to calendar timers (`OnCalendar=`). These are
monotonic timers measured from boot or from the last run, so there is no missed wall-clock time to
catch up on. It was removed in `b2553b9`.

**Context.** Overridden on the node by
`/etc/systemd/system/ansible-bootstrap.timer.d/10-terraform-cadence.conf`: `OnBootSec=2min` and
`OnUnitActiveSec` = half of `reconverge_minutes`, minimum 5.

**Gotcha.** In a drop-in, an empty `OnUnitActiveSec=` line resets **every** trigger of the timer,
not just that one. That is why the Terraform drop-ins repeat `OnBootSec` as well. A drop-in that
reset the list and set only the interval would leave a timer that never fires after a reboot,
because "N minutes after the last run" never starts counting if the service never runs.

## 6.3 `systemd/ansible-estate.service`

### Block: description and the ordering comment

*`systemd/ansible-estate.service` — lines 1–24*

```ini
[Unit]
Description=Ansible estate converge (site.yml)
Wants=network-online.target
After=network-online.target

# ORDERING AGAINST THE SELF-CONVERGE — read this before "fixing" it.
#
# This unit used to carry `After=ansible-bootstrap.service` on the line above,
# which read as "never converge the estate until the control node has converged
# itself". It did not do that. `After=` only orders units INSIDE A SINGLE
# TRANSACTION, and these two are started by two independent timers that fire at
# different times, so each is its own transaction and the directive was inert.
# It has been removed rather than left to mislead.
#
# The ordering is real, but it comes from the timers:
#   ansible-bootstrap.timer  OnBootSec=2min   OnUnitActiveSec=30min
#   ansible-estate.timer     OnBootSec=10min  OnUnitActiveSec=60min
# an 8-minute head start at boot, and a bootstrap cadence twice this one's.
#
# Making it enforced instead of merely likely would mean `Requires=` plus
# `RemainAfterExit=yes` on the bootstrap unit — which also changes when the
# self-converge re-runs. Not worth it here: converge.sh is idempotent and a run
# that starts against a half-configured control node fails loudly and is
# retried an hour later.
```


**What.** Network ordering, plus a long comment explaining why there is **no** ordering against
the bootstrap unit.

**Why.** `After=` only orders units started in the same systemd transaction. These two are started
by independent timers at different times, so an `After=ansible-bootstrap.service` line did
nothing. It was removed so it would stop looking like a guarantee. The real ordering comes from the
timers: an 8-minute head start at boot, and the bootstrap running twice as often. `converge.sh`'s
wait for the SSH key covers the one dependency that matters on first boot.

**Gotcha.** ⚠ **Flag (stale description):** `Description=…(site.yml)`. The service runs
`converge.sh`, of which `site.yml` is one step. `systemctl status` shows this text.

### Block: service settings

*`systemd/ansible-estate.service` — lines 26–34*

```ini
[Service]
Type=oneshot
User=ubuntu
WorkingDirectory=/opt/control-repo
# Leading '-' makes the file OPTIONAL. Without it the unit refuses to start at
# all if /etc/ansible/estate.env is missing, which is the state on any node
# whose cloud-init was interrupted — so the converge that would surface the
# problem never runs. converge.sh handles unset vars.
EnvironmentFile=-/etc/ansible/estate.env
```


**What.** Same pattern as the bootstrap unit: oneshot, `ubuntu`, repo directory, optional
environment file.

### Block: blast radius, command, timeout and hook

*`systemd/ansible-estate.service` — lines 35–49*

```ini
# Full estate convergence via the runner, which executes each playbook as its own
# ansible-playbook process so ONE failing role cannot abort the whole chain
# (import_playbook shares a single process and stops at "NO MORE HOSTS LEFT").
# The runner still exits non-zero if anything failed, so this unit reports failure.
# Blast-radius controls: site.yml's Linux play turns these into batches through
# vars/rolling.yml so that one failed host is always tolerated (see the comment
# in scripts/converge.sh). These must stay in step with the defaults there.
Environment=ROLLING_BATCH=50%
Environment=MAX_FAIL_PCT=20
ExecStart=/bin/bash /opt/control-repo/scripts/converge.sh
# DC promotion + reboots can take a while; allow up to an hour before systemd
# kills the run.
TimeoutStartSec=3600
# Record result to /var/log/ansible and alert on failure.
ExecStopPost=/bin/bash /opt/control-repo/scripts/notify-result.sh estate
```


**What.** Sets `ROLLING_BATCH=50%` and `MAX_FAIL_PCT=20` for `converge.sh`, runs it, allows it up
to 3600 s to finish before systemd kills it, and records the result.

> **Rule:** these two `Environment=` values must equal the defaults at the top of `converge.sh`.

**Gotchas.**
- `TimeoutStartSec=3600` is a hang guard, not a schedule: systemd never starts a second converge
  while one is running, so the timeout does not need to follow `reconverge_minutes` to prevent
  overlap. What matters is whether one hour is enough for the slowest legitimate run. That is the
  first converge of a new AD estate: up to 15 min waiting for the key, then the forest build and
  the ADC, domain-join and RODC promotions, each of which can wait up to 600 s for a reboot. If
  the hour runs out, systemd kills the whole run (the `flock` holder included, so the lock is
  released), `notify-result.sh` logs `result=timeout`, and the next tick resumes from where the
  idempotent playbooks left off. Open question: raise it, or leave it (see
  [90-findings.md](90-findings.md), F3).
- When the timer fires while a converge is still running, systemd does not start a second copy; the
  unit is already active. The next run starts at the following trigger.

## 6.4 `systemd/ansible-estate.timer`

*`systemd/ansible-estate.timer` — whole file, 15 lines*

```ini
[Unit]
Description=Periodically converge the managed estate

[Timer]
# Monotonic schedule: 10 minutes after boot, then hourly. The 10-minute delay
# is deliberate — it lets ansible-bootstrap.timer (2min) finish preparing the
# control node before the estate converge starts.
#
# No Persistent=true. See the explanation in ansible-bootstrap.timer: it only
# applies to OnCalendar= timers, and both of ours are monotonic.
OnBootSec=10min
OnUnitActiveSec=60min

[Install]
WantedBy=timers.target
```


**What.** 10 minutes after boot, then 60 minutes after the last activation. Overridden on the node by
`ansible-estate.timer.d/10-terraform-cadence.conf` (`OnBootSec=10min`, `OnUnitActiveSec` =
`reconverge_minutes`).

**Why 10 minutes.** To give the bootstrap (at 2 minutes) time to refresh the repo and write the key.

## 6.5 `systemd/estate.env.example`

*`systemd/estate.env.example` — whole file, 29 lines*

```bash
# Copy to /etc/ansible/estate.env and fill in. Loaded by the systemd units so
# the timers have the same environment your shell would. Keep this file root-only
# (chmod 600) — it names the secret but holds no secret material itself.
AWS_REGION=eu-west-3
ANSIBLE_SECRET_NAME=ss-zms/ansible-credentials-l3qw1

# DO NOT DROP THIS LINE. It is the estate's Environment tag, and
# inventory/aws_ec2.yml filters on it:
#   tag:Environment: "{{ lookup('env','ANSIBLE_ESTATE') | default('*', true) }}"
# The fallback is a WILDCARD, not an error — leave ANSIBLE_ESTATE unset and the
# inventory quietly widens to every ManagedBy=Terraform instance in the
# account and region, including OTHER deployments' hosts, and the next converge
# reconfigures them. This file previously omitted the key while the README told
# you to install it verbatim.
# Must equal `environment` in the deployment's terraform.tfvars.
ANSIBLE_ESTATE=zms-dev

# ARN of the same consolidated secret named above. The lookups in the playbooks
# use the NAME; the ARN is here because IAM-scoped tooling and the health
# runbook's checks expect it. Keep the two in step.
ANSIBLE_SECRET_ARN=arn:aws:secretsmanager:eu-west-3:123456789012:secret:ss-zms/ansible-credentials-l3qw1-AbCdEf

CONTROL_REPO_DIR=/opt/control-repo
# If ansible was installed for a user (pip --user), make its bin dir findable:
# PATH=/usr/local/bin:/usr/bin:/bin:/home/ubuntu/.local/bin
# Optional: SNS topic ARN for failure alerts (scripts/notify-result.sh publishes
# here when a converge fails). Leave unset to only write the local failures log.
# ANSIBLE_ALERT_SNS_TOPIC_ARN=arn:aws:sns:us-east-1:123456789012:ansible-alerts
# ANSIBLE_LOG_DIR=/var/log/ansible
```


**What.** An example of the file Terraform's cloud-init writes to `/etc/ansible/estate.env`. Plain
`KEY=value` lines, readable both by systemd's `EnvironmentFile=` and by Bash's `.`.

| Variable | Used by | If missing |
|---|---|---|
| `AWS_REGION` | inventory, secret lookups, `notify-result.sh` | falls back to `eu-west-3` |
| `ANSIBLE_SECRET_NAME` | every secret lookup, `bootstrap.yml`, `site.yml` pre-flight | bootstrap and pre-flight fail |
| `ANSIBLE_ESTATE` | inventory `tag:Environment` filter | inventory widens to every estate in the region |
| `ANSIBLE_SECRET_ARN` | the health runbook's checks and IAM-scoped tools, per the comment | no playbook, role or script in the repo reads it; only the docs mention it |
| `CONTROL_REPO_DIR` | the scripts | defaults to `/opt/control-repo` |
| `ANSIBLE_ALERT_SNS_TOPIC_ARN` | `notify-result.sh` | no SNS alert (the default) |

> **Rule:** `ANSIBLE_ESTATE` must equal the deployment's `Environment` tag. On a Terraform-built
> node both come from the same Terraform value, so they cannot drift; on a hand-built node you
> must keep them equal yourself.

**Gotchas.**
- On a Terraform-built node you never create this file by hand. Cloud-init writes it, and
  any change to its inputs (region, secret, repo URL, branch, cadence) **rebuilds the control node**
  because its `user_data_replace_on_change` is on.
- ⚠ **Flag (inconsistent):** the example says `chmod 600`; cloud-init writes it `0640 root:root`,
  and the scripts' comments say `0640`. Either works for systemd (it reads as root).
- The example values (`eu-west-3`, `zms-dev`, `ss-zms/...`) are illustrative and do not match the
  current Terraform examples' environment names (`adds`, `webapp`, `webappad`, `ringfence`).
