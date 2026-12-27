# Onboarding walkthrough: the Ansible run engine

**Repo:** `ansible-aws-zms-lab` · **Documented at commit:** `9dd0b5b` (2026-12-24), plus the
UTC timezone change of 2026-12-27 in `roles/baseline/defaults/main.yml` · **Pass 1 of several**

This folder is a guided, annotated read of the code that decides *when* Ansible runs on the
control node, *against which hosts*, *with which credentials*, and *in what order*. It does not
cover what the individual service playbooks do (Apache, MariaDB, the AD chain, the Service Desk,
the flow tests). Later passes cover those.

Read the files in this order. Each one quotes the source in fenced blocks and annotates every
logical block under four headings:

- **What**: the mechanics, written for someone who is new to Ansible, Bash or systemd.
- **Why**: the engineering or business reason, taken from the code's comments, the commit history
  or the project's recorded decisions. Where none of those show the reason, the text says
  *reason unclear / needs confirmation from original author* rather than guessing.
- **Context**: what this block depends on, and what depends on it.
- **Gotchas**: what a newcomer is likely to get wrong.

Business rules are pulled out in boxes that start with **Rule:**. Anything that looks dead,
redundant, stale or like a workaround is marked **⚠ Flag:** and collected in
[90-findings.md](90-findings.md).

| # | File | Covers |
|---|---|---|
| 1 | [01-big-picture.md](01-big-picture.md) | What the lab is, the life of one converge from boot, the load-bearing rules |
| 2 | [02-ansible-cfg-and-requirements.md](02-ansible-cfg-and-requirements.md) | `ansible.cfg`, `requirements.yml` |
| 3 | [03-inventory.md](03-inventory.md) | `inventory/aws_ec2.yml`, every file in `inventory/group_vars/` |
| 4 | [04-playbooks.md](04-playbooks.md) | `orchestrate.yml`, `playbooks/rhel8-python-bootstrap.yml`, `site.yml`, `vars/rolling.yml`, `roles/baseline`, `bootstrap.yml`, `local.yml` |
| 5 | [05-scripts.md](05-scripts.md) | `scripts/converge.sh`, `reconverge.sh`, `estate-shell.sh`, `notify-result.sh` |
| 6 | [06-systemd.md](06-systemd.md) | `systemd/*.service`, `*.timer`, `estate.env.example`, and the Terraform drop-ins that override them |
| 90 | [90-findings.md](90-findings.md) | Dead, stale, redundant and risky code found while writing this |
| 99 | [99-glossary.md](99-glossary.md) | Terms, abbreviations and naming conventions |

## How these docs were produced

The code blocks were spliced in by a script from the files at `9dd0b5b`, so they match the source
byte for byte at that commit. Line numbers are those of that commit. If a file has changed since,
trust the file, then fix the doc.

Sources for the "why": in-code comments, `git log` (52 commits, 2026-07-02 to 2026-12-23), the
sibling Terraform repo `terraform-aws-zms-lab` at `cb08de7` (it creates everything this repo
assumes exists), and the design decisions recorded for the project in December 2026.

## Not yet covered (next passes)

1. Terraform estate core: `modules/estate`, `modules/network`, `modules/naming`.
2. The control-node bootstrap: `modules/ansible-control` and its `cloud-init.yaml`, plus the
   `secrets` and `windows-credential` modules. This is where `estate.env`, the timers and the
   consolidated secret come from.
3. The Windows AD chain: `windows-adds` → `adc` → `domain-join` → `rodc` → `iis` → `share` →
   `python` → `client`.
4. The Service Desk roles and the `sdapp` Python app.
5. The Linux service playbooks, the flow tests and `collect-debug.sh`.
