# 2. `ansible.cfg` and `requirements.yml`

These two files decide how every `ansible-playbook` process on the control node behaves, and which
versions of the Ansible collections it loads. Ansible reads `ansible.cfg` from the **current
directory**. That is why every script and systemd unit `cd`s into `/opt/control-repo` before it
runs anything.

---

## 2.1 `ansible.cfg`

### Block: where to find inventory, roles and collections

*`ansible.cfg` — lines 1–4*

```ini
[defaults]
inventory            = inventory/aws_ec2.yml
roles_path           = roles
collections_path     = collections
```


**What.** `[defaults]` is the main INI section. `inventory` names the inventory source: here a
YAML file that configures the `aws_ec2` *plugin*, not a static host list. `roles_path` and
`collections_path` are relative, so they resolve against the directory holding `ansible.cfg`.

**Why.** Pointing `collections_path` at the repo's own `collections/` directory makes the
collections that `bootstrap.yml` installs from the pinned `requirements.yml` take precedence over
the bundle the Ubuntu `ansible` PPA installs system-wide. See §2.2 for why that matters.

**Context.** `collections/` is created by cloud-init (`ansible-galaxy collection install -r
requirements.yml -p collections`) and refreshed by `bootstrap.yml`. It is not committed. 

**Gotcha.** Run `ansible-playbook` from any other directory and none of this file applies: you
get the PPA's collections and no inventory.

### Block: host keys and retry files

*`ansible.cfg` — lines 5–7*

```ini
# Ephemeral cloud hosts churn keys.
host_key_checking    = False
retry_files_enabled  = False
```


**What.** `host_key_checking = False` stops SSH from refusing hosts whose keys are not in
`known_hosts`. `retry_files_enabled = False` stops Ansible writing `*.retry` files after failures.

**Why.** Instances are replaced often (the lab always uses the latest AMIs, so a new AMI replaces
the instance), and a replaced instance can come back on the same private IP with a new host key.
With checking on, every replacement would break SSH until someone edited `known_hosts`. Retry
files would just litter the repo checkout that `reconverge.sh` resets anyway.

**Gotcha.** This is a lab trade-off: you lose protection against a spoofed host. Do not copy it
into a production repo.

### Block: parallelism and interpreter discovery

*`ansible.cfg` — lines 8–10*

```ini
# Ample for a few-dozen-host estate.
forks                = 20
interpreter_python   = auto_silent
```


**What.** `forks = 20` lets Ansible work on up to 20 hosts at once. `interpreter_python =
auto_silent` makes Ansible discover the Python interpreter on each managed host and not print a
warning about it.

**Why.** The comment gives the reason for 20: the estate is a few dozen hosts at most. The
`auto_silent` choice is the default discovery without noise; the RHEL 8 / SLES 15 hosts override it
explicitly (see `osver_8.yml` in §3).

### Block: output formatting

*`ansible.cfg` — lines 11–15*

```ini
# The old community.general 'yaml' stdout callback is removed on recent
# ansible-core; use the built-in default callback with YAML result formatting.
stdout_callback      = ansible.builtin.default
result_format        = yaml
callbacks_enabled    = ansible.posix.profile_tasks
```


**What.** Uses the built-in `default` stdout callback with `result_format = yaml`, so task results
print as YAML instead of one-line JSON. `ansible.posix.profile_tasks` adds the time each task took.

**Why.** The old way, `stdout_callback = community.general.yaml`, was removed from recent
ansible-core. Task timings help find slow steps in an hour-long converge.

**Context.** `profile_tasks` comes from the `ansible.posix` collection pinned in
`requirements.yml`. If that collection is missing, Ansible warns and continues without timings.

### Block: the fact cache

*`ansible.cfg` — lines 16–37*

```ini
# Fact cache. `gathering = smart` is what makes the three settings below do
# anything at all — without it (the state until 2026-10-16) the cache was
# written on every run and read on none, so it cost disk and bought nothing.
#
# This is worth more here than in most repos because converge.sh deliberately
# runs each of its 27 playbooks as its OWN ansible-playbook process. Under the
# default gathering policy every one of those processes re-gathers facts from
# every host in its play — the same setup work, up to 27 times per converge.
# With smart gathering the first play that touches a host pays for it and the
# rest read the cache.
#
# The timeout is one hour, matching the ansible-estate timer, so a host is
# re-gathered about once per converge cycle. Facts can therefore be up to an
# hour stale, which matters for the roles that derive MySQL grant patterns
# from ansible_facts.default_ipv4 — a replaced instance that reappears under
# the same inventory hostname with a new address can get one converge with the
# old pattern before the cache expires. Pass --flush-cache on a hand-run after
# any instance replacement rather than lowering this.
gathering            = smart
fact_caching         = jsonfile
fact_caching_connection = /var/tmp/ansible_facts
fact_caching_timeout = 3600
```


**What.** *Facts* are what Ansible learns about a host (OS family, IPs, Python version…) from its
`setup` module. `gathering = smart` means "gather only if this host has no facts in the cache yet".
`jsonfile` stores one JSON file per host in `/var/tmp/ansible_facts`, valid for 3600 s.

**Why.** `converge.sh` runs each playbook as a separate process, so with the default policy every
one of them would re-gather facts from every host. With `smart`, the first playbook that touches a
host pays, and the rest read the cache. The comment records that the cache settings existed before
2026-10-16 without `smart`, so the cache was written and never read (fixed in commit `b2553b9`).

> **Rule:** facts may be up to one hour old. After replacing an instance, a hand-run must pass
> `--flush-cache`. Do not lower the timeout to work around this.

**Context.** The MySQL grant patterns in the Service Desk roles are derived from
`ansible_facts.default_ipv4`, so stale facts can give a replaced host one converge with the old
address.

**Gotchas.**
- ⚠ **Flag (stale count):** the comment says "27 playbooks". `converge.sh` runs **24** since the
  ZMS microservices app was removed in December 2026.
- **Cached facts hide unreachable hosts.** A host that answered in the last hour still has facts
  when it goes down, so any guard written as "skip if there are no facts" does not fire. Several
  Windows playbooks have exactly that guard (an open bug, outside this pass's scope; see
  [90-findings.md](90-findings.md)).
- The cache directory is owned by `ubuntu`. Running Ansible as root (plain `sudo
  ansible-playbook`) leaves root-owned files the next timer run cannot overwrite. Use
  `estate-shell.sh`.

### Block: run log

*`ansible.cfg` — lines 38–40*

```ini
# Persistent run log (in addition to journald). Every ansible-playbook run is
# appended here; the dir is created by the control node's cloud-init.
log_path                = /var/log/ansible/ansible.log
```


**What.** Appends every run's output to `/var/log/ansible/ansible.log`, as well as printing it.

**Context.** The directory is created by the control node's cloud-init (`install -d -o ubuntu`) and
again by `bootstrap.yml`. Under systemd the same output also goes to the journal
(`journalctl -u ansible-estate.service`).

### Block: inventory plugins

*`ansible.cfg` — lines 42–44*

```ini
[inventory]
# Nothing else needed for AWS.
enable_plugins = aws_ec2
```


**What.** Only the `aws_ec2` inventory plugin is enabled. Ansible will not try to parse the
inventory file as a static INI/YAML list or a script.

**Why.** Restricting plugins makes a malformed `aws_ec2.yml` fail as an `aws_ec2` error rather
than fall through to other parsers with confusing messages. The comment itself only says "Nothing
else needed for AWS".

### Block: pipelining

*`ansible.cfg` — lines 46–50*

```ini
[connection]
# NOTE: pipelining must live under [connection] (or [defaults]); ansible-core
# 2.16+ no longer reads it from [ssh_connection]. Biggest Linux push speedup;
# requires requiretty OFF in the managed hosts' sudoers (default on cloud images).
pipelining    = True
```


**What.** With pipelining, Ansible sends each module's code over SSH's stdin instead of first
copying a temporary file to the host and then running it. That is fewer SSH round trips per task.

**Why.** The comment calls it the biggest speed-up for Linux pushes. It must be under
`[connection]` (or `[defaults]`): ansible-core 2.16+ ignores it under `[ssh_connection]`.

**Gotcha.** Pipelining fails if `sudoers` has `requiretty` set. Cloud images do not set it; a
hardened custom image might.

### Block: SSH multiplexing

*`ansible.cfg` — lines 52–54*

```ini
[ssh_connection]
ssh_args      = -o ControlMaster=auto -o ControlPersist=60s
control_path  = /tmp/ansible-%%r@%%h:%%p
```


**What.** `ControlMaster=auto` + `ControlPersist=60s` keep one SSH connection per host open for 60 s
after the last use, and reuse it for later tasks. `%%r@%%h:%%p` is the socket path; `%%` escapes the
`%` in INI.

**Context.** These lingering SSH master processes are why `converge.sh` uses `flock -o` (§5): if
the lock were inherited by child processes, the masters would hold it for another 60 s after the
converge ended.

### Block: privilege escalation

*`ansible.cfg` — lines 56–59*

```ini
[privilege_escalation]
become        = True
become_method = sudo
become_user   = root
```


**What.** Every task runs with `sudo` to root by default.

**Gotcha.** `sudo` is wrong on Windows. `group_vars/os_windows.yml` turns `become` back off for
Windows hosts (§3). A new play that sets `become: true` on Windows hosts will fail with an error
asking for `runas`.

---

## 2.2 `requirements.yml`

### Block: header — exact pins and the two collection trees

*`requirements.yml` — lines 1–32*

```yaml
---
# Collections required on the control node.
# Install with: ansible-galaxy collection install -r requirements.yml
#
# EXACT VERSIONS (==), as in the Azure lab. Where a collection is shared with
# zms-azure-ansible-lab the version is the one validated there; amazon.aws is
# AWS-only (see its comment). bootstrap.yml still runs
# `ansible-galaxy collection install --upgrade` every 30 minutes, but against an
# exact pin --upgrade can no longer move anything: it only applies a pin you
# have just changed here. To move a collection, change its line, commit, and
# let the next bootstrap run install it.
#
# THE CONTROL NODE HAS TWO COLLECTION TREES. Know which one wins.
#
# The `ansible` PPA package installs the whole community bundle into
#   /usr/lib/python3/dist-packages/ansible_collections
# ansible.cfg sets
#   collections_path = collections
# so at RUNTIME /opt/control-repo/collections is searched first and wins.
#
# `ansible-galaxy install` resolves "already installed" against a WIDER set of
# paths than runtime searches, and skips anything the PPA already ships at a
# satisfying version. With version RANGES that let the PPA copy stand in for
# the pin (ansible.posix, ansible.windows, microsoft.ad and chocolatey were all
# "already installed, skipping" on a live node), so a range quietly stopped
# meaning anything the day the PPA moved past it. With EXACT pins the PPA copy
# satisfies the requirement only when it is that same version, so what runs is
# always the version written here, wherever it was installed from.
#
# Verify on the node rather than assuming, with
#   cd /opt/control-repo && ansible-galaxy collection list <name>
# and check which directory heading the version is printed under.
```


**What.** A list of Ansible *collections* (packaged modules, plugins and roles) with versions. The
header explains why every version uses `==`.

**Why.** The control node has two collection trees:

1. The `ansible` PPA package's bundle in `/usr/lib/python3/dist-packages/ansible_collections`.
2. This repo's `collections/` directory, which `ansible.cfg` puts first at runtime.

`ansible-galaxy install` looks across a wider set of paths than runtime does, and skips a
collection if *any* tree already has a version satisfying the requirement. With ranges (`>=`), the
PPA copy satisfied them, so galaxy skipped the install, and runtime loaded whatever version the PPA
happened to ship. With exact pins the PPA copy only satisfies the requirement when it is the same
version. The result is that the code that runs is always the version written here.

> **Rule:** to change a collection version, edit this file, commit and push. The next bootstrap
> tick installs it. `--upgrade` cannot move an exact pin on its own.

**Context.** Versions shared with the Azure lab are the ones validated there, to keep the two labs
in parity.

**Gotcha.** To see which tree a collection actually loads from, on the node:
`cd /opt/control-repo && ansible-galaxy collection list <name>` and read the directory heading the
version is printed under.

### Block: `amazon.aws`

*`requirements.yml` — lines 33–44*

```yaml
collections:
  # aws_ec2 inventory + secretsmanager lookup (aws_secret). 11.4.0 because:
  #   - inventory/aws_ec2.yml builds its groups from the `ec2_tags` host
  #     variable, which exists from 11.2.0; `tags` is deprecated and due for
  #     removal in a release after 2026-12-01.
  #   - it is the version the PPA bundle already shipped on a live control node.
  #   - 12.x requires boto3/botocore >= 1.38; 11.x asks for >= 1.35 and only
  #     WARNS on an older one, it does not fail. Ubuntu's python3-boto3 is
  #     1.34, so the control node's cloud-init pip-installs a pinned newer trio
  #     beside it (terraform-aws-zms-lab: modules/ansible-control/cloud-init.yaml).
  - name: amazon.aws
    version: "==11.4.0"
```


**What.** Pins `amazon.aws` to 11.4.0. This collection provides the `aws_ec2` inventory plugin and
the `aws_secret` lookup used to read Secrets Manager.

**Why.** Three constraints, all in the comment:
- The inventory builds groups from `ec2_tags`, which exists only from 11.2.0. The older `tags`
  variable is deprecated and due for removal after 2026-12-01; without it every group would be
  empty.
- 11.4.0 is what the PPA already shipped on a live node.
- 12.x needs boto3/botocore ≥ 1.38. Ubuntu's `python3-boto3` is 1.34, so cloud-init pip-installs a
  pinned boto3/botocore 1.45.7 beside it.

**Context.** The boto3 pin lives in the Terraform repo, `modules/ansible-control/cloud-init.yaml`.
Moving `amazon.aws` to 12.x means checking that pin first.

### Block: the remaining collections

*`requirements.yml` — lines 45–60*

```yaml
  - name: ansible.windows       # win_* core modules
    version: "==3.9.2"
  - name: microsoft.ad          # AD DS forest/domain promotion (windows-adds)
    version: "==1.12.1"
  - name: community.windows     # extended Windows modules
    version: "==3.3.0"
  - name: chocolatey.chocolatey
    version: "==1.6.0"
  - name: community.general
    version: "==11.4.10"
  # MySQL/MariaDB modules. community.mysql was renamed ansible.mysql; the old
  # names are redirects that print a deprecation warning on every use.
  - name: ansible.mysql
    version: "==5.2.1"
  - name: ansible.posix         # profile_tasks callback (task timing in output)
    version: "==2.2.2"
```


**What.** Exact pins for the Windows modules (`ansible.windows`, `community.windows`,
`microsoft.ad`, `chocolatey.chocolatey`), general-purpose modules (`community.general`, used for
`timezone` and `zypper` in the baseline role), MySQL modules and `ansible.posix`.

**Why.** `community.mysql` was renamed `ansible.mysql`. The old names still work as redirects but
print a deprecation warning on every use.

**Gotcha.** A new playbook that uses a module from a collection not listed here will work on your
laptop (if you have the full `ansible` package) and may load a different version on the control
node. Add the collection here.
