# 1. The big picture

## 1.1 What this lab is for

The ZMS AWS lab is a deliberately small imitation of an enterprise estate: Windows domain
controllers, Windows and Linux member servers, a three-tier web application (the Service Desk) and
client machines that generate traffic between them. It exists so that **Zscaler Microsegmentation
(ZMS)** has realistic east-west traffic to learn from and enforce on, and so that Zscaler GTM teams
can follow a lab guide against it. A sister lab on Azure is kept in design parity, down to using
exactly the same EC2/VM tags. Many comments say "Same as the Azure lab"; that is the reason.

> **Rule:** realism comes from protocol diversity per host, not host count. A typical example
> deploys 6–8 instances, and the three-ring fence 14. Traffic must come from real clients, never
> packet generators, because a microsegmentation agent attributes each flow to the process that
> opened it.

Two repositories build the lab:

| Repo | Job | Runs where |
|---|---|---|
| `terraform-aws-zms-lab` | Creates the VPC, instances, tags, secrets, and the **control node**. Writes the control node's cloud-init. | Your workstation |
| `ansible-aws-zms-lab` (this repo) | Configures every instance, continuously. | **On the control node**, cloned to `/opt/control-repo` |

This repo is **push-based**: one Ubuntu control node inside the VPC connects out to every managed
host over SSH (Linux) or WinRM (Windows). Nothing runs Ansible on the managed hosts themselves.

## 1.2 The life of a converge, from first boot

```mermaid
sequenceDiagram
    autonumber
    participant TF as Terraform (workstation)
    participant CI as cloud-init (control node)
    participant BT as ansible-bootstrap.timer
    participant RC as reconverge.sh → bootstrap.yml
    participant ET as ansible-estate.timer
    participant CV as converge.sh
    participant SM as Secrets Manager
    participant EC2 as EC2 API
    participant H as Managed hosts

    TF->>CI: user_data: estate.env, timer drop-ins, repo URL
    CI->>CI: install ansible, pinned boto3, clone repo, galaxy install
    CI->>BT: enable both timers
    Note over BT: OnBootSec=2min
    BT->>RC: start ansible-bootstrap.service
    RC->>RC: take lock, git fetch + reset --hard
    RC->>SM: read consolidated secret
    RC->>RC: write /etc/ansible/keys/ansible_rsa, galaxy install
    Note over ET: OnBootSec=10min
    ET->>CV: start ansible-estate.service
    CV->>CV: wait for SSH key, take lock
    loop each of 24 playbooks, own process
        CV->>EC2: aws_ec2 inventory (ManagedBy + Environment filter)
        CV->>SM: field-scoped secret lookups
        CV->>H: SSH / WinRM
    end
    CV-->>ET: exit 0, or 1 if any playbook failed
    Note over BT,ET: repeat every N/2 and N minutes (reconverge_minutes, default 60)
```

In words:

1. **Terraform** builds the control node with a cloud-init that writes `/etc/ansible/estate.env`
   (region, secret name, estate tag), installs Ansible, clones this repo, installs the collections,
   copies `systemd/*` into place and enables two timers. Pass 2 covers this.
2. **`ansible-bootstrap.timer`** (2 min after boot, then every N/2 minutes) runs
   `scripts/reconverge.sh`. That script hard-resets the repo to `origin/<branch>` and runs
   `bootstrap.yml`, which writes the SSH private key out of Secrets Manager and refreshes the
   collections.
3. **`ansible-estate.timer`** (10 min after boot, then every N minutes) runs `scripts/converge.sh`.
   That script waits for the key, takes a lock, then runs **each playbook as its own
   `ansible-playbook` process**, in dependency order: interpreter bootstrap → baseline → Linux
   services → Service Desk → Windows AD chain.
4. Every `ansible-playbook` process discovers hosts live from the **EC2 API** through the
   `aws_ec2` inventory plugin, and groups them by their tags.
5. `notify-result.sh` records each run's result in `/var/log/ansible/`.

## 1.3 The load-bearing rules

These come up again and again in the files that follow. Break one and something specific fails.

| # | Rule | What breaks if you ignore it | Where enforced |
|---|---|---|---|
| R1 | Every service play targets **Role ∩ OS/Distro**, e.g. `role_web:&distro_ubuntu`, never a bare role group. | Role groups span both operating systems, so Apache would be sent to Windows. | Each playbook's `hosts:` |
| R2 | `ansible_user` is set **only** in `distro_*.yml` and `role_ansible_control.yml`. | Two same-depth groups defining it fight; Amazon Linux hosts logged in as `ubuntu` and failed. | `inventory/group_vars/` |
| R3 | Secrets are read **field by field, inline, at point of use**. Never bind the whole secret to one variable. | One `debug` or `-vvv` would print the SSH key and every password. | `group_vars/all.yml`, every play |
| R4 | The scheduled converge must be **fast, idempotent and reboot-free**. Upgrades and reboots are manual. | A slow upgrade that timed out meant web and db never got installed. | `orchestrate.yml` header, `converge.sh` |
| R5 | A new scheduled playbook goes in **both** `orchestrate.yml` and `scripts/converge.sh`. | Added only to `orchestrate.yml`, it never runs on the timer. | By hand. Nothing checks this. |
| R6 | **Linux before Windows.** | A WinRM or AD problem would stop the Linux services converging. | Both run lists |
| R7 | One Ansible run at a time on the control node. | A repo reset or collection upgrade halfway through an hour-long converge. | `.git/zms-ansible.lock` |
| R8 | The inventory is scoped to **one estate** by the `Environment` tag. | Two deployments in one account and region configure each other's hosts. | `ANSIBLE_ESTATE` → `aws_ec2.yml` |
| R9 | Hand edits on the control node are **erased** at the next bootstrap tick. | Your debugging change disappears. Commit and push instead. | `reconverge.sh` |

## 1.4 Where things live on the control node

| Path | Owner / mode | Written by | Used by |
|---|---|---|---|
| `/opt/control-repo` | ubuntu | cloud-init clone, `reconverge.sh` | everything |
| `/etc/ansible/estate.env` | root:root 0640 | cloud-init (from Terraform) | systemd `EnvironmentFile=`, `estate-shell.sh` |
| `/etc/ansible/keys/ansible_rsa` | ubuntu 0600 | `bootstrap.yml` | SSH to Linux hosts |
| `/var/tmp/ansible_facts/` | ubuntu | Ansible fact cache | every play |
| `/var/log/ansible/ansible.log` | ubuntu | Ansible `log_path` | humans |
| `/var/log/ansible/converge-status.log`, `converge-failures.log` | ubuntu | `notify-result.sh` | humans, alarms |
| `/opt/control-repo/.git/zms-ansible.lock` | ubuntu | `converge.sh`, `reconverge.sh` | `flow-test.sh`, `flow-preflight.yml` |
| `/etc/systemd/system/ansible-*.timer.d/10-terraform-cadence.conf` | root 0644 | cloud-init | systemd (overrides the repo's timer intervals) |

## 1.5 Three ways to run Ansible, and which to use

| You want | Run | Why not the others |
|---|---|---|
| What the timer does, by hand | `sudo /opt/control-repo/scripts/estate-shell.sh scripts/converge.sh` (add `--linux` or `--windows`) | Plain `./converge.sh` as `ubuntu` cannot read `estate.env`, so the inventory widens to every estate in the account. |
| One playbook | `sudo /opt/control-repo/scripts/estate-shell.sh ansible-playbook playbooks/<x>.yml` | Same reason. |
| The whole chain in one process | `ansible-playbook orchestrate.yml` from an estate shell | It works, but one play whose hosts all fail stops everything after it. That is why `converge.sh` exists. |
