# 90. Findings from this pass

Everything marked **⚠ Flag** in files 02–06, in one list. Apart from the timezone (decision 2 at
the end), nothing here was changed in the code. Items
marked *open* were already on the project's list of open findings from the 2026-12-24 review;
the rest are new from this walkthrough.

## Possible defects (behaviour may differ from what the code intends)

| # | Where | Finding | Severity |
|---|---|---|---|
| F1 | `scripts/converge.sh` 204 | A playbook path that does not exist is printed as `SKIP (missing)` and not counted as a failure. **Decided 2026-12-27: intended, keep.** Watch for `SKIP` lines after editing the run lists. | Closed |
| F2 | `scripts/notify-result.sh` 23–40 | The SNS alert path cannot work as the lab is built: no topic ARN in `estate.env`, no `sns:Publish` in the control node's IAM role, no AWS CLI installed by cloud-init. Errors are discarded, so a half-configured alert fails without a trace. | Low (feature unused) |
| F3 | `systemd/ansible-estate.service` 47 | `TimeoutStartSec=3600` is a hang guard. It need not follow the cadence (systemd never overlaps runs); the open question is whether one hour covers the slowest real run, a new AD estate's first converge. A killed run releases the lock and resumes next tick. Explained 2026-12-27; no decision yet. | Low |
| F4 | `bootstrap.yml` 67–72 | `ansible-inventory --graph` probably exits 0 on an unparsable inventory (warning only), so the "confirm the inventory resolves" check may never fail. Not verified on a live node. | Low |
| F5 | `site.yml` 67–79 | The Windows baseline still uses raw `serial` / `max_fail_percentage`; on the five-host Windows pool one failure stops the play for the rest. The cost is small (baseline only, this run only; the AD chain runs separately). Explained 2026-12-27; using `vars/rolling.yml` for Windows too is undecided. | Accepted |
| F6 | Five Windows playbooks (outside this pass) | *Open.* The one-hour fact cache defeats the "no facts means unreachable" guard; the play continues and fails on an undefined registered value. The baseline role's guard has the same blind spot but is harmless there. | Medium (open) |

## Redundant code

| # | Where | Finding |
|---|---|---|
| R1 | `site.yml` 58–65 | "Install baseline package" re-checks a package the baseline role already installed (`htop` or `curl`). Kept: it is what `--tags packages` selects, and the training guide teaches tags with it. |
| R2 | `site.yml` 80–87 | Same for Windows (`7zip`). Kept for the same reason. |
| R3 | `scripts/reconverge.sh` 62, 89 | `core.fileMode false` and `chmod +x` guard against scripts being `100644` in Git. All six are `100755` now. Harmless belt-and-braces. |

## Dead by design / inactive

| # | Where | Finding |
|---|---|---|
| D1 | `local.yml` | `ansible-pull` shim; nothing in either repo runs `ansible-pull`. |
| D2 | `orchestrate.yml` | Not run by any timer. Kept as the reference order and a manual one-process run. |
| D3 | `inventory/group_vars/os_linux.yml` 28–29 | Commented-out bastion `ProxyCommand`. |

## Stale comments and docs

| # | Where | Says | Actually |
|---|---|---|---|
| S1 | `orchestrate.yml` 2–3 | the estate timer runs this file | it runs `scripts/converge.sh` (*open*) |
| S2 | `local.yml` 7–8 | the estate timer runs `site.yml` | `converge.sh` (*open*) |
| S3 | `systemd/ansible-estate.service` 2 | `Description=…(site.yml)` | `converge.sh` (*open*) |
| S4 | `ansible.cfg` 21, `converge.sh` 179 | 27 playbooks | 24 (*open*) |
| S5 | `group_vars/all.yml` 23–24 | cloud-init also injects `ansible_secret_name` into a vars file | cloud-init writes only `estate.env` |
| S6 | `group_vars/os_linux.yml` 7–8 | only `distro_amazon` / `distro_ubuntu` set the user | RHEL and SLES files do too |
| S7 | `inventory/aws_ec2.yml` 52 | only the RHEL module sets `OSVersion` | the SLES module does too |
| S8 | `scripts/reconverge.sh` 11 | service user `'ansible'` | `ubuntu` |
| S9 | `scripts/reconverge.sh` 45–47 | scripts are `100644` in the repo | `100755` |
| S10 | `scripts/reconverge.sh` 96 | 96 redundant Galaxy installs a day | 48 redundant of 96 |
| S11 | `scripts/reconverge.sh` 111–113 | "a second timer can run site.yml" | that timer exists and runs `converge.sh` |
| S12 | `scripts/converge.sh` 130–132 | Service Desk is the Ubuntu trio, needs `mysql.service` from `ubuntu-mysql.yml` | targets any Linux distro; the DB role also handles MariaDB |
| S13 | `systemd/estate.env.example` 3 | `chmod 600` | cloud-init writes `0640` |
| S14 | `inventory/aws_ec2.yml` 13, `group_vars/all.yml` 12 | region fallback `eu-west-3` | correct as code, but the lab guide now deploys in `us-east-1`; the fallback only matters without `estate.env` |
| S15 | `README.md` 6, `bootstrap.yml` 3, `aws_ec2.yml` 3, `os_linux.yml` 25, `os_windows.yml` 4, `reconverge.sh` 3 | "Document 1", "§7" | a design document in neither repo, present since the first commit; what it describes is now the Terraform repo |
| S16 | `group_vars/osver_8.yml` vs `rhel8-python-bootstrap.yml` | minimum managed-node Python 3.8+ vs 3.9 | inconsistent; irrelevant since 3.11 is installed |

## Decisions and explanations (2026-12-27)

| # | Question | Outcome |
|---|---|---|
| 1 | Count a missing playbook as a failure (F1)? | **No.** Skipping is intended. |
| 2 | Why IST on every host? | **Changed to UTC** (`Etc/UTC`, Windows `UTC`) in `roles/baseline/defaults/main.yml`, its README and the training guide's Markdown. |
| 3 | Should `TimeoutStartSec` follow `reconverge_minutes` (F3)? | Explained in [06-systemd.md](06-systemd.md). Open: keep 3600 or raise it. |
| 4 | Why is an early Windows baseline stop acceptable (F5)? | Explained in [04-playbooks.md](04-playbooks.md) §4.3. Open: apply `vars/rolling.yml` to Windows too? |
| 5 | What is "Document 1"? | The original AWS infrastructure design document; read as the Terraform repo (glossary). Open: reword the six references? |
| 6 | Is the extra package task kept on purpose (R1, R2)? | Yes in effect: it is the `--tags packages` target used by the training guide. |

Not changed by the UTC decision: the training guide's PDF copy still shows IST, and the Azure lab
(not touched from here) keeps whatever zone it sets, so the two labs may now differ on this one
setting.
