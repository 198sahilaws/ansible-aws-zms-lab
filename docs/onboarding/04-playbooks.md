# 4. The entry playbooks

Five top-level playbooks and one role make up the run engine's Ansible side:

| File | Runs against | Run by |
|---|---|---|
| `orchestrate.yml` | everything, by importing 24 playbooks | humans only (see §4.1) |
| `playbooks/rhel8-python-bootstrap.yml` | RHEL 8 and SLES 15 hosts | first entry of every converge |
| `site.yml` + `vars/rolling.yml` + `roles/baseline` | every managed host | second entry of every converge |
| `bootstrap.yml` | the control node itself | `reconverge.sh` (bootstrap timer) |
| `local.yml` | the control node itself | an accidental `ansible-pull` |

---

## 4.1 `orchestrate.yml`

### Block: header and design rules

*`orchestrate.yml` — lines 1–30*

```yaml
---
# Full estate convergence, in dependency order. This is what the ansible-estate
# systemd timer runs (not site.yml, which is baseline only).
#
#   ansible-playbook orchestrate.yml
#   ansible-playbook orchestrate.yml -e rolling_batch=25% -e max_fail_pct=20
#
# DESIGN RULES (keep these when adding playbooks):
#
#  1. CONVERGENCE ONLY. Every playbook here must be fast, idempotent, and safe to
#     run unattended every hour. Full OS upgrades and reboots are NOT convergence
#     — playbooks/ubuntu-setup.yml and playbooks/amazonlinux-setup.yml do
#     `apt upgrade dist` / `dnf "*" latest` plus a conditional reboot, so they are
#     deliberately EXCLUDED and run manually in a maintenance window:
#         ansible-playbook playbooks/ubuntu-setup.yml
#         ansible-playbook playbooks/amazonlinux-setup.yml
#     (Previously they ran here, ahead of the service playbooks; they are slow and
#     reboot hosts, so a failure or timeout meant web/db never got installed.)
#
#  2. LINUX BEFORE WINDOWS. The Linux chain is independent of AD, so a Windows or
#     WinRM problem must not prevent Linux services from converging.
#
#  3. EVERY PLAY TARGETS A ROLE ∩ OS/DISTRO INTERSECTION. Role groups (role_web,
#     role_db, role_fileshare, role_client) span BOTH operating systems, so a bare
#     role group would send Apache to Windows or IIS to Linux. Each playbook
#     defaults to e.g. 'role_web:&distro_ubuntu' / 'role_web:&os_windows'.
#
#  4. Playbooks whose target group is empty are harmless no-ops
#     ("skipping: no hosts matched").

```


**What.** A comment block, then a list of `import_playbook` entries. `import_playbook` is
*static*: Ansible reads every imported file when the run starts and executes them in one
process, in order.

**Why.** It is the canonical, human-readable statement of the converge order and its four rules
(R4, R6, R1, plus "an empty target group is a harmless no-op").

**Gotchas.**
- ⚠ **Flag (stale comment):** lines 2–3 say this is what the `ansible-estate` timer runs. It is
  not. The timer runs `scripts/converge.sh`, which runs the same list as separate processes (§5).
  This file is now a **reference copy plus a manual "run everything in one process"** entry point.
- Because it is one process, a play whose hosts *all* fail ends the whole run with
  `NO MORE HOSTS LEFT`. That is the exact problem `converge.sh` was written to avoid.
- Rule R5: this list and `converge.sh`'s arrays must be kept identical by hand. At `9dd0b5b` they
  are (24 entries, same order).

### Block: step 0 — interpreter bootstrap

*`orchestrate.yml` — lines 31–37*

```yaml
# --- 0. Interpreter bootstrap (must precede everything) ----------------------
# RHEL 8 ships Python 3.6, which ansible-core 2.21 cannot use on a managed node.
# This uses `raw` to install python3.11 before any Python-dependent task — even
# fact gathering — is attempted. No-op on a converged host and on estates with
# no RHEL 8 ("skipping: no hosts matched").
- name: Install a supported Python on RHEL 8 and SLES 15 hosts
  import_playbook: playbooks/rhel8-python-bootstrap.yml
```


**What.** Imports the Python 3.11 installer first (§4.2).

**Why.** Every later play gathers facts, which needs a supported Python on the target.

### Block: step 1 — baseline

*`orchestrate.yml` — lines 39–41*

```yaml
# --- 1. Baseline on every reachable host ------------------------------------
- name: Baseline every reachable host
  import_playbook: site.yml
```


**What.** Imports `site.yml` (§4.3): pre-flight checks plus the baseline role on every host.

### Block: step 2 — Linux role services

*`orchestrate.yml` — lines 43–63*

```yaml
# --- 2. Linux role services (independent of Windows/AD) ----------------------
- name: Apache on Ubuntu web hosts              # role_web  & distro_ubuntu
  import_playbook: playbooks/ubuntu-apache2.yml
- name: Apache httpd on Amazon Linux web hosts  # role_web  & distro_amazon
  import_playbook: playbooks/amazonlinux-httpd.yml
- name: Apache on SLES web hosts                # role_web  & distro_sles
  import_playbook: playbooks/sles-apache2.yml
- name: Apache httpd on RHEL web hosts          # role_web  & distro_rhel
  import_playbook: playbooks/rhel-httpd.yml
- name: MySQL on Ubuntu db hosts                # role_db   & distro_ubuntu
  import_playbook: playbooks/ubuntu-mysql.yml
- name: MariaDB on Amazon Linux db hosts        # role_db   & distro_amazon
  import_playbook: playbooks/amazonlinux-mysql.yml
- name: MariaDB on SLES db hosts                # role_db   & distro_sles
  import_playbook: playbooks/sles-mariadb.yml
- name: MariaDB on RHEL db hosts                # role_db   & distro_rhel
  import_playbook: playbooks/rhel-mariadb.yml
- name: Linux file share hosts                  # role_fileshare & os_linux
  import_playbook: playbooks/linux-fileshare.yml
- name: Linux client hosts                      # role_client    & os_linux
  import_playbook: playbooks/linux-client.yml
```


**What.** One playbook per (service × distro): Apache and a database server for each of four
distros, then the Linux file share and client. The trailing comments name each playbook's default
target intersection.

**Why one file per distro.** Package names, service names and config paths differ (apache2 vs
httpd, MySQL on Ubuntu vs MariaDB elsewhere). Rule R1: each targets `role_<x>:&distro_<y>`.

**Gotcha.** Most estates have no host in most of these groups. A playbook with an empty target
prints "skipping: no hosts matched" and succeeds.

### Block: step 2b — Service Desk

*`orchestrate.yml` — lines 65–82*

```yaml
# --- 2b. Service desk (Flask + MySQL/MariaDB, examples/web-app, web-app-adds) -
# db -> middleware -> web -> client, on any Linux distro (role_<tier> & os_linux).
# Every play ends early on an estate with no role_middleware host.
#
# NOT playbooks/servicedesk-app.yml — it is a compatibility alias that imports
# the two plays below, and importing it here as well would run them twice.
#
# These four must stay in step with the LINUX_PLAYS array in
# scripts/converge.sh, which is what the ansible-estate timer actually runs.
# Adding a play here alone means it never runs on a schedule.
- name: Service desk database tier              # role_db         & os_linux
  import_playbook: playbooks/servicedesk-db.yml
- name: Service desk middleware tier            # role_middleware & os_linux
  import_playbook: playbooks/servicedesk-middleware.yml
- name: Service desk web tier                   # role_web        & os_linux
  import_playbook: playbooks/servicedesk-web.yml
- name: Service desk traffic client             # role_client     & os_linux
  import_playbook: playbooks/servicedesk-client.yml
```


**What.** The three-tier demo application (db → middleware → web) and its traffic client, on any
Linux distro.

> **Rule:** the order db → middleware → web → client is fixed. The db play creates the schema and
> the grant; middleware creates tables and holds the credentials; web renders pages from
> middleware on :8091; the client sends traffic at web on :8090.

**Gotcha.** Do not add `playbooks/servicedesk-app.yml` here. It is a compatibility alias that
imports the middleware and web plays, so listing it as well would deploy both tiers twice.

### Block: step 3 — Windows AD chain

*`orchestrate.yml` — lines 84–100*

```yaml
# --- 3. Windows AD chain (forest -> members -> RODC -> services) -------------
- name: AD forest root domain controller        # role_dc
  import_playbook: playbooks/windows-adds.yml
- name: Additional writable domain controller   # role_adc
  import_playbook: playbooks/windows-adc.yml
- name: Join Windows members to the domain      # os_windows (skips DC/ADC/RODC)
  import_playbook: playbooks/windows-domain-join.yml
- name: Read-only domain controller             # role_rodc
  import_playbook: playbooks/windows-rodc.yml
- name: IIS on Windows web hosts                # role_web       & os_windows
  import_playbook: playbooks/windows-iis.yml
- name: SMB share on Windows file share hosts   # role_fileshare & os_windows
  import_playbook: playbooks/windows-share.yml
- name: Python on Windows hosts                 # os_windows
  import_playbook: playbooks/windows-python.yml
- name: Windows client hosts                    # role_client    & os_windows
  import_playbook: playbooks/windows-client.yml
```


**What.** Build the forest, add a second writable DC, join members, add the read-only DC, then the
Windows services and clients.

**Why this order.** An additional DC promotes into the forest that the first play creates. An RODC
replicates from a writable DC. Members need a domain to join. Services and clients come after the
domain exists. Pass 3 covers these playbooks.

---

## 4.2 `playbooks/rhel8-python-bootstrap.yml`

### Block: header

*`playbooks/rhel8-python-bootstrap.yml` — lines 1–25*

```yaml
---
# Ensure RHEL 8 and SLES 15 hosts have an ansible-supported Python interpreter.
# (The file name predates the SLES 15 play at the bottom; it is kept because
# orchestrate.yml and scripts/converge.sh run it by this name, first.)
#
# MUST RUN BEFORE ANY OTHER PLAYBOOK TOUCHES A RHEL 8 HOST — it is first in
# orchestrate.yml and converge.sh for that reason.
#
# THE PROBLEM
# RHEL 8's system Python is 3.6. ansible-core 2.17+ dropped Python 3.6 support on
# managed nodes, and the control node runs 2.21. Without a newer interpreter,
# every task against a RHEL 8 host fails immediately — including `setup` (fact
# gathering), so even the usual "skip on wrong OS" guards never get to run.
#
# WHY `raw`
# Every other Ansible module ships Python code to the target and executes it.
# `raw` does not — it pipes a shell command over the connection. It is therefore
# the only way to install Python on a host that has no usable Python yet. This is
# the standard bootstrap pattern, not a workaround.
#
# gather_facts MUST be false here for the same reason: gathering facts requires
# the very interpreter this playbook installs.
#
#   ansible-playbook playbooks/rhel8-python-bootstrap.yml
#   ansible-playbook playbooks/rhel8-python-bootstrap.yml --limit 10.188.10.60
```


**What.** Explains why this runs first and why it uses `raw`.

**Why.** `raw` sends a shell command over the connection without shipping Python code, so it is the
only module that works on a host with no usable Python. This is the standard Ansible bootstrap
pattern, as the comment says, not a workaround.

**Gotcha.** The file name says "rhel8" but it also handles SLES 15. It keeps the old name because
both run lists refer to it.

### Block: RHEL 8 play — header

*`playbooks/rhel8-python-bootstrap.yml` — lines 27–35*

```yaml
- name: Bootstrap a supported Python interpreter on RHEL 8
  hosts: "{{ target | default('osver_8') }}"
  gather_facts: false
  become: true
  ignore_unreachable: true
  vars:
    # Must match ansible_python_interpreter in inventory/group_vars/osver_8.yml.
    rhel8_python_package: python3.11
    rhel8_python_path: /usr/bin/python3.11
```


**What.** Targets `osver_8` unless `-e target=...` is given. `gather_facts: false` (facts need the
interpreter being installed). `ignore_unreachable: true` so a down host is logged and skipped.

**Gotchas.**
- This play deviates from rule R1: it targets an OS-version group, not Role ∩ Distro. That is
  correct here (it is per-OS, not per-role) and safe because only RHEL sets `OSVersion=8`.
- `rhel8_python_path` must equal `ansible_python_interpreter` in `osver_8.yml`. Nothing checks it.

### Block: RHEL 8 play — tasks

*`playbooks/rhel8-python-bootstrap.yml` — lines 36–53*

```yaml
  tasks:
    - name: Install a supported Python if the interpreter is missing
      # Idempotent by construction: the install only runs when the binary is
      # absent, so a converged host does a single cheap `command -v`.
      ansible.builtin.raw: >-
        command -v {{ rhel8_python_path }} >/dev/null 2>&1
        || dnf install -y {{ rhel8_python_package }}
      register: rhel8_py
      changed_when: "'Installed:' in (rhel8_py.stdout | default(''))"

    - name: Confirm the interpreter is now present
      ansible.builtin.raw: "{{ rhel8_python_path }} --version"
      register: rhel8_py_check
      changed_when: false

    - name: Report the interpreter in use
      ansible.builtin.debug:
        msg: "{{ inventory_hostname }}: {{ rhel8_py_check.stdout | default('') | trim }}"
```


**What.** Task 1 runs `command -v /usr/bin/python3.11 || dnf install -y python3.11`: install only if
missing, so a converged host costs one cheap check. It reports `changed` only if dnf's output
contains `Installed:`. Task 2 runs the interpreter to prove it works; if it does not, the task
fails. Task 3 prints the version.

**Gotcha.** `raw` runs under `become: true` from the play. On a host where `sudo` needs a TTY this
would hang. Cloud images do not need one.

### Block: SLES 15 play

*`playbooks/rhel8-python-bootstrap.yml` — lines 55–71*

```yaml
# SLES 15 has the same problem as RHEL 8: its system Python is 3.6, and
# ansible-core 2.20+ needs 3.9 or newer on the managed node. SLES 16 ships
# 3.13 and needs nothing, hence osver_15 rather than distro_sles. Same play as
# the Azure lab (zms-azure-ansible-lab).
#
# python311 is in SUSE's Python 3 Module. On a PAYG image that module may not
# be activated yet, so a failed install activates it with SUSEConnect (free with
# the SLES subscription the image already carries) and retries.
# Must match ansible_python_interpreter in inventory/group_vars/osver_15.yml.
- name: Bootstrap a supported Python interpreter on SLES 15
  hosts: "{{ target | default('osver_15:&distro_sles') }}"
  gather_facts: false
  become: true
  ignore_unreachable: true
  vars:
    sles15_python_package: python311
    sles15_python_path: /usr/bin/python3.11
```


*`playbooks/rhel8-python-bootstrap.yml` — lines 72–89*

```yaml
  tasks:
    - name: Install a supported Python if the interpreter is missing
      ansible.builtin.raw: >-
        command -v {{ sles15_python_path }} >/dev/null 2>&1
        || zypper --non-interactive install {{ sles15_python_package }}
        || { SUSEConnect -p "sle-module-python3/$(. /etc/os-release && echo "$VERSION_ID")/$(uname -m)"
             && zypper --non-interactive install {{ sles15_python_package }}; }
      register: sles15_py
      changed_when: "'Installing:' in (sles15_py.stdout | default(''))"

    - name: Confirm the interpreter is now present
      ansible.builtin.raw: "{{ sles15_python_path }} --version"
      register: sles15_py_check
      changed_when: false

    - name: Report the interpreter in use
      ansible.builtin.debug:
        msg: "{{ inventory_hostname }}: {{ sles15_py_check.stdout | default('') | trim }}"
```


**What.** Same shape for `osver_15:&distro_sles`, with `zypper`. If the first install fails, it
activates SUSE's Python 3 module with `SUSEConnect` (part of the SLES subscription a PAYG image
already carries) and retries.

**Why.** On a pay-as-you-go image the Python 3 module may not be active yet, so `python311` is not
installable until it is.

---

## 4.3 `site.yml`

### Block: header

*`site.yml` — lines 1–10*

```yaml
---
# Push playbook for the estate. Two OS-scoped plays selected by the dynamic
# groups built from the OS tag. Run with:
#   ansible-playbook site.yml --check --diff      # dry run (report drift)
#   ansible-playbook site.yml                     # full converge
#   ansible-playbook site.yml --limit 'os_linux:&env_prod'
#   ansible-playbook site.yml --tags packages --limit os_windows
#
# Blast-radius control (override at run time):
#   ansible-playbook site.yml -e rolling_batch=25% -e max_fail_pct=10
```


**What.** Usage examples. `--check --diff` reports drift without changing anything.

**Gotcha.** The `env_prod` example in line 6 is illustrative. Estates are named `adds`, `webapp`
and so on, and every host of an estate is in its one `env_*` group.

### Block: pre-flight — configuration present

*`site.yml` — lines 12–27*

```yaml
- name: Pre-flight checks (control node)
  hosts: localhost
  connection: local
  gather_facts: false
  tags: [always]
  tasks:
    - name: Assert region and the consolidated secret name are configured
      ansible.builtin.assert:
        that:
          - aws_region | length > 0
          - ansible_secret_name | length > 0
        fail_msg: >-
          AWS_REGION and ANSIBLE_SECRET_NAME must be present in the environment
          (injected by the control node's cloud-init). Got aws_region=
          '{{ aws_region }}', ansible_secret_name set={{ (ansible_secret_name | length > 0) }}.
        success_msg: Pre-flight OK — region and consolidated secret configured.
```


**What.** A play on the control node itself (`localhost`, no SSH) that fails the run unless
`aws_region` and `ansible_secret_name` are non-empty. `tags: [always]` makes it run even when the
operator passes `--tags packages`.

**Why.** Without the secret name every Windows connection and the key write fail with confusing
lookup errors. Failing first with a plain message saves the debugging.

**Context.** `localhost` is not in the dynamic inventory; Ansible creates it implicitly. It still
receives `group_vars/all.yml` (verified during the December review).

**Gotcha.** `aws_region` has a fallback (`eu-west-3`), so the first assertion can only fail if
someone overrides it with an empty string. In practice only the secret-name check bites.

### Block: pre-flight — inventory not empty

*`site.yml` — lines 29–40*

```yaml
    - name: Assert the dynamic inventory discovered managed hosts
      ansible.builtin.assert:
        that:
          - (groups['os_linux'] | default([]) | length) + (groups['os_windows'] | default([]) | length) > 0
        fail_msg: >-
          No managed hosts discovered by the aws_ec2 inventory. Check that
          AWS_REGION ('{{ aws_region }}') is the region the instances run in, and
          that the `tag:ManagedBy` value in inventory/aws_ec2.yml matches the
          instances (Terraform tags them ManagedBy=Terraform, capital T).
        success_msg: >-
          Discovered {{ (groups['os_linux'] | default([]) | length)
          + (groups['os_windows'] | default([]) | length) }} managed host(s).
```


**What.** Fails unless the inventory found at least one host in `os_linux` or `os_windows`.

**Why.** An empty inventory (wrong region, wrong `ManagedBy` value, wrong `ANSIBLE_ESTATE`) would
otherwise "succeed" with nothing done.

**Gotcha.** Only `site.yml` has this check. The other 22 scheduled playbooks would quietly skip on
an empty inventory, but since `site.yml` runs second in every converge, its failure is visible in
the summary.

### Block: Linux play — header and batching

*`site.yml` — lines 42–57*

```yaml
- name: Linux estate
  hosts: os_linux
  gather_facts: true
  # One failing host must not stop the baseline on the others: see
  # vars/rolling.yml for why the bare rolling_batch / max_fail_pct values could
  # not guarantee that on an estate of a few hosts, and what is computed instead.
  # Same as the Azure lab's site.yml.
  vars:
    rolling_group: os_linux
  vars_files:
    - vars/rolling.yml
  serial: "{{ rolling_serial | split(',') | map('int') | list }}"
  max_fail_percentage: "{{ rolling_max_fail | int }}"
  roles:
    - role: baseline
      tags: [baseline]
```


**What.** Targets every Linux host. `serial` makes Ansible work in batches; here it is a list of
batch sizes computed by `vars/rolling.yml` (§4.4), turned from a comma-separated string into a list
of integers. `max_fail_percentage` stops the play when too large a share of a batch fails. Roles
listed under `roles:` run **before** the play's `tasks:`.

> **Rule:** one failing Linux host never stops the baseline on the others. Two failures in one
> batch still do.

**Context.** `rolling_batch` and `max_fail_pct` arrive as `-e` extra vars from `converge.sh`
(`50%` and `20`), which in turn takes them from `ansible-estate.service`.

### Block: Linux play — the extra package task

*`site.yml` — lines 58–65*

```yaml
  tasks:
    # Packages install from the distro's built-in apt/dnf repos over the NAT
    # HTTPS egress — no internal mirror required.
    - name: Install baseline package
      ansible.builtin.package:
        name: "{{ linux_baseline_package | default('htop') }}"
        state: present
      tags: [packages]
```


**What.** Installs one more package, `linux_baseline_package` (default `htop`; `curl` on RHEL and
SLES via group vars), with the distro-neutral `package` module.

**Why it exists.** The task is tagged `packages`, while the role's tasks are tagged `baseline`.
So `ansible-playbook site.yml --tags packages` runs this task (plus the `always`-tagged pre-flight)
and nothing from the role. That is the example in this file's header, and the training guide
(`docs/Ansible-ZMS-Lab-Training-Guide.md`, the tags section and the exercises) teaches `--tags` /
`--skip-tags` with exactly this task. It has been here since the repo's first commit (`04b4634`,
2026-07-02), together with the role.

**Gotchas.**
- ⚠ **Flag (redundant on a normal run):** without `--tags`, the role has already installed the same
  package (`htop` on Ubuntu and Amazon Linux, `curl` on RHEL and SLES, all part of
  `baseline_linux_packages`), so this task only re-checks it. Harmless: one "ok" per host. Removing
  it would break the training guide's `--tags packages` examples.
- It uses the generic `package` module, which cannot pass `allowerasing`. That is safe only
  because the package is normally present already (`htop` or `curl` from the AMI or the role).

### Block: Windows play — header

*`site.yml` — lines 67–79*

```yaml
- name: Windows estate
  hosts: os_windows
  gather_facts: true
  # A Windows host that can't be reached (e.g. WinRM creds not yet synced) is
  # logged as unreachable but must NOT abort the converge — the Linux role
  # services run after this play and are independent of Windows.
  ignore_unreachable: true
  serial: "{{ rolling_batch | default('100%') }}"
  max_fail_percentage: "{{ max_fail_pct | default(0) }}"
  roles:
    - role: baseline
      tags: [baseline]
  tasks:
```


**What.** Every Windows host, with `ignore_unreachable: true` so a host that cannot be reached is
reported and skipped instead of ending the run.

**Gotcha.** Unlike the Linux play, this one still uses the raw `rolling_batch` / `max_fail_pct`.
With `50%` and `20`, five Windows hosts run in batches of 2, 2, 1 (Ansible rounds `50%` down), and
one failure in a batch of two is 50 %, above 20 %, so the play stops for the remaining hosts. The
converge.sh comment says this is accepted because the Windows chain is the AD chain.

What the stop actually costs is small: only this baseline play ends early (registry value,
timezone, 7-Zip on the hosts not yet reached), and only for this run. The AD chain playbooks run
next as separate processes and are unaffected, and the next hourly run retries. Unreachable hosts
(a DC rebooting) do not count, because of `ignore_unreachable`. The most likely real failure, the
Chocolatey feed being down or rate-limited, fails every host at once, where batching makes no
difference. Applying `vars/rolling.yml` to this play as well (two lines) would make Windows
behave like Linux; that has not been decided.

### Block: Windows play — the extra package task

*`site.yml` — lines 80–87*

```yaml
    # Chocolatey installs from its default public community feed
    # (https://community.chocolatey.org/api/v2/), configured when choco is
    # installed — no internal source required.
    - name: Install a package from the public Chocolatey community feed
      chocolatey.chocolatey.win_chocolatey:
        name: "{{ windows_baseline_package | default('7zip') }}"
        state: present
      tags: [packages]
```


**What.** Installs `windows_baseline_package` (default `7zip`) with Chocolatey.

**Why it exists / gotcha.** Same as the Linux task: it is what `--tags packages` selects on
Windows. ⚠ **Flag (redundant on a normal run):** the role has already installed `7zip` from
`baseline_windows_packages`.

---

## 4.4 `vars/rolling.yml`

This file is pure arithmetic in Jinja. It is loaded with `vars_files` by `site.yml`'s Linux play,
which sets `rolling_group: os_linux` before it. All five variables are evaluated lazily, when
`serial` and `max_fail_percentage` are templated at the start of the play.

### Block: the problem it solves

*`vars/rolling.yml` — lines 1–31*

```yaml
---
# Rolling-batch arithmetic for site.yml's baseline plays. Loaded with
# vars_files; the play sets `rolling_group` (the inventory group it targets).
#
# THE RULE: one failing host never stops the baseline on the others. Two or
# more failures in a batch are still bigger than max_fail_pct allows, and the
# play stops, as before.
#
# Why the old `serial: "{{ rolling_batch }}"` / `max_fail_percentage:
# "{{ max_fail_pct }}"` could not keep that rule on a lab-sized estate:
#   - serial "50%" rounds DOWN (ansible's pct_to_int): 5 hosts -> 2, 2, 1.
#   - max_fail_percentage aborts when failed / batch > pct, and then marks
#     every remaining host failed. With batches of 2 and pct 20, one failed
#     host is 50% and ends the play for everyone, including later batches.
#   - a batch of 1 that fails is "the whole batch failed", which also ends
#     the play.
#
# What this computes instead (n = hosts in rolling_group this run, after --limit):
#   rolling_size     batch size from rolling_batch ("50%" or a count),
#                    rounded UP, at least 2 when n >= 2
#   rolling_serial   ceil(n / size) batches, split as evenly as possible and
#                    never smaller than 2 hosts: 5 hosts at 50% -> [3, 2],
#                    not [2, 2, 1]; 3 hosts -> [3], not [2, 1]
#   rolling_max_fail max(max_fail_pct, ceil(100 / smallest batch)): exactly
#                    enough for one failure in the smallest batch to stay
#                    under the threshold. Large estates are unaffected: nine
#                    hosts at 50% are [5, 4], 25 vs 20 asked; ten are [5, 5],
#                    exactly 20.
#
# Unreachable hosts do not count toward max_fail_percentage in ansible; they
# count only toward "the whole batch failed".
```


**What.** A comment that states the rule and why Ansible's own `serial` / `max_fail_percentage`
cannot meet it on a small estate.

**Why (worked through).** Ansible turns `serial: 50%` into an integer by rounding **down**, and
`max_fail_percentage` aborts when `failed / batch_size > pct`. With five hosts at `50%` the batches
are 2, 2, 1. One failure in a batch of two is 50 %, more than 20 %, so the play aborts and every
host after it is marked failed. A batch of one that fails counts as "the whole batch failed",
which also ends the play.

### Block: `rolling_n` — how many hosts this run touches

*`vars/rolling.yml` — lines 33–38*

```yaml
# The hosts this run will actually touch: the group narrowed by --limit
# (ansible_play_hosts_all), so a limited run gets batches sized for itself.
rolling_n: >-
  {{ groups[rolling_group] | default([])
     | intersect(ansible_play_hosts_all | default(groups[rolling_group] | default([])))
     | length }}
```


**What.** The hosts in `rolling_group` that are also in `ansible_play_hosts_all` (the play's hosts
after `--limit`), counted.

**Why.** A run limited to two hosts should get batches sized for two, not for the whole group.

### Block: `rolling_size` — target batch size

*`vars/rolling.yml` — lines 40–48*

```yaml
rolling_size: >-
  {%- set n = rolling_n | int -%}
  {%- set rb = rolling_batch | default('100%') | string | trim -%}
  {%- if rb.endswith('%') -%}
  {%-   set b = (n * (rb[:-1] | float) / 100) | round(0, 'ceil') | int -%}
  {%- else -%}
  {%-   set b = rb | int -%}
  {%- endif -%}
  {{ [[b, [n, 2] | min, 1] | max, [n, 1] | max] | min }}
```


**What.** Reads `rolling_batch`. If it ends in `%`, takes that share of `n` and rounds **up**;
otherwise uses it as a count. The last line clamps the result: at least 2 when `n ≥ 2`, at least 1,
and at most `n`.

`{%- ... -%}` are Jinja statement tags whose dashes strip surrounding whitespace, so the variable's
value is just the number.

### Block: `rolling_serial` — the batch list

*`vars/rolling.yml` — lines 50–57*

```yaml
rolling_serial: >-
  {%- set n = rolling_n | int -%}
  {%- set b = rolling_size | int -%}
  {%- set k = ((n / b) | round(0, 'ceil') | int) if n > 0 else 1 -%}
  {%- set k = [k, [n // 2, 1] | max] | min -%}
  {%- set base = (n // k) if n > 0 else 1 -%}
  {%- set extra = (n % k) if n > 0 else 0 -%}
  {{ ([base + 1] * extra + [base] * (k - extra)) | join(',') }}
```


**What.**
1. `k` = number of batches = `ceil(n / size)`, capped at `n // 2` so no batch can be smaller than
   two hosts (and at least 1).
2. Spread `n` hosts across `k` batches as evenly as possible: `extra` batches get one more host.
3. Output as a comma-separated string, e.g. `"3,2"`. `site.yml` splits it back into a list.

Worked examples, all checked against the formulas:

| n | rolling_batch | size | batches | rolling_max_fail (asked 20) |
|---|---|---|---|---|
| 1 | 50% | 1 | [1] | 100 |
| 2 | 50% | 2 | [2] | 50 |
| 3 | 50% | 2 | [3] | 34 |
| 5 | 50% | 3 | [3, 2] | 50 |
| 9 | 50% | 5 | [5, 4] | 25 |
| 10 | 50% | 5 | [5, 5] | 20 |

### Block: `rolling_smallest` and `rolling_max_fail`

*`vars/rolling.yml` — lines 59–64*

```yaml
rolling_smallest: >-
  {{ rolling_serial | split(',') | map('int') | min }}

rolling_max_fail: >-
  {{ [max_fail_pct | default(0) | int,
      (100 / (rolling_smallest | int)) | round(0, 'ceil') | int] | max }}
```


**What.** The threshold is the larger of what the operator asked for and `ceil(100 / smallest
batch)`. One failure in the smallest batch is then exactly at the threshold, and Ansible aborts only
when the share is strictly greater, so one failure is tolerated and two are not.

**Gotchas.**
- With `n = 1` the threshold becomes 100 %, but a batch of one that fails still ends the play
  ("whole batch failed"). There is nothing left to protect, so this is harmless.
- Unreachable hosts do not count toward `max_fail_percentage`, as the header says.
- Large estates are unaffected: from ten hosts at 50 % the computed value equals what was asked.

---

## 4.5 `roles/baseline`

The role `site.yml` applies to every host. Small, idempotent, and network-light.

### Defaults

*`roles/baseline/defaults/main.yml` — whole file, 23 lines*

```yaml
---
# Defaults for the baseline role. Override per group/host as needed.
# Every lab host runs on UTC (decided 2026-12-27; previously Asia/Kolkata, IST).
# One zone for the whole estate keeps logs, flow records and ticket timestamps
# comparable across hosts and with AWS, whose own timestamps are UTC.
baseline_timezone: Etc/UTC
# Windows time zone ID for UTC ("Coordinated Universal Time", no DST).
baseline_windows_timezone: UTC

baseline_manage_timesync: true
# chrony's service unit is named 'chronyd' on the RedHat family (Amazon Linux,
# RHEL, Rocky) AND on SUSE/SLES, but 'chrony' on Debian/Ubuntu. Derive it from
# the OS family so the baseline role works on a mixed Linux estate (override per
# host/group if needed).
baseline_chrony_service: "{{ 'chronyd' if (ansible_facts['os_family'] | default('')) in ['RedHat', 'Suse'] else 'chrony' }}"

baseline_linux_packages:
  - htop
  - curl
  - vim

baseline_windows_packages:
  - 7zip
```


**What.** Role defaults, the lowest-precedence variables. Group vars (`distro_rhel.yml`,
`distro_sles.yml`) override the package list.

> **Rule:** every lab host runs on **UTC** (`Etc/UTC` on Linux, `UTC` on Windows). Decided
> 2026-12-27; until then the default was Indian Standard Time (`Asia/Kolkata` / `India Standard
> Time`). One zone everywhere keeps logs, flow records and ticket timestamps comparable across
> hosts and with AWS's own timestamps.

**Gotcha.** The Service Desk stores ticket times from `datetime.now()`, i.e. host local time. On an
estate that was converged under IST, tickets created before the switch keep IST times and new ones
get UTC times, so the list shows a one-off 5½-hour step. A new estate does not have this.

**Why the chrony expression.** The time-sync service unit is `chronyd` on Red Hat and SUSE but
`chrony` on Debian/Ubuntu.

### `tasks/main.yml` — dispatch by OS

*`roles/baseline/tasks/main.yml` — whole file, 21 lines*

```yaml
---
# Baseline role. OS-agnostic entry point that dispatches to the per-OS task
# file. Hosts are already split into os_linux / os_windows groups by the
# inventory, but dispatching here keeps the role usable on either play.
# Guard on facts being DEFINED: an unreachable host (e.g. Windows with unsynced
# WinRM creds) has no facts, and a bare `ansible_os_family` reference there throws
# "'ansible_os_family' is undefined" — a hard failure that ignore_unreachable does
# NOT catch, which would abort the whole converge. With `is defined`, such a host
# simply skips both includes. (Using ansible_facts[...] also clears the
# INJECT_FACTS_AS_VARS deprecation.)
- name: Include Linux baseline tasks
  ansible.builtin.include_tasks: linux.yml
  when:
    - ansible_facts['os_family'] is defined
    - ansible_facts['os_family'] != "Windows"

- name: Include Windows baseline tasks
  ansible.builtin.include_tasks: windows.yml
  when:
    - ansible_facts['os_family'] is defined
    - ansible_facts['os_family'] == "Windows"
```


**What.** Includes `linux.yml` or `windows.yml` depending on the `os_family` fact, but only when
that fact exists.

**Why.** A host with no facts (unreachable during gathering) would otherwise throw "undefined"
and fail the play, which `ignore_unreachable` does not catch.

**Gotcha.** With the one-hour fact cache, an unreachable host usually *does* have (cached) facts,
so it enters the include anyway. In this role that is harmless: each task then reports the host
unreachable, which the Windows play ignores. In playbooks that read registered results afterwards,
the same pattern causes failures (an open bug in five Windows playbooks; see
[90-findings.md](90-findings.md)).

### `tasks/linux.yml`

*`roles/baseline/tasks/linux.yml` — lines 1–5*

```yaml
---
# Minimal, idempotent Linux baseline.
- name: Ensure a consistent timezone
  community.general.timezone:
    name: "{{ baseline_timezone }}"
```


**What.** Sets the system timezone.

*`roles/baseline/tasks/linux.yml` — lines 7–31*

```yaml
- name: Ensure baseline packages are present (Debian family)
  ansible.builtin.apt:
    name: "{{ baseline_linux_packages }}"
    state: present
    # No update_cache here: the baseline packages ship in the AMI, so baseline
    # stays network-independent. The role playbooks that must DOWNLOAD packages
    # (ubuntu-apache2, ubuntu-mysql, ...) refresh the cache themselves, and now
    # have HTTP(80)+HTTPS(443) egress via the workload SG.
  when: ansible_facts['os_family'] == "Debian"

- name: Ensure baseline packages are present (RedHat family)
  ansible.builtin.dnf:
    name: "{{ baseline_linux_packages }}"
    state: present
    # Amazon Linux 2023 ships 'curl-minimal', which conflicts with the full
    # 'curl' package. allowerasing lets dnf swap it instead of failing the
    # transaction ("curl-minimal conflicts with curl").
    allowerasing: true
  when: ansible_facts['os_family'] == "RedHat"

- name: Ensure baseline packages are present (SUSE family)
  community.general.zypper:
    name: "{{ baseline_linux_packages }}"
    state: present
  when: ansible_facts['os_family'] == "Suse"
```


**What.** Installs the package list with the package manager matching `os_family`: `apt` (Debian),
`dnf` (RedHat: Amazon Linux and RHEL), `zypper` (Suse).

**Why no `update_cache`.** The baseline packages are already in the AMIs, so the baseline does
not need the network. Playbooks that download packages refresh the cache themselves.

> **Rule:** every `dnf` task passes `allowerasing: true`. Amazon Linux 2023 and RHEL 9+ ship
> `curl-minimal`, which conflicts with `curl`; without it the transaction fails.

**Gotcha.** A host whose `os_family` is none of these three skips every package task silently.

*`roles/baseline/tasks/linux.yml` — lines 33–38*

```yaml
- name: Ensure chrony (time sync) is enabled and running
  ansible.builtin.service:
    name: "{{ baseline_chrony_service }}"
    state: started
    enabled: true
  when: baseline_manage_timesync | bool
```


**What.** Starts and enables chrony.

**Gotcha.** This task never installs chrony. That is why the RHEL and SLES group vars add it to
the package list.

### `tasks/windows.yml`

*`roles/baseline/tasks/windows.yml` — lines 1–25*

```yaml
---
# Minimal, idempotent Windows baseline.
# Prefer signed installers / signed Chocolatey packages over large custom
# PowerShell on hardened hosts (WDAC / AppLocker / Constrained Language Mode).
# WinRM prerequisite. Windows applies UAC *remote token filtering* to local
# accounts: a local administrator that is not the built-in "Administrator" gets a
# FILTERED token over the network, with the Administrators SID reduced to
# deny-only. WinRM's default RootSDDL requires BUILTIN\Administrators, so the
# check fails and WinRM returns 401 — surfaced by Ansible as
#   "ntlm: the specified credentials were rejected by the server"
# even though the very same account/password works fine over RDP (an INTERACTIVE
# logon, which gets the full unfiltered token).
#
# Terraform's user_data sets this at first boot for new instances; this task
# re-asserts it on every converge so the setting can't silently drift away.
# NOTE: this can only MAINTAIN the value, not bootstrap it — WinRM must already
# work for Ansible to reach the host at all. For a host that has lost it, set it
# out-of-band (SSM Run Command or RDP) or recreate the instance.
- name: Allow local administrators full tokens over the network (WinRM prerequisite)
  ansible.windows.win_regedit:
    path: HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System
    name: LocalAccountTokenFilterPolicy
    data: 1
    type: dword
    state: present
```


**What.** Sets `LocalAccountTokenFilterPolicy = 1`.

**Why.** Windows strips administrator rights from a *local* admin's token on network logons (UAC
remote token filtering). WinRM requires a full admin token, so without this value a local admin
gets HTTP 401, which Ansible reports as "credentials were rejected", even though RDP works.

**Gotcha.** This task can only keep the value in place. If a host has lost it, Ansible cannot
reach the host to set it again. Fix it out of band (SSM Run Command or RDP) or rebuild the host.
Terraform's first-boot user-data sets it on new hosts.

*`roles/baseline/tasks/windows.yml` — lines 27–35*

```yaml
- name: Set the timezone
  ansible.windows.win_timezone:
    timezone: "{{ baseline_windows_timezone }}"

- name: Ensure baseline Chocolatey packages are present
  chocolatey.chocolatey.win_chocolatey:
    name: "{{ baseline_windows_packages }}"
    state: present
  when: baseline_windows_packages | length > 0
```


**What.** Sets the timezone and installs the Chocolatey packages. `win_chocolatey` installs
Chocolatey itself on first use, from the public community feed.

---

## 4.6 `bootstrap.yml`

The control node configuring itself. Run every bootstrap tick by `reconverge.sh`.

### Block: play header

*`bootstrap.yml` — lines 1–16*

```yaml
---
# The control node configuring itself (localhost). Triggered by the cloud-init
# reconverge hook / systemd timer from Document 1. Keeps the control node's own
# Ansible install, collections, and SSH key material current.

- name: Bootstrap the Ansible control node
  hosts: localhost
  connection: local
  gather_facts: true
  become: true
  vars:
    ansible_key_dir: /etc/ansible/keys
    # The systemd timers (ansible-bootstrap/ansible-estate) run ansible-playbook
    # as this account, so it is the user that invokes ssh and must OWN and READ
    # the private key. Root-owned 0600 would be unreadable by the ssh client.
    ansible_service_user: ubuntu
```


**What.** Runs on `localhost` without SSH, with facts and `sudo`. `ansible_service_user: ubuntu`
names the account that owns the key, because the systemd units run Ansible as `ubuntu`.

**Why.** `ssh` reads the private key as the user who runs it. A root-owned `0600` key would be
unreadable under the timers.

### Block: assert the secret name

*`bootstrap.yml` — lines 17–24*

```yaml
  tasks:
    - name: Assert the consolidated secret name was provided
      ansible.builtin.assert:
        that:
          - ansible_secret_name | length > 0
        fail_msg: >-
          ANSIBLE_SECRET_NAME is not set. The control node's cloud-init
          (Terraform module.secrets) must inject the consolidated secret name.
```


**What.** Fails early if `ANSIBLE_SECRET_NAME` did not arrive.

### Block: directories

*`bootstrap.yml` — lines 26–40*

```yaml
    - name: Ensure the Ansible key directory exists
      ansible.builtin.file:
        path: "{{ ansible_key_dir }}"
        state: directory
        owner: "{{ ansible_service_user }}"
        group: "{{ ansible_service_user }}"
        mode: "0700"

    - name: Ensure the Ansible log directory exists (service user can write it)
      ansible.builtin.file:
        path: /var/log/ansible
        state: directory
        owner: "{{ ansible_service_user }}"
        group: "{{ ansible_service_user }}"
        mode: "0755"
```


**What.** Creates `/etc/ansible/keys` (`0700`, owned by `ubuntu`) and `/var/log/ansible` (`0755`,
owned by `ubuntu`).

**Context.** cloud-init creates the log directory too; repeating it here keeps a hand-built node
working.

### Block: write the SSH key

*`bootstrap.yml` — lines 42–54*

```yaml
    # The key comes BEFORE the galaxy install. It needs only amazon.aws, which
    # cloud-init installed before this unit was ever enabled. Written after the
    # galaxy step, a galaxy outage (rate limit, timeout) failed the play first,
    # the key was never written, and the first estate converge found every host
    # UNREACHABLE. Now a galaxy failure only delays a collection update.
    - name: Write the Ansible SSH private key from the consolidated secret
      ansible.builtin.copy:
        content: "{{ (lookup('amazon.aws.aws_secret', ansible_secret_name, region=aws_region) | from_json).ssh_private_key }}"
        dest: "{{ ansible_ssh_private_key_file }}"
        owner: "{{ ansible_service_user }}"
        group: "{{ ansible_service_user }}"
        mode: "0600"
      no_log: true
```


**What.** Reads only the `ssh_private_key` field of the consolidated secret and writes it to
`/etc/ansible/keys/ansible_rsa`, mode `0600`. `no_log: true` keeps the key out of all output.

**Why it comes before the Galaxy step.** The comment records an outage: when the key was written
after `ansible-galaxy`, a Galaxy rate limit failed the play first, the key never got written, and
the first converge found every host unreachable. Now a Galaxy failure only delays a collection
update.

**Context.** `converge.sh` waits up to 15 minutes for this file before it converges. The control
node's IAM role allows `secretsmanager:GetSecretValue` on this one secret only.

### Block: install collections

*`bootstrap.yml` — lines 56–65*

```yaml
    - name: Install required collections
      # Use the ansible-galaxy CLI directly so this does not depend on
      # community.general already being installed — that is one of the very
      # collections this task installs (chicken-and-egg on a bare ansible-core node).
      ansible.builtin.command:
        cmd: ansible-galaxy collection install --upgrade -r requirements.yml
        chdir: "{{ playbook_dir }}"
      register: galaxy_install
      changed_when: "'Installing' in galaxy_install.stdout or 'Downloading' in galaxy_install.stdout"
      become: false
```


**What.** Runs `ansible-galaxy collection install --upgrade -r requirements.yml` as a shell
command, as `ubuntu` (`become: false`), and reports `changed` only if Galaxy's output mentions
installing or downloading.

**Why the CLI and not a module.** The module that would do this lives in `community.general`, one
of the collections being installed. On a bare node it would not exist yet.

**Gotcha.** No `-p collections` is passed, so Galaxy installs into the first path of
`collections_path` from `ansible.cfg`, which is the repo's `collections/` directory. Run from any
other directory, it would install elsewhere.

### Block: check the inventory

*`bootstrap.yml` — lines 67–72*

```yaml
    - name: Confirm the dynamic inventory resolves
      ansible.builtin.command: ansible-inventory -i inventory/aws_ec2.yml --graph
      args:
        chdir: "{{ playbook_dir }}"
      changed_when: false
      become: false
```


**What.** Runs `ansible-inventory --graph` and treats it as a check.

**Gotcha.** ⚠ **Flag (weak check, needs confirmation):** with Ansible's defaults, a failing
inventory source is usually reported as a *warning* ("Unable to parse … as an inventory source")
and the command still exits 0 with an empty graph. If so, this task passes on a broken inventory.
*Behaviour on ansible-core 2.21 with `enable_plugins = aws_ec2` not verified on a live node.* The
real guard is `site.yml`'s pre-flight.

---

## 4.7 `local.yml`

*`local.yml` — whole file, 13 lines*

```yaml
---
# ansible-pull compatibility shim.
#
# `ansible-pull` runs `local.yml` by default and limits the run to the local host,
# so it can only self-configure the control node — it CANNOT push to the estate.
# This repo is push-based: `site.yml` targets the managed hosts (os_linux /
# os_windows). The intended automation is the systemd timers in `systemd/`
# (ansible-estate.timer runs `ansible-playbook site.yml`).
#
# local.yml exists only so an accidental `ansible-pull` does not fail with
# "Could not find or access 'local.yml'"; it just self-converges the control node.
- name: Self-converge the control node
  import_playbook: bootstrap.yml
```


**What.** Imports `bootstrap.yml`.

**Why.** `ansible-pull` looks for `local.yml` by default and can only configure the machine it runs
on. This shim makes an accidental `ansible-pull` self-configure the control node instead of
failing.

**Gotchas.**
- ⚠ **Flag (stale comment):** "ansible-estate.timer runs `ansible-playbook site.yml`". It runs
  `scripts/converge.sh`.
- ⚠ **Flag (dead by design):** nothing in either repo runs `ansible-pull`. The cloud-init clones the
  repo and the timers run the scripts. The file is a safety net, not part of any live path.
