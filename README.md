# Ansible Control Repo — Push Configuration (AWS)

Single source of truth for pushing configuration to AWS instances discovered
dynamically. The control node (inside the VPC) pulls this repo, refreshes
collections, fetches credentials from Secrets Manager, and runs the playbooks.
Assumes the AWS infrastructure from Document 1 is in place: EC2-describe IAM,
the `managed` SG path, consistent `Role` / `OS` / `Environment` tags, and
populated secrets.

## Layout

```
.
├── ansible.cfg
├── requirements.yml          # collections
├── inventory/
│   ├── aws_ec2.yml           # dynamic inventory plugin config
│   └── group_vars/           # inventory-adjacent so EVERY play loads them
│       ├── all.yml
│       ├── os_linux.yml      # SSH connection settings
│       ├── os_windows.yml    # WinRM connection settings
│       ├── distro_amazon.yml # ec2-user login
│       └── distro_ubuntu.yml # ubuntu login
├── host_vars/                # rare; per-host overrides
├── roles/
│   └── baseline/             # example cross-platform role
├── scripts/
│   ├── reconverge.sh         # timer hook: repo refresh + bootstrap.yml
│   ├── converge.sh           # timer hook: estate converge, one playbook at a time
│   ├── estate-shell.sh       # manual runs with the timers' environment
│   └── flow-test.sh          # ZMS flow tests (learn | verify), docs/Flow-Tests.md
├── orchestrate.yml           # full estate in dependency order (what the timer runs)
├── site.yml                  # baseline only
├── bootstrap.yml             # the node configuring itself (localhost)
└── site.yml                  # the push playbook(s) for the estate
```

> Inventory groups are keyed off tags: the `OS` tag produces `os_linux` /
> `os_windows`, which `group_vars` of the same name target for connection
> settings. `Distro` → `distro_*`, `OSVersion` → `osver_*`, `Role` → `role_*`,
> `Environment` → `env_*`, `AppEnv` → `appenv_*`. The tag contract (keys, values
> and which host carries which) is identical to the Azure lab
> (zms-azure-ansible-lab), so the same group names and `group_vars` files exist
> on both sides: the control node (`OS=linux`, `Role=ansible-control`) is in
> `os_linux` and gets its login user from `role_ansible_control.yml`; Windows
> hosts read the forest from the `ADDomain` / `ADNetBIOS` tags; `osver_8` and
> `osver_15` pin a newer Python on RHEL 8 and SLES 15.

## Setup

```bash
# Install collections on the control node
ansible-galaxy collection install -r requirements.yml

# (Optional) set the region — defaults to eu-west-3 if unset
export AWS_REGION=eu-west-3

# Confirm discovery — you should see os_linux / os_windows populated
ansible-inventory -i inventory/aws_ec2.yml --graph
```

### AWS region

The region is configured in one place: the `AWS_REGION` environment variable
(default `eu-west-3`). It is read by the dynamic inventory (`regions`), the
`aws_region` var in `inventory/group_vars/all.yml` used by `aws_secret` lookups, and
`scripts/reconverge.sh`. To target a different region, just `export AWS_REGION=...`
before running — no file edits needed. Per-environment overrides can also be set
in an `env_*.yml` group_vars file.

## Credentials

No static secrets in Git.

- **SSH key** is fetched from Secrets Manager at converge time and written to
  `/etc/ansible/keys/ansible_rsa`, the path `inventory/group_vars/all.yml`
  points at whatever the key type (see `scripts/reconverge.sh` and
  `bootstrap.yml`).
- **WinRM credential** is resolved in-play via the `amazon.aws.aws_secret`
  lookup (see `inventory/group_vars/os_windows.yml`).
- For any remaining static secrets, use `ansible-vault` with
  `--vault-password-file` sourced from the secret store.

## Running pushes

Run these on the control node **inside the estate shell**, which loads the
root-only `/etc/ansible/estate.env` and drops to `ubuntu` in `/opt/control-repo`
(the same environment the systemd units get). A plain shell as `ubuntu` has no
`ANSIBLE_ESTATE`, so the inventory widens to every Terraform-managed instance in
the region:

```bash
sudo /opt/control-repo/scripts/estate-shell.sh            # interactive
sudo /opt/control-repo/scripts/estate-shell.sh ansible-inventory --graph
```

```bash
# Dry run (report drift, change nothing)
ansible-playbook site.yml --check --diff

# Full converge
ansible-playbook site.yml

# Scope by tag-derived group or environment
ansible-playbook site.yml --limit 'os_linux:&env_prod'

# Run only tagged tasks, in rolling batches to limit blast radius
ansible-playbook site.yml --tags packages --forks 20 --limit os_windows
```

**Drift cadence:** the control node's systemd timer re-applies `bootstrap.yml`
to itself. To converge the estate on a schedule, add a second timer running
`ansible-playbook site.yml` (optionally `--check` first with alerting on
changes, then enforce). At a few dozen hosts a 30–60 min cadence is comfortable.

## Windows / hardened-host notes

- Have plays call signed installers (`win_package` / signed `win_chocolatey`)
  rather than large custom PowerShell on hardened hosts.
- Under WDAC/AppLocker enforce — especially Constrained Language Mode — staged
  PowerShell can fail. Test against a representative hardened host early; route
  CLM-locked hosts to the golden-image path instead of runtime push.
- Keep `ansible_winrm_server_cert_validation: validate` in production; only use
  `ignore` against self-signed listeners in a lab.

## Pre-flight checklist

- [ ] `ansible-galaxy collection install -r requirements.yml` succeeds.
- [ ] `ansible-inventory --graph` shows `os_linux` / `os_windows` populated.
- [ ] `ansible os_linux -m ping` returns `pong`.
- [ ] `ansible os_windows -m ansible.windows.win_ping` returns `pong`.
- [ ] Secrets resolve (no plaintext credentials in Git).
- [ ] `site.yml --check` is clean before the first enforce run.

## Tunables

| Variable | Where | Default | Purpose |
|---|---|---|---|
| `AWS_REGION` (env) | inventory, `all.yml`, reconverge | `eu-west-3` | Target region (single knob) |
| `linux_login_user` | `inventory/group_vars/os_linux.yml` | `ubuntu` | SSH user; override per group/host for `ec2-user`/`rocky` AMIs |
| `rolling_batch` | `-e` at run time | `100%` | `serial:` batch size for blast-radius control |
| `max_fail_pct` | `-e` at run time | `0` | `max_fail_percentage:` per play |
| `linux_baseline_package` / `windows_baseline_package` | `-e` / group_vars | `htop` / `7zip` | Example package installed by `site.yml` |

Rolling, fail-fast converge:

```bash
ansible-playbook site.yml -e rolling_batch=25% -e max_fail_pct=10
```

> Packages install from the distro's built-in apt/dnf repos and Chocolatey's
> public community feed over the instances' NAT HTTPS egress — no internal
> mirror is required. To pin hosts to an internal mirror instead, add the repo
> config back to `site.yml` and point it at your GPG-verified server.

## Development / linting

```bash
pip install ansible-lint yamllint pre-commit
pre-commit install        # run hooks on every commit
ansible-lint              # lint the whole repo (profile: production)
yamllint .
```

CI runs the same checks on push / PR via `.github/workflows/lint.yml`.

## Windows task playbooks

Standalone playbooks under `playbooks/`. They default to tag-derived role groups
(`role_dc`, `role_web`, `role_fileshare`) and can be scoped with `--limit` or
`-e target=...`. Run from the repo root so `ansible.cfg` and the dynamic
inventory are picked up.

| Playbook | Default target | What it does |
|---|---|---|
| `playbooks/windows-adds.yml` | `role_dc` | Installs AD DS and builds a **new forest** named by the `ADDomain` / `ADNetBIOS` instance tags (default `safemarch.local` / `SAFEMARCH`; see `inventory/group_vars/os_windows.yml`). DSRM password from Secrets Manager (`ansible-control/adds-dsrm-password`). |
| `playbooks/windows-adc.yml` | `role_adc` | Joins the domain then promotes an **additional WRITABLE DC** into the existing forest (`microsoft.ad.domain_controller`, `read_only` unset). Run after `windows-adds.yml`, before `windows-rodc.yml`. **Do not tag a second host `Role=dc`** — `windows-adds.yml` CREATES a forest on every `role_dc` host, so that builds two forests instead of one. |
| `playbooks/windows-iis.yml` | `role_web` | Enables IIS (`Web-Server` + mgmt console) and starts `W3SVC`. Override `iis_features` for extras. |
| `playbooks/windows-share.yml` | `role_fileshare` | Creates an SMB share, **Everyone read-only** (share + NTFS). Override `share_name` / `share_path`. |
| `playbooks/windows-python.yml` | `os_windows` | Installs `python3` from the internal Chocolatey source. Pin with `-e python_version=3.12.4`. |
| `playbooks/windows-domain-join.yml` | `os_windows` | Joins hosts to the `ADDomain`-tagged forest (default **safemarch.local**) via `microsoft.ad.membership` (skips `role_dc`, `role_adc` and `role_rodc` — those are promoted by their own playbooks, which member-join first). Join creds from Secrets Manager (`ansible-control/domain-join-credential`, JSON username/password). Set `domain_dns_server` if VPC DNS isn't the DC. |
| `playbooks/windows-rodc.yml` | `role_rodc` | Joins the domain then promotes a **read-only DC** (`microsoft.ad.domain_controller`, `read_only: true`). Run after `windows-adds.yml`. |
| `playbooks/windows-reset-admin.yml` | `os_windows` | **Recovery tool.** Re-syncs the local admin (`winrm_username`) password to the secret when WinRM auth is rejected (password drift). Enforces the password (reports `changed` every run); **not** in `orchestrate.yml`. Drift case: connect with the currently-working password via `-e ansible_user=... -e ansible_password=...`. |

```bash
# Examples
ansible-playbook playbooks/windows-adds.yml --limit win-dc01
ansible-playbook playbooks/windows-iis.yml -e target=role_web --check
ansible-playbook playbooks/windows-share.yml -e share_name=software -e 'share_path=D:\Shares\software'
ansible-playbook playbooks/windows-python.yml --limit win-app01
ansible-playbook playbooks/windows-domain-join.yml --limit win-app01 -e domain_dns_server=10.0.0.10
```

> The forest build requires `ansible-control/adds-dsrm-password` to exist in
> Secrets Manager (a strong DSRM password as a plain string) before running.

### Changing the Windows admin password

Changing `windows_admin_password` in Terraform updates the secret, not the
hosts (first boot never runs again), so from then on every Windows play is
rejected. After the `terraform apply`, push the new password while connecting
with the **old** one:

```bash
read -rsp 'Previous Windows admin password: ' OLD; echo   # not echoed, not in history
# 1. The forest-root DC only. Once a host is a DC its "local" admin is the
#    domain account: the additional DC gets the change by replication (about a
#    minute in one site) and the RODC passes admin logons to a writable DC.
#    Targeting them too would race replication and get the old password rejected.
ansible-playbook playbooks/windows-reset-admin.yml --limit role_dc \
    -e ansible_password="$OLD"
# 2. Then every member server, each with its own local account.
ansible-playbook playbooks/windows-reset-admin.yml \
    --limit 'os_windows:!role_dc:!role_adc:!role_rodc' -e ansible_password="$OLD"
unset OLD
```

Step 1 is complete when a plain
`ansible role_adc:role_rodc -m ansible.windows.win_ping` succeeds with no `-e`.
Member servers keep their own local account, so step 2 does not wait for it.
The reset playbook does not reach the Windows bastion (it is `os_bastion`, not
`os_windows`): change it over RDP. Until you do, `flow-bastion.yml`, which logs
in with the new password from the secret, is rejected there. A host rebuilt
after the apply reads the new password at first boot and needs neither step.

## Ubuntu task playbooks

Linux playbooks under `playbooks/`. They default to `os_linux` and safely skip
non-Debian hosts. Scope "selected" runs with `--limit` or `-e target=...`.

| Playbook | Default target | What it does |
|---|---|---|
| `playbooks/ubuntu-setup.yml` | `os_linux` | Full `apt` upgrade (reboot if required) **and** installs common packages (`netcat-openbsd`, `curl`, `wget`). Tags: `update`, `packages`. Override `ubuntu_packages`. |
| `playbooks/ubuntu-apache2.yml` | `os_linux` (use `--limit`) | Installs Apache2 and enables/starts the `apache2` service. |
| `playbooks/ubuntu-mysql.yml` | `os_linux` (use `--limit`) | Installs MySQL server, enables/starts the `mysql` service; optional root password via `mysql_root_password` (Secrets Manager). |

```bash
# Examples
ansible-playbook playbooks/ubuntu-setup.yml -e rolling_batch=25% --check
ansible-playbook playbooks/ubuntu-setup.yml --tags update
ansible-playbook playbooks/ubuntu-setup.yml --tags packages
ansible-playbook playbooks/ubuntu-apache2.yml --limit web01,web02
ansible-playbook playbooks/ubuntu-mysql.yml -e target=role_db
```

## Amazon Linux task playbooks

Linux playbooks under `playbooks/`, equivalent to the Ubuntu set but for the
RedHat family (Amazon Linux). They default to `os_linux` and safely skip
non-RedHat hosts. Scope "selected" runs with `--limit` or `-e target=...`.

| Playbook | Default target | What it does |
|---|---|---|
| `playbooks/amazonlinux-setup.yml` | `os_linux` | Full `dnf` upgrade (reboot if `needs-restarting -r` says so) **and** installs common packages (`nmap-ncat`, `curl`, `wget`). Tags: `update`, `packages`. Override `amazonlinux_packages`. |
| `playbooks/amazonlinux-httpd.yml` | `os_linux` (use `--limit`) | Installs Apache **httpd** (the Amazon Linux name for apache2) and enables/starts the service. |
| `playbooks/amazonlinux-mysql.yml` | `os_linux` (use `--limit`) | Adds the MySQL Community repo and installs `mysql-community-server` (service `mysqld`). MariaDB alternative noted in-file. |

```bash
# Examples
ansible-playbook playbooks/amazonlinux-setup.yml -e rolling_batch=25% --check
ansible-playbook playbooks/amazonlinux-setup.yml --tags update
ansible-playbook playbooks/amazonlinux-setup.yml --tags packages
ansible-playbook playbooks/amazonlinux-httpd.yml --limit web01,web02
ansible-playbook playbooks/amazonlinux-mysql.yml -e target=role_db
```

> Both the Ubuntu and Amazon Linux sets default to `os_linux` and self-select by
> OS family, so they are safe to run estate-wide; the non-matching distro is
> skipped per host.


## Demo applications

The Service Desk rides on top of the role playbooks above. It exists to put
real, continuously changing east-west traffic on the estate rather than leaving
the service ports idle. (The ZMS microservices app was dropped, as in the Azure
lab; see below.)

### Service Desk — three tiers, `examples/web-app` and `examples/web-app-adds`

Flask + gunicorn, split across three hosts. Full detail in
[`docs/Service-Desk-Lab.md`](docs/Service-Desk-Lab.md); triage in
[`docs/Health-Check-Runbook.md`](docs/Health-Check-Runbook.md).

| Playbook | Target | What it does |
|---|---|---|
| `playbooks/servicedesk-db.yml` | `role_db` ∩ `os_linux` | Database, app account, MySQL drop-in. The account is granted from any host (`'%'`), as in the Azure lab: ZMS alone decides who reaches 3306. Skips estates with no middleware host. |
| `playbooks/servicedesk-middleware.yml` | `role_middleware` ∩ `os_linux` | Business-logic tier on **:8091**. Owns the schema, the seed and the only database credential in the estate. |
| `playbooks/servicedesk-web.yml` | `role_web` ∩ `os_linux` | Frontend tier on **:8090**. Renders HTML from the middleware over HTTP; **no** database credentials. |
| `playbooks/servicedesk-client.yml` | `role_client` ∩ `os_linux` | `sd-traffic.timer`, a real HTTP client firing every 2 min with jitter. |
| `playbooks/servicedesk-verify.yml` | `role_client` ∩ `os_linux` | End-to-end asserts, outside-in. **Run by hand** — see below. |
| `playbooks/servicedesk-app.yml` | — | Compatibility alias: imports the middleware and web plays in order. |

```
client --HTTP :8090--> web --HTTP :8091--> middleware --MySQL :3306--> db
```

Run them in that order; each step depends on the one before it. One role,
`roles/servicedesk_app`, installs the same payload on the web and middleware
hosts and `SD_TIER` in the environment file decides which Flask app `wsgi.py`
imports.

`role_middleware` comes from the EC2 tag `Role=middleware`, set by the
`middleware` host in `linux_hosts` in the Terraform repo's `examples/web-app` and
`examples/web-app-adds`. The group name is derived verbatim, so `Role=Middleware`
matches nothing.

### Choosing the distro and the AD domain (`examples/web-app-adds`)

- **Service Desk on any distro**, as in the Azure lab. `vars/servicedesk.yml`
  places each tier on `role_<tier>` ∩ `os_linux` instead of `distro_ubuntu`. The
  roles already handled every family (apt / dnf / zypper, MySQL or MariaDB,
  firewalld), but the Ubuntu pin silently left Amazon Linux, RHEL or SLES tiers
  out. The database follows the db host: Oracle MySQL on Ubuntu, MariaDB on
  Amazon Linux, RHEL and SLES. `servicedesk-web.yml` and `servicedesk-client.yml`
  now skip estates with no `role_middleware` group, as the db and middleware
  plays already did, so a Linux web or client host elsewhere is left alone.
- **AD domain from Terraform.** `web-app-adds` tags both DCs with `ADDomain` /
  `ADNetBIOS`, like `adds`; `group_vars/os_windows.yml` reads them.
- **Ubuntu 26.04 MySQL.** MySQL 8.4 no longer loads `mysql_native_password`,
  which root and `sdapp` use, so `ubuntu-mysql.yml` turns it back on (and
  restarts MySQL once) only when `mysqld --version` is Oracle MySQL 8.4.x.
  22.04 and 24.04 (MySQL 8.0) are untouched.
- **Passwords in the unit's environment file** are shell-quoted, so a password
  containing `'`, `"`, `\` or a leading or trailing space reaches gunicorn intact
  (systemd strips those from unquoted values, and the app answered 503).

### Scheduling

The deploy playbooks are listed in **both** `orchestrate.yml` and the
`LINUX_PLAYS` array in `scripts/converge.sh`, so the app self-heals on the hourly
timer. Those two lists are maintained by hand and the timer runs `converge.sh` —
a playbook added to only one of them behaves differently on a schedule than it
does by hand.

`servicedesk-verify.yml` is deliberately in neither. It ends in asserts, so
during a deliberate failure demo it would mark the `ansible-estate` unit failed
— noise rather than signal.

### Removed: ZMS microservices app

The cross-distro microservices app (`zms-app-*.yml`, `roles/zms_microservice`,
`roles/zms_app_db`, `vars/zms-app.yml`) was dropped, as it was in the Azure lab.
Hosts that already run it keep its services until they are rebuilt; nothing
converges or removes them any more.


## Flow tests (ZMS learning and enforcement)

Ported from the Azure lab. Generates every Table 5 flow from its real source host
so ZMS learns it, and later checks the enforced policy (allowed flows connect,
denied flows do not). Manual only; no timer runs it.

```bash
sudo /opt/control-repo/scripts/flow-test.sh learn    # while ZMS learns: allowed flows, 6 rounds
sudo /opt/control-repo/scripts/flow-test.sh verify   # after enforcement: allowed + denied, once
```

Details, the flow table and which flows each example estate can produce:
[`docs/Flow-Tests.md`](docs/Flow-Tests.md). The bastion flows (F5/F6) need the
Terraform side from Batch 3: SSH from the control node to the Linux bastion and a
WinRM listener on the Windows bastion (`windows_bastion_winrm`, default true).


## Automated execution (systemd timers)

The control node runs the playbooks on a schedule via systemd. Unit files are in
`systemd/`. Because systemd (and `sudo`) do not inherit your shell environment,
`AWS_REGION` / `ANSIBLE_SECRET_NAME` are supplied through an `EnvironmentFile`.

```bash
# 1. Environment file (names the secret; holds no secret material)
sudo install -m 600 systemd/estate.env.example /etc/ansible/estate.env
sudo vi /etc/ansible/estate.env          # set AWS_REGION + ANSIBLE_SECRET_NAME

# 2. Install units
sudo cp systemd/ansible-*.service systemd/ansible-*.timer /etc/systemd/system/
sudo systemctl daemon-reload

# 3. Enable the timers
sudo systemctl enable --now ansible-bootstrap.timer   # control-node self-converge (30 min)
sudo systemctl enable --now ansible-estate.timer      # estate converge via site.yml (60 min)

# Run once now / inspect
sudo systemctl start ansible-estate.service
systemctl list-timers 'ansible-*'
journalctl -u ansible-estate.service -n 50 --no-pager
```

Requirements: `ansible-core` (and `git`, AWS CLI/`boto3`) installed **system-wide**
so the unit's `PATH` finds them (or set `PATH=` in `estate.env`); the `ubuntu`
user has passwordless `sudo` (default on Ubuntu AMIs, needed for `become`); and
`/opt/control-repo` is owned by `ubuntu`.

- `ansible-bootstrap.*` runs `scripts/reconverge.sh` — git pull, refresh
  collections, re-apply `bootstrap.yml` (self-heals the control node).
- Both scripts take the run lock `/opt/control-repo/.git/zms-ansible.lock` (as in
  the Azure lab): a converge waits up to 15 minutes for it, a repo refresh skips its
  tick while a converge holds it, and `flow-test.sh` waits for it, so nothing
  rewrites the repo or its collections under a running converge.
- `ansible-estate.*` runs **`scripts/converge.sh`**, not `site.yml` and not
  `orchestrate.yml`. The runner invokes each playbook as its own
  `ansible-playbook` process so one failing role cannot abort the rest, then
  exits non-zero if anything failed. The list it walks is the `LINUX_PLAYS` /
  `WINDOWS_PLAYS` arrays inside that script — **that array, not
  `orchestrate.yml`, is what determines whether a playbook runs on a schedule.**
  Keep the two in step when you add one.

### Alternatives

- **cron** — simplest, but no logging/dependency ordering; systemd is preferred.
- **EventBridge Scheduler + SSM Run Command** — trigger the converge from AWS on
  a schedule without a persistent timer; good if the control node is ephemeral.
- **AWX / Ansible Automation Platform** — web UI, RBAC, scheduling, surveys, and
  run history if you outgrow a single control node.
- **CI/CD (GitHub Actions, GitLab CI, Jenkins)** — run `ansible-playbook` from a
  pipeline on merge to `main`; pairs well with the linting workflow already here.

## Run logs & failure alerting

Every `ansible-playbook` run appends to **`/var/log/ansible/ansible.log`**
(`log_path` in `ansible.cfg`) in addition to journald. The systemd units also run
`scripts/notify-result.sh` as an `ExecStopPost` hook, which records each converge:

- `/var/log/ansible/converge-status.log` — one line per run (`result=success/…`).
  `result=skipped exit=75` is a bootstrap tick that stood aside because an estate
  converge held the run lock: not a failure, but not a repo refresh either. A run
  of `skipped` lines with no `success` between them means the self-converge has
  not really run.
- `/var/log/ansible/converge-failures.log` — failures only; point a CloudWatch
  Logs agent or a cron alarm at this single file.

For push alerts, set `ANSIBLE_ALERT_SNS_TOPIC_ARN` in `/etc/ansible/estate.env`
(the node's IAM role needs `sns:Publish` on that topic); the hook then publishes
a message on any failed converge.

```bash
# quick health check on the control node
tail -n 5 /var/log/ansible/converge-status.log
tail -n 20 /var/log/ansible/converge-failures.log   # empty = no failures
grep -c 'failed=[1-9]' /var/log/ansible/ansible.log  # any run with a failed host
```

The control node's cloud-init (Terraform repo, `modules/ansible-control/cloud-init.yaml`)
creates `/var/log/ansible` (ubuntu-owned) at build time. It is the only control-node
cloud-init; the old copy that lived in `deploy/` here was removed because following it
dropped `ANSIBLE_ESTATE` and widened the inventory to every estate in the region.
