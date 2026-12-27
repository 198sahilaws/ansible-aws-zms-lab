# 3. The inventory: who gets configured, and how Ansible connects

There is no static host list anywhere in this repo. Every `ansible-playbook` run asks the EC2 API
which instances exist right now, keeps the ones this estate owns, and sorts them into groups by
their tags. Group variables in `inventory/group_vars/` then attach connection settings to those
groups.

> **Rule:** the tags Terraform puts on instances are the contract between the two repos, and the
> same keys are used in the Azure lab. Change a tag key or value in Terraform and the matching
> group here silently becomes empty.

---

## 3.1 `inventory/aws_ec2.yml`

### Block: plugin selection

*`inventory/aws_ec2.yml` — lines 1–6*

```yaml
---
# EC2 dynamic inventory.
# Discovers instances via the EC2-describe IAM rights granted in Document 1 and
# groups them by the standard Role / OS / Environment tags. The OS tag drives the
# Linux/Windows split that selects the connection plugin.
plugin: amazon.aws.aws_ec2
```


**What.** `plugin:` tells Ansible this file is configuration for the `amazon.aws.aws_ec2`
inventory plugin. The plugin calls `ec2:DescribeInstances` using the control node's instance role.

**Context.** The control node's IAM role (Terraform `modules/ansible-control`) grants
`ec2:DescribeInstances`, `ec2:DescribeTags` and `ec2:DescribeRegions`. Nothing else in this file
needs AWS permissions.

**Gotcha.** "Document 1" in this and five other places is a reference to an AWS infrastructure
design document that is not in either repo. It has been there since the first commit
(`04b4634`, 2026-07-02), and every mention describes what Terraform now builds: the EC2-describe
IAM rights, the security-group path, the tags, the secrets, the WinRM HTTPS listener ("§7") and the
control node's reconverge timer. Read "Document 1" as "the Terraform repo,
`terraform-aws-zms-lab`". See the glossary.

### Block: region

*`inventory/aws_ec2.yml` — lines 7–13*

```yaml
# Region: single source of truth via the AWS_REGION env var (shared with the
# playbooks and reconverge.sh); falls back to eu-west-3 if unset. The aws_ec2
# plugin templates option values, so this lookup resolves at inventory parse time.
# If you prefer not to rely on templating, delete the `regions` block entirely
# and boto3 will use AWS_REGION / AWS_DEFAULT_REGION from the environment.
regions:
  - "{{ lookup('ansible.builtin.env', 'AWS_REGION') | default('eu-west-3', true) }}"
```


**What.** The region list holds one Jinja expression: the `AWS_REGION` environment variable, or
`eu-west-3` if it is unset or empty (the `true` second argument to `default` treats empty as
unset). The plugin templates option values, so this resolves when the inventory is parsed.

**Why.** One source of truth for the region: the environment variable, which Terraform writes into
`estate.env`. `group_vars/all.yml` uses the identical expression for `aws_region`.

**Gotcha.** The fallback is hard-coded to `eu-west-3` (Paris), while the AWS lab guide now has
readers deploy in `us-east-1`. On a correctly built control node `AWS_REGION` is always set, so
the fallback never applies. In a shell without `estate.env` (plain `ubuntu` login) it does, and
the inventory then looks in the wrong region. `site.yml`'s pre-flight catches the empty result.

### Block: filters — which instances belong to this estate

*`inventory/aws_ec2.yml` — lines 14–28*

```yaml
filters:
  instance-state-name: running
  tag:ManagedBy: Terraform          # only managed instances
  # ESTATE SCOPE. ANSIBLE_ESTATE comes from /etc/ansible/estate.env, which
  # Terraform writes at control-node build time with THIS deployment's
  # Environment tag. Without it, two deployments sharing an account and region
  # each discover the other's hosts - and windows-domain-join.yml (hosts:
  # os_windows) would happily try to join the wrong estate's machines.
  #
  # The '*' fallback is deliberate: an EC2 tag filter accepts wildcards, so an
  # unset ANSIBLE_ESTATE matches any instance that HAS an Environment tag,
  # which is exactly the pre-isolation behaviour. A literal empty string would
  # match NOTHING and silently empty the inventory on an older control node
  # whose cloud-init predates this variable.
  tag:Environment: "{{ lookup('ansible.builtin.env', 'ANSIBLE_ESTATE') | default('*', true) }}"
```


**What.** EC2-side filters, applied by the API before results come back:
- only running instances;
- only instances tagged `ManagedBy=Terraform`;
- only instances whose `Environment` tag equals `ANSIBLE_ESTATE`, or any `Environment` value if the
  variable is unset (EC2 tag filters accept `*` as a wildcard).

> **Rule (estate isolation):** a control node configures only the instances of its own
> deployment. The deployment is identified by the `Environment` tag (`adds`, `webapp`, `webappad`,
> `ringfence` in the four Terraform examples).

**Why the wildcard fallback.** The comment explains it: an empty string would match nothing, so an
older control node whose cloud-init predates `ANSIBLE_ESTATE` would suddenly manage zero hosts. The
wildcard keeps the old "everything in the region" behaviour for such a node.

**Context.** `ANSIBLE_ESTATE` comes from `/etc/ansible/estate.env`, written by Terraform.
`windows-domain-join.yml` targets all of `os_windows`; without this filter it would try to join
another estate's Windows machines to this forest.

**Gotchas.**
- The wildcard is the dangerous default. Any shell that lacks `estate.env` (an `ubuntu` login, a
  cron job you add) sees **every** managed instance in the region. That is the whole reason for
  `scripts/estate-shell.sh`.
- Never put a ring-fence ring name (`prod`, `uat`, `dev`) in `Environment`. Rings use `AppEnv`
  (below). An `Environment` value that differs from `ANSIBLE_ESTATE` makes the host invisible.
- `ManagedBy` is case-sensitive: `Terraform`, capital T.

### Block: host names and addresses

*`inventory/aws_ec2.yml` — lines 29–33*

```yaml
# Prefer private IP — the control node sits inside the VPC.
hostnames:
  - private-ip-address
compose:
  ansible_host: private_ip_address
```


**What.** Each host's inventory name is its **private IP** (e.g. `10.192.30.10`), and
`ansible_host` (the address Ansible connects to) is the same private IP.

**Why.** The control node sits inside the VPC, so private addresses are always reachable and need
no DNS.

**Gotcha.** Output, `--limit` and `hostvars[...]` all use the IP, not the `Name` tag. To find which
host is which: `ansible-inventory --graph` from an estate shell, or look up the IP in the Terraform
outputs.

### Block: keyed groups — OS and Distro

*`inventory/aws_ec2.yml` — lines 34–51*

```yaml
# Build groups from tags: creates groups like 'os_linux', 'distro_amazon',
# 'role_web', 'env_prod'.
#
# ec2_tags, not tags. amazon.aws deprecated the `tags` host variable (it clashes
# with an Ansible reserved name) and will remove it "in a release after
# 2026-12-01"; a collection without it would leave every group below EMPTY.
# ec2_tags exists from amazon.aws 11.2.0, which is why requirements.yml pins
# 11.4.0. The tag KEYS are the shared contract with the Azure lab, which builds
# the same groups from azure_rm's `tags`.
keyed_groups:
  - key: ec2_tags.OS
    prefix: os
    separator: "_"
  # Distro (amazon/ubuntu) drives the Linux SSH login user via group_vars/
  # distro_*.yml — Amazon Linux logs in as ec2-user, Ubuntu as ubuntu.
  - key: ec2_tags.Distro
    prefix: distro
    separator: "_"
```


**What.** `keyed_groups` turns a tag's value into a group name: `prefix` + `separator` + value. So
`OS=linux` → group `os_linux`, `Distro=ubuntu` → `distro_ubuntu`. The plugin sanitises characters
that are not valid in group names (a hyphen becomes `_`).

**Why `ec2_tags` and not `tags`.** `tags` clashes with an Ansible reserved word, is deprecated, and
will be removed. See `requirements.yml` for the version pin this forces.

**Context.** `OS` selects the connection plugin (SSH vs WinRM) through `os_linux.yml` /
`os_windows.yml`. `Distro` selects the SSH login user through `distro_*.yml`.

### Block: keyed groups — OS version

*`inventory/aws_ec2.yml` — lines 52–58*

```yaml
  # OS major version, currently set only by the RHEL module (8/9/10) -> osver_8,
  # osver_9, osver_10. Lets a single release be targeted without splitting the
  # distro group:  --limit 'role_web:&osver_8'
  # Hosts without the tag simply do not join any osver_* group.
  - key: ec2_tags.OSVersion
    prefix: osver
    separator: "_"
```


**What.** `OSVersion=8` → `osver_8`. Terraform sets this tag only on RHEL and SLES hosts.

**Why.** It lets one OS release be targeted (`--limit 'role_web:&osver_8'`) and, more importantly,
gives RHEL 8 and SLES 15 their own groups so `osver_8.yml` / `osver_15.yml` can point them at
Python 3.11.

**Gotcha.** ⚠ **Flag (stale comment):** the comment says only the RHEL module sets `OSVersion`. The
SLES module does too (`osver_15.yml` depends on it).

### Block: keyed groups — Role and Environment

*`inventory/aws_ec2.yml` — lines 59–70*

```yaml
  # These two carry an explicit separator purely for consistency with their
  # four siblings. "_" is the plugin default, so the group names (role_web,
  # env_zms-lab) are byte-for-byte what they were before 2026-10-16 — but
  # being the only two entries without the line made it look like a deliberate
  # exception, and the obvious "fix" for a reader who assumes no separator
  # means no separator is to rename every role_* group in the repo.
  - key: ec2_tags.Role
    prefix: role
    separator: "_"
  - key: ec2_tags.Environment
    prefix: env
    separator: "_"
```


**What.** `Role=web` → `role_web`; `Environment=webapp` → `env_webapp`. `Role=ansible-control`
becomes `role_ansible_control`.

**Why the explicit separator.** It is the default anyway. The comment says it was added (in
`b2553b9`) only so these two entries do not look like a deliberate exception that someone might
"fix".

**Gotcha.** Because the inventory already filters on one `Environment` value, `env_<estate>` always
contains every host. It is not useful for targeting.

### Block: keyed groups — AppEnv (rings)

*`inventory/aws_ec2.yml` — lines 71–86*

```yaml
  # APPLICATION ENVIRONMENT RING -> appenv_prod, appenv_uat, appenv_dev.
  #
  # A SECOND environment axis, and the distinction matters. `Environment` above
  # is the ESTATE's identity — it is the tag this inventory FILTERS on, so every
  # host the control node can see already shares one value and env_* is a group
  # of everything. `AppEnv` is the application ring WITHIN an estate, set only by
  # examples/multi-environment-ring-fencing. Reusing `Environment` for the
  # rings would have made the filter above match nothing at all.
  #
  # Hosts without the tag (every other deployment) simply join no appenv_* group,
  # so this entry is inert everywhere else. Where it does apply:
  #     --limit 'role_web:&appenv_prod'     one ring's web tier
  #     --limit 'appenv_dev'                one whole ring
  - key: ec2_tags.AppEnv
    prefix: appenv
    separator: "_"
```


**What.** `AppEnv=prod` → `appenv_prod`. Only the `multi-environment-ring-fencing` Terraform
example sets `AppEnv` (shared hosts get `AppEnv=shared`).

**Why a second axis.** `Environment` is the estate's identity and the inventory filter. The rings
are environments *inside* one estate. Reusing `Environment` for them would make the filter match
nothing.

**Gotcha.** In every other example no host has `AppEnv`, so no `appenv_*` group exists and the
entry is inert.

---

## 3.2 `inventory/group_vars/`

Files here are named after inventory groups. Ansible loads `<group>.yml` for every host in that
group. All the keyed groups are children of `all` at the same depth, and Ansible merges same-depth
groups in **alphabetical order of group name**, the later one winning, unless
`ansible_group_priority` says otherwise. So `os_linux` would beat `distro_amazon` (o after d) for
any variable both define. That is exactly the bug rule R2 exists to prevent.

### `all.yml`

#### Block: SSH key path

*`inventory/group_vars/all.yml` — lines 1–7*

```yaml
---
# Variables applied to every host in the estate.

# Path where the Ansible SSH private key is written. bootstrap.yml writes it here
# from the consolidated credentials secret (see ansible_credentials below).
# The Terraform keypair is RSA, so use a distro-neutral filename (not *_ed25519).
ansible_ssh_private_key_file: /etc/ansible/keys/ansible_rsa
```


**What.** Every host gets `ansible_ssh_private_key_file`, the key the SSH connection uses.

**Context.** `bootstrap.yml` writes this file from the consolidated secret. `converge.sh` waits for
it to exist before converging. Windows hosts also receive the variable; WinRM ignores it.

#### Block: region

*`inventory/group_vars/all.yml` — lines 9–12*

```yaml
# AWS region used by amazon.aws lookups (e.g. aws_secret) and the dynamic
# inventory. Single source of truth: set the AWS_REGION env var to override;
# defaults to eu-west-3. Override per environment in env_*.yml if needed.
aws_region: "{{ lookup('ansible.builtin.env', 'AWS_REGION') | default('eu-west-3', true) }}"
```


**What.** `aws_region` for the `aws_secret` lookups. Same expression and fallback as the inventory
(§3.1).

**Gotcha.** The comment suggests overriding it in `env_*.yml`. No such file exists, and since
`env_*` contains every host of the estate, it would be the same as setting it here.

#### Block: secret name

*`inventory/group_vars/all.yml` — lines 14–25*

```yaml
# --- Consolidated Ansible credentials secret ------------------------------
# Terraform (module.secrets) creates ONE secret per deployment, named
# <base>/ansible-credentials-<suffix>, holding a single JSON document:
#   { "ssh_private_key": "<PEM>", "winrm_username": "...", "winrm_password": "...",
#     "dsrm_password": "...", "domain_join_username": "...", ... }
#
# The dynamic name is handed to the control node by its cloud-init as the
# ANSIBLE_SECRET_NAME environment variable (Terraform and Ansible run on
# different machines, so the name crosses via the environment, not a file). A
# higher-precedence `ansible_secret_name` var (also injected by cloud-init into
# the vars file) overrides the env-var line below if present.
ansible_secret_name: "{{ lookup('ansible.builtin.env', 'ANSIBLE_SECRET_NAME') | default('', true) }}"
```


**What.** `ansible_secret_name` is the Secrets Manager secret holding every credential, taken from
the `ANSIBLE_SECRET_NAME` environment variable.

**Why.** Terraform and Ansible run on different machines, so the name (which has a random suffix)
travels through the environment: Terraform → cloud-init → `estate.env` → systemd → here.

**Gotcha.** ⚠ **Flag (stale comment):** "also injected by cloud-init into the vars file". The
current cloud-init writes only `estate.env`; there is no vars file. The environment variable is the
only source.

#### Block: why there is no `ansible_credentials` variable

*`inventory/group_vars/all.yml` — lines 27–34*

```yaml
# NOTE: the decrypted secret is deliberately NOT bound to a global variable here.
# A single broadly-scoped `ansible_credentials` dict would put the SSH private key
# and every password in scope for every play (and one stray `debug: var=...` or
# `-vvv` dump would leak all of them). Instead each play resolves ONLY the field
# it needs, inline and at the point of use, e.g.:
#   "{{ (lookup('amazon.aws.aws_secret', ansible_secret_name, region=aws_region)
#        | from_json).winrm_password }}"
# See group_vars/os_windows.yml and the playbooks/*.yml vars blocks.
```


**What.** A comment-only block: rule R3.

**Why.** A dictionary holding the whole secret would be in scope for every play; one stray
`debug: var=...` or a `-vvv` run would print the SSH private key and every password. Field-scoped
lookups expose only the one value a task needs.

**Gotcha.** Each lookup is a Secrets Manager API call. That costs a little and is accepted.

### `os_linux.yml`

#### Block: connection settings

*`inventory/group_vars/os_linux.yml` — lines 1–5*

```yaml
---
# Connection settings for the Linux estate (group 'os_linux', keyed off tag OS).
ansible_connection: ssh
ansible_become: true
ansible_become_method: sudo
```


**What.** SSH, with `sudo` escalation, for every host tagged `OS=linux`.

#### Block: why `ansible_user` is not here

*`inventory/group_vars/os_linux.yml` — lines 7–20*

```yaml
# The login user is set PER DISTRO, in inventory/group_vars/distro_amazon.yml
# (ec2-user) and distro_ubuntu.yml (ubuntu). It is deliberately NOT set here:
# defining ansible_user in os_linux too would create a same-level group-var
# conflict that ansible_group_priority does not reliably resolve on ansible-core
# 2.21 (os_linux was winning and every Linux host connected as 'ubuntu', so the
# Amazon Linux hosts failed with publickey). With ansible_user defined ONLY in
# the distro groups, the correct user always wins — no priority needed.
#
# The ONE Linux host with no Distro tag is the Ansible control node (Role=
# ansible-control, OS=linux -- the same tags as in the Azure lab). It joins
# os_linux, so site.yml's baseline converges it too, connecting to itself over
# SSH by private IP. Its login user is set in group_vars/role_ansible_control.yml,
# not here: a fallback in os_linux would collide with the distro groups as
# described above.
```


**What.** Comment-only: rule R2.

**Why.** `os_linux` and `distro_amazon` are both top-level groups. When both set `ansible_user`,
the winner is not reliably controlled by `ansible_group_priority` on ansible-core 2.21. `os_linux`
won, every Linux host connected as `ubuntu`, and the Amazon Linux hosts failed with `publickey`.
Defining the user only in the distro groups removes the conflict.

**Context.** The control node has `OS=linux` but no `Distro` tag, so it joins `os_linux` (and gets
the baseline, over SSH to itself) while its user comes from `role_ansible_control.yml`.

**Gotcha.** ⚠ **Flag (stale comment):** it names only `distro_amazon.yml` and `distro_ubuntu.yml`.
`distro_rhel.yml` and `distro_sles.yml` follow the same pattern.

#### Block: optional bastion hop

*`inventory/group_vars/os_linux.yml` — lines 22–29*

```yaml
# --- Private subnets / bastion (optional) ---------------------------------
# If the control node cannot route directly to managed hosts, tunnel SSH
# through a bastion by uncommenting the following and setting bastion_host.
# In the Document 1 topology (control node inside the VPC, 'managed' SG
# allowing its SG) this is NOT needed — direct private addressing works.
#
# ansible_ssh_common_args: >-
#   -o ProxyCommand="ssh -W %h:%p -q ubuntu@{{ bastion_host }}"
```


**What.** A commented-out `ProxyCommand` that would tunnel SSH through a bastion.

**Why.** Not needed, because the control node is in the VPC and the workload security groups
admit it. ⚠ **Flag (inactive code):** this is documentation, not configuration.

### `os_windows.yml`

#### Block: WinRM connection

*`inventory/group_vars/os_windows.yml` — lines 1–10*

```yaml
---
# Connection settings for the Windows estate (group 'os_windows', keyed off tag OS).
ansible_connection: winrm
ansible_port: 5986                # HTTPS listener from Document 1 §7
ansible_winrm_transport: ntlm     # 'kerberos' if domain-joined; see §6
# Terraform stands up a self-signed WinRM listener and we connect by private IP,
# so cert validation must be 'ignore' for this lab. Use 'validate' with a
# trusted/ACM-issued cert (and connect by the matching DNS name) in production.
ansible_winrm_server_cert_validation: ignore
ansible_winrm_message_encryption: auto           # encrypt payload over NTLM/HTTP
```


**What.** Windows hosts are reached over WinRM on HTTPS port 5986 with NTLM authentication. The
self-signed certificate is not validated. `message_encryption: auto` encrypts the payload when the
transport supports it.

**Why.** Terraform's first-boot user-data creates a self-signed HTTPS listener, and the control node
connects by IP, so no certificate could validate. NTLM works before and after the hosts join the
domain.

**Gotcha.** "see §6" and "Document 1 §7" point to sections of that missing design document (see
the glossary). The listener itself is created by the Windows first-boot user-data in Terraform's
`modules/compute-windows`.

#### Block: no `become` on Windows

*`inventory/group_vars/os_windows.yml` — lines 12–17*

```yaml
# ansible.cfg enables become globally with method 'sudo' (correct for Linux). That
# is invalid on Windows — the exec wrapper rejects sudo ("set the become method to
# runas"). Our win_* tasks connect as an administrator and need no escalation, so
# turn become OFF for the Windows estate. (Set ansible_become_method: runas only if
# a specific task truly needs to elevate a non-admin.)
ansible_become: false
```


**What.** Turns off the global `become` from `ansible.cfg` for Windows.

**Why.** `sudo` is invalid on Windows and the account Ansible uses is already an administrator.

#### Block: WinRM credentials

*`inventory/group_vars/os_windows.yml` — lines 19–24*

```yaml
# Credentials come from the single consolidated secret, resolved field-scoped and
# inline (not via a global bundle var — see the note in group_vars/all.yml).
# Nothing sensitive is stored in Git; ansible_password is automatically scrubbed
# from Ansible output/logs.
ansible_user: "{{ (lookup('amazon.aws.aws_secret', ansible_secret_name, region=aws_region) | from_json).winrm_username }}"
ansible_password: "{{ (lookup('amazon.aws.aws_secret', ansible_secret_name, region=aws_region) | from_json).winrm_password }}"
```


**What.** `ansible_user` / `ansible_password` are each a separate lookup of one field of the
consolidated secret, parsed with `from_json`.

**Why.** Rule R3. Ansible scrubs `ansible_password` from its output.

**Context.** These lookups are evaluated lazily, every time a connection needs them. If the secret
name is wrong, every Windows host fails at connect time with a lookup error, not "unreachable".

#### Block: AD domain name from tags

*`inventory/group_vars/os_windows.yml` — lines 26–53*

```yaml
# The AD forest the windows-adds, -adc, -rodc and -domain-join plays build or
# join. Terraform publishes it as the EC2 tags ADDomain / ADNetBIOS where the
# deployment sets publish_ad_domain (examples/adds and examples/web-app-adds,
# from their ad_domain_name variable, default safemarch.local). Without the tags
# (an instance built outside these deployments) the plays fall back to
# safemarch.local / SAFEMARCH, the same default as Terraform and the Azure lab
# (zms-azure-ansible-lab). This lab built alcor.co.in before; an estate that
# still runs that forest gets it from its ADDomain tag.
#
# Defined here, not as play vars: play vars outrank inventory variables, so a
# play-level `ad_domain_name: safemarch.local` would always win over the tag.
# Override for a single run with -e ad_domain_name=... (extra vars win).
#
# The tag dict is read from ec2_tags (amazon.aws >= 11.2, pinned in
# requirements.yml; inventory/aws_ec2.yml builds its groups from it too), with
# the deprecated `tags` host variable as a fallback for an older collection.
#
# NetBIOS: the ADNetBIOS tag, else the first DNS label upper-cased and cut to
# 15 characters with any trailing hyphen dropped -- the same rule Terraform
# uses when it fills the tag, so safemarch.local still gives SAFEMARCH.
ad_domain_name: >-
  {{ (hostvars[inventory_hostname]['ec2_tags']
      | default(hostvars[inventory_hostname]['tags'] | default({}, true), true))['ADDomain']
     | default('safemarch.local', true) }}
ad_domain_netbios: >-
  {{ (hostvars[inventory_hostname]['ec2_tags']
      | default(hostvars[inventory_hostname]['tags'] | default({}, true), true))['ADNetBIOS']
     | default(ad_domain_name.split('.')[0][:15] | upper | regex_replace('-+$', ''), true) }}
```


**What.** `ad_domain_name` reads this host's `ADDomain` tag (from `ec2_tags`, falling back to the
deprecated `tags`), defaulting to `safemarch.local`. `ad_domain_netbios` reads `ADNetBIOS`, or
derives it: first label of the domain, upper-cased, cut to 15 characters, trailing hyphens removed.

> **Rule:** the default AD forest is `safemarch.local` / `SAFEMARCH`, the same as Terraform and the
> Azure lab. NetBIOS names are at most 15 characters. An estate still running the older
> `alcor.co.in` forest keeps it because its `ADDomain` tag says so.

**Why here and not in the plays.** Play `vars:` outrank inventory variables. A play-level default
would always beat the tag. Group vars lose to play vars but beat role defaults, which is the order
wanted. `-e ad_domain_name=...` still overrides everything for one run.

**Context.** Terraform sets the tags when `publish_ad_domain` is on (the `adds` and `web-app-adds`
examples). The NetBIOS derivation must match Terraform's own rule or the two sides would disagree.

**Gotcha.** The value is per host (it reads `hostvars[inventory_hostname]`). Every Windows host of
one estate carries the same tags, so in practice it is one value, but a host built outside
Terraform with no tag silently gets `safemarch.local` even if the rest of the estate runs another
forest.

#### Block: DNS forwarders

*`inventory/group_vars/os_windows.yml` — lines 55–60*

```yaml
# DNS forwarders that every domain controller sets after promotion
# (playbooks/tasks/aws-dns-forwarder.yml). 169.254.169.253 is the Route 53
# Resolver (Nitro instances). Empty list = root hints only. The Azure lab sets
# 168.63.129.16, its platform resolver, here.
ad_dns_forwarders:
  - 169.254.169.253
```


**What.** After promotion, each domain controller forwards non-AD DNS queries to
`169.254.169.253`, the VPC's Route 53 Resolver.

**Why.** Domain-joined hosts use the DC for DNS, so the DC must be able to resolve the internet
(package installs, Windows Update). The Azure lab uses its platform resolver, `168.63.129.16`.

#### Block: literal backslash

*`inventory/group_vars/os_windows.yml` — lines 62–64*

```yaml
# A literal backslash for building NETBIOS\user in templates (a bare "\\"
# inside a Jinja expression in YAML is easy to get wrong). Same as the Azure lab.
ad_backslash: "\\"
```


**What.** A variable that holds one backslash.

**Why.** Domain credentials are built as `NETBIOS\user`. Writing a literal backslash inside Jinja
inside YAML is easy to get wrong, so templates write `{{ ad_domain_netbios }}{{ ad_backslash }}{{ user }}`.

> **Rule:** credentials go to WinRM as `NETBIOS\user`. A UPN (`user@domain`) fails with error 1312
> and a bare name with 1323.

### `distro_amazon.yml`, `distro_ubuntu.yml`

*`inventory/group_vars/distro_amazon.yml` — whole file, 7 lines*

```yaml
---
# Login user for Amazon Linux hosts (inventory group distro_amazon, keyed off the
# Distro tag Terraform sets). Amazon Linux has no 'ubuntu' account — the login is
# 'ec2-user'. ansible_user is set directly here (and NOT in os_linux.yml), so this
# is the only group defining it for Amazon hosts and it always wins, with no
# reliance on ansible_group_priority.
ansible_user: ec2-user
```


*`inventory/group_vars/distro_ubuntu.yml` — whole file, 6 lines*

```yaml
---
# Login user for Ubuntu hosts (inventory group distro_ubuntu, keyed off the Distro
# tag Terraform sets). ansible_user is set directly here (and NOT in os_linux.yml)
# so the Distro group is the single source of truth for the login user across a
# mixed estate — no reliance on ansible_group_priority.
ansible_user: ubuntu
```


**What.** The SSH login user per distribution: `ec2-user` on Amazon Linux, `ubuntu` on Ubuntu.

**Why.** Each AMI has one default account with the EC2 key pair installed. Rule R2.

### `distro_rhel.yml`

#### Block: login user

*`inventory/group_vars/distro_rhel.yml` — lines 1–12*

```yaml
---
# Connection settings for RHEL hosts (inventory group distro_rhel, keyed off the
# Distro tag Terraform sets). Covers RHEL 8, 9 and 10 — one group for all major
# versions, because dnf / httpd / mariadb / samba behave the same across them.
#
# ansible_user is set directly here (and NOT in os_linux.yml) so the Distro group
# is the single source of truth for the login user across the mixed estate — the
# same pattern as distro_amazon / distro_ubuntu / distro_sles, with no reliance on
# ansible_group_priority.
#
# Red Hat cloud images use 'ec2-user'.
ansible_user: ec2-user
```


**What.** RHEL 8, 9 and 10 share one group and log in as `ec2-user`.

#### Block: package overrides

*`inventory/group_vars/distro_rhel.yml` — lines 14–39*

```yaml
# --- Base-repo-safe package overrides ---------------------------------------
# The baseline role defaults to [htop, curl, vim], but on RHEL:
#   * `htop` is NOT in base/AppStream — it ships in EPEL, which is not enabled
#     on a stock RHEL AMI. Installing it fails the baseline on every converge.
#   * plain `vim` is not a package name on RHEL; the editor is `vim-enhanced`
#     (only `vim-minimal` is preinstalled).
# Amazon Linux 2023 does carry htop and resolves `vim`, which is why
# distro_amazon.yml needs no override even though it shares os_family=RedHat.
#
# These group_vars override the role defaults (role defaults are the lowest
# precedence). `curl` is safe here because the baseline RedHat branch passes
# allowerasing, which resolves the curl / curl-minimal conflict on RHEL 9+.
#
# To use the role defaults instead, enable EPEL on these hosts first:
#   dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-$(rpm -E %rhel).noarch.rpm
baseline_linux_packages:
  - curl
  - vim-enhanced
  # chrony is listed explicitly because the baseline role only STARTS chronyd —
  # it never installs it. RHEL AMIs normally ship chrony, but relying on that is
  # the same unstated assumption that would break on a minimal image. The package
  # task runs before the service task, so ordering is guaranteed.
  - chrony

# Same reason: site.yml installs `linux_baseline_package | default('htop')`.
linux_baseline_package: curl
```


**What.** Replaces the baseline role's package list (`htop`, `curl`, `vim`) with `curl`,
`vim-enhanced`, `chrony`, and sets `linux_baseline_package` (used by `site.yml`) to `curl`.

**Why.** `htop` is only in EPEL, which a stock RHEL AMI does not enable, and `vim` is not a package
name on RHEL. Without the override the baseline fails on every converge. `chrony` is listed because
the baseline role starts `chronyd` but never installs it.

**Context.** Group vars beat role defaults, so this wins over `roles/baseline/defaults/main.yml`.

#### Block: notes on version logic

*`inventory/group_vars/distro_rhel.yml` — lines 41–53*

```yaml
# NOTE ON VERSION-SPECIFIC LOGIC
# RHEL hosts are also placed in an osver_<major> group (osver_8 / osver_9 /
# osver_10) from the OSVersion tag, so a specific release can be targeted:
#   ansible-playbook playbooks/rhel-httpd.yml --limit 'role_web:&osver_8'
# Inside a task, prefer the fact over the group:
#   when: ansible_facts['distribution_major_version'] | int >= 9
# The fact reflects what is actually installed; the tag reflects what Terraform
# intended, and the two can diverge after an in-place upgrade.
#
# RHEL shares os_family == "RedHat" with Amazon Linux, so the baseline role, the
# fileshare playbook and the client playbook already handle these hosts through
# their existing RedHat branches — including the `allowerasing: true` that works
# around the curl / curl-minimal conflict present on RHEL 9+ as well as AL2023.
```


**What.** Comment-only advice: use the `distribution_major_version` fact inside tasks rather than
the `osver_*` group, because the fact reflects what is installed and the tag only reflects what
Terraform intended.

### `distro_sles.yml`

*`inventory/group_vars/distro_sles.yml` — lines 1–11*

```yaml
---
# Connection + package settings for SLES 15 hosts (inventory group distro_sles,
# keyed off the Distro tag Terraform sets).
#
# ansible_user is set directly here (and NOT in os_linux.yml) so the Distro group
# is the single source of truth for the login user across the mixed estate — the
# same pattern as distro_amazon / distro_ubuntu, with no reliance on
# ansible_group_priority.
#
# SUSE public-cloud images use 'ec2-user'; there is no 'sles' account.
ansible_user: ec2-user
```


*`inventory/group_vars/distro_sles.yml` — lines 13–25*

```yaml
# COVERS BOTH RELEASES: SLES 15 SP7 and SLES 16 share this group, because zypper,
# apache2, mariadb and samba behave the same on both. Hosts are additionally
# placed in osver_15 / osver_16 (from the OSVersion tag) so a single release can
# be targeted:
#   ansible-playbook playbooks/sles-apache2.yml --limit 'role_web:&osver_16'
# Inside a task prefer the fact over the group — it reflects what is installed
# rather than what Terraform intended:
#   when: ansible_facts['distribution_major_version'] | int >= 16
#
# KNOWN DIFFERENCE — SELinux. SLES 15 uses AppArmor; SLES 16 ships SELinux
# enforcing by default. That does not affect apache2 or mariadb on default
# paths, but a Samba share outside the standard directories needs an SELinux
# context on SLES 16 (as on RHEL). See the note in playbooks/linux-fileshare.yml.
```


*`inventory/group_vars/distro_sles.yml` — lines 27–47*

```yaml
# --- Base-repo-safe package overrides ---------------------------------------
# The baseline role defaults to [htop, curl, vim], but on SLES 15 `htop` is NOT
# in the base product — it ships in the SUSE Package Hub extension, which is not
# enabled by default. Installing it would fail the baseline on every converge.
#
# These group_vars override the role defaults (role defaults are the lowest
# precedence), keeping the SLES baseline to packages present in the base product.
# If you enable Package Hub on these hosts you can drop these overrides:
#   SUSEConnect --product PackageHub/15.7/x86_64
baseline_linux_packages:
  - curl
  - vim
  # chrony is listed explicitly because the baseline role only STARTS the
  # chronyd service — it never installs it. That is safe on the Ubuntu and
  # Amazon Linux AMIs (which ship chrony), but must not be assumed here: a
  # missing unit fails the task with "Could not find the requested service".
  # The package task runs before the service task, so this guarantees ordering.
  - chrony

# Same reason: site.yml installs `linux_baseline_package | default('htop')`.
linux_baseline_package: curl
```


**What.** Same pattern as RHEL: `ec2-user`, and a package list without `htop` (it lives in SUSE
Package Hub, not enabled by default), plus `chrony`.

**Why.** Same reasons. The SELinux note records a real difference: SLES 16 enforces SELinux, SLES
15 uses AppArmor, which matters for a Samba share outside default paths.

### `osver_8.yml`, `osver_15.yml`

*`inventory/group_vars/osver_8.yml` — whole file, 23 lines*

```yaml
---
# RHEL 8 ONLY (inventory group osver_8, keyed off the OSVersion tag).
#
# WHY THIS FILE EXISTS
# RHEL 8's system interpreter is Python 3.6 (/usr/bin/python3, and
# /usr/libexec/platform-python). Modern ansible-core dropped support for Python
# 3.6 on MANAGED NODES — the control node runs ansible-core 2.21, which needs
# 3.8+ on the target. Left alone, every task against a RHEL 8 host fails before
# it starts, including fact gathering.
#
# RHEL 9 (python 3.9) and RHEL 10 (python 3.12) are unaffected, which is why this
# is scoped to osver_8 rather than distro_rhel.
#
# The interpreter below is installed by playbooks/rhel8-python-bootstrap.yml,
# which uses `raw` (the only module that needs no Python on the target) and runs
# FIRST in orchestrate.yml / converge.sh. Pointing at it here before it exists is
# safe: raw ignores ansible_python_interpreter.
ansible_python_interpreter: /usr/bin/python3.11

# NOTE: ansible.cfg sets interpreter_python = auto_silent, whose discovery list
# would find python3.11 on its own ONCE INSTALLED. The explicit setting is kept
# so the choice is visible and cannot silently fall back to 3.6 if discovery
# ordering changes.
```


*`inventory/group_vars/osver_15.yml` — whole file, 14 lines*

```yaml
---
# SLES 15 ONLY (inventory group osver_15, keyed off the OSVersion tag that
# modules/compute-sles sets; no other distro in this lab uses version "15").
# Same file as in the Azure lab (zms-azure-ansible-lab).
#
# Same reason as osver_8.yml: SLES 15's system interpreter is Python 3.6, which
# the control node's ansible-core cannot use on a managed node, so every task,
# fact gathering included, would fail. SLES 16 (python 3.13) is unaffected.
#
# The interpreter below is installed by the SLES 15 play in
# playbooks/rhel8-python-bootstrap.yml, which uses `raw` and runs FIRST in
# orchestrate.yml / converge.sh. Pointing at it before it exists is safe: raw
# ignores ansible_python_interpreter.
ansible_python_interpreter: /usr/bin/python3.11
```


**What.** Point Ansible at `/usr/bin/python3.11` on RHEL 8 and SLES 15.

**Why.** Both ship Python 3.6 as the system interpreter, which the control node's ansible-core
(2.21) no longer supports on managed nodes. Even fact gathering fails. RHEL 9/10 and SLES 16 ship
newer Pythons and are untouched.

**Context.** `playbooks/rhel8-python-bootstrap.yml` installs Python 3.11 with the `raw` module
(which needs no Python) and runs first in every converge (§4). Pointing at the interpreter before
it exists is safe because `raw` ignores `ansible_python_interpreter`.

**Gotchas.**
- The comments disagree on the exact minimum (3.8+ here, 3.9 in the bootstrap playbook). It does
  not matter, since 3.11 satisfies both. *Exact floor: needs confirmation against the ansible-core
  2.21 support matrix.*
- Modules that need OS bindings only built for the system Python (firewalld, SELinux) may fail
  under 3.11 on these hosts. This is recorded as possible but not verified on a live host.

### `role_ansible_control.yml`

*`inventory/group_vars/role_ansible_control.yml` — whole file, 17 lines*

```yaml
---
# Login user for the Ansible control node (group role_ansible_control, from
# the Role=ansible-control tag; the inventory plugin turns the hyphen into an
# underscore). Same file as in the Azure lab (zms-azure-ansible-lab).
#
# The control node is tagged OS=linux but has no Distro tag, so it joins
# os_linux (site.yml's Linux baseline converges it, over SSH to its own private
# IP with the estate key) while no distro_*.yml sets its ansible_user. Without
# this file ssh would use whichever account ran Ansible: ubuntu under the
# systemd timers (fine), but root under sudo, e.g.
# `sudo scripts/collect-debug.sh`, which then fails with
# 'Please login as the user "ubuntu" rather than the user "root"'.
#
# Must equal the control node's login user in Terraform (modules/ansible-control
# launches the Ubuntu AMI, whose user is ubuntu), and the User= of the
# ansible-*.service units.
ansible_user: ubuntu
```


**What.** The control node logs in to itself as `ubuntu`.

**Why.** The control node has no `Distro` tag, so no distro file sets its user. Under the timers
that does not matter (Ansible runs as `ubuntu`), but under `sudo` SSH would try `root`, and Ubuntu
images refuse root logins with "Please login as the user ubuntu".

> **Rule:** this value, the Terraform control-node AMI's login user, and `User=` in the systemd
> units must all be `ubuntu`.
