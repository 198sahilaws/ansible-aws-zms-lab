# 99. Glossary

Terms, abbreviations and naming conventions used in this repo and its sister Terraform repo. Grows
with each pass.

## Lab and business terms

| Term | Meaning |
|---|---|
| **ZMS** | Zscaler Microsegmentation. The product this lab exists to demonstrate; it learns east-west flows between hosts and enforces policy on them. |
| **ZMS-AWS-LAB-1** | This lab: the Terraform repo plus this Ansible repo. |
| **Azure lab** | The sister lab (`zms-azure-terraform-lab`, `zms-azure-ansible-lab`). Kept in design parity, same tags. "Same as the Azure lab" in a comment means "keep it identical". |
| **GTM** | Go-to-market. The Zscaler teams the AWS lab guide is written for. |
| **Estate** | All instances of one Terraform deployment, identified by its `Environment` tag. One control node manages exactly one estate. |
| **Example** | A Terraform root under `examples/` (`adds`, `web-app`, `web-app-adds`, `multi-environment-ring-fencing`). Each is one estate shape. |
| **Ring / ring fence** | In `multi-environment-ring-fencing`, the application tiers repeated per environment (prod, uat, dev) inside one estate. Tagged `AppEnv`. |
| **Service Desk** (`sdapp`) | The three-tier demo web app: web on :8090, middleware on :8091, MySQL/MariaDB database, plus a traffic client. |
| **Flow tests** | `scripts/flow-test.sh learn` / `verify`: generate the policy's allowed flows (F1–F10) and denied flows (N1–N6). Manual only. |
| **Document 1** | An AWS infrastructure design document cited in six places since the first commit ("Document 1 topology", "§7"). Not in either repo; nothing called "Document 2" survives either. Everything it is cited for is now built by `terraform-aws-zms-lab`, so read it as "the Terraform repo". |
| **safemarch.local / SAFEMARCH** | Default AD forest DNS name and NetBIOS name. `alcor.co.in` is the older default. |

## Ansible run-engine terms

| Term | Meaning |
|---|---|
| **Control node** | The Ubuntu instance inside the VPC that runs Ansible. Tagged `Role=ansible-control`, `OS=linux`, no `Distro`. Repo at `/opt/control-repo`. |
| **Managed host** | Any instance Ansible configures: tagged `ManagedBy=Terraform` and the estate's `Environment`. |
| **Converge** | One run that brings hosts to the desired state. "The converge" usually means one `converge.sh` run of the 24 scheduled playbooks. |
| **Bootstrap / self-converge** | The control node configuring itself: `reconverge.sh` → `bootstrap.yml`. |
| **Reconverge** | Name of the bootstrap script; it refreshes the repo and re-runs the bootstrap. It does **not** converge the estate. |
| **Run list** | The `LINUX_PLAYS` / `WINDOWS_PLAYS` arrays in `converge.sh`, mirrored in `orchestrate.yml`. |
| **Role ∩ OS** | Targeting pattern `role_x:&distro_y` (`:&` is Ansible's intersection). Rule R1. |
| **Keyed group** | An inventory group generated from a tag value: `role_web`, `os_linux`, `distro_ubuntu`, `osver_8`, `env_<estate>`, `appenv_prod`. |
| **`ec2_tags`** | Host variable holding an instance's tags (amazon.aws ≥ 11.2). Replaces the deprecated `tags`. |
| **Consolidated secret** | The single Secrets Manager secret per estate, a JSON document of every credential (`ssh_private_key`, `winrm_username`, `winrm_password`, `dsrm_password`, `domain_join_username`, …). Read field by field. |
| **estate.env** | `/etc/ansible/estate.env`: region, secret name/ARN, estate tag, repo dir. Root-only; read by systemd. |
| **Estate shell** | `sudo scripts/estate-shell.sh`: a shell or command with the timers' environment, as `ubuntu`. |
| **Run lock** | `/opt/control-repo/.git/zms-ansible.lock`, held through `flock` so only one Ansible run happens at a time. |
| **Blast radius** | How many hosts a bad change can hit at once. Controlled by `rolling_batch` (batch size) and `max_fail_pct` (abort threshold). |
| **Rolling batch** | Ansible `serial`: work through hosts in batches rather than all at once. |
| **Interpreter bootstrap** | Installing Python 3.11 on RHEL 8 / SLES 15 with `raw` before anything else. |
| **Cadence** | How often the timers fire. Terraform's `reconverge_minutes` (estate) and half of it (bootstrap). |
| **Drop-in** | A `*.conf` file in `/etc/systemd/system/<unit>.d/` that overrides settings of a unit without editing it. |

## Ansible, systemd and Windows terms

| Term | Meaning |
|---|---|
| **Collection** | A packaged set of Ansible modules/plugins (`amazon.aws`, `ansible.windows`, …), installed with `ansible-galaxy`. |
| **Galaxy** | Ansible's public collection registry, and the `ansible-galaxy` CLI. |
| **PPA** | Ubuntu Personal Package Archive. The `ansible` PPA package also installs a bundle of collections system-wide. |
| **`import_playbook`** | Static include of a playbook; everything runs in one process. |
| **NO MORE HOSTS LEFT** | Ansible's message when every host of a play has failed; the run stops. |
| **`serial`** | Play keyword: batch size(s) for a rolling run. A list means successive batch sizes. |
| **`max_fail_percentage`** | Abort the play when the failed share of the current batch is strictly greater than this. |
| **`ignore_unreachable`** | Log an unreachable host and continue instead of removing it from the play. |
| **Facts / smart gathering** | Host information from the `setup` module. `smart` gathers only if no cached facts exist. |
| **`raw`** | Module that runs a shell command without Python on the target. |
| **Pipelining** | Sending module code over SSH stdin instead of copying a file first. |
| **ControlPersist** | Keeping an SSH master connection open (60 s here) for reuse. |
| **Extra vars (`-e`)** | Command-line variables; highest precedence in Ansible. |
| **oneshot** | systemd service type that runs a command to completion. |
| **Monotonic timer** | systemd timer measured from boot or last activation (`OnBootSec`, `OnUnitActiveSec`), not wall-clock time. |
| **ExecStopPost** | systemd command run after a service stops, with `SERVICE_RESULT` / `EXIT_STATUS` set. |
| **`flock`** | Linux utility that runs a command while holding a file lock. `-w` wait, `-n` don't wait, `-E` exit code on conflict, `-o` don't pass the lock to children. |
| **WinRM** | Windows Remote Management, the protocol Ansible uses for Windows (HTTPS, port 5986 here). |
| **NTLM** | Windows challenge-response authentication; used here for WinRM. |
| **LocalAccountTokenFilterPolicy** | Registry value that stops UAC filtering local admins' tokens on network logons; required for WinRM with a local admin. |
| **DC / ADC / RODC** | Domain controller (forest root, `Role=dc`); additional writable DC (`Role=adc`); read-only DC (`Role=rodc`). |
| **AD DS / ADDS** | Active Directory Domain Services. `windows-adds.yml` builds the forest. |
| **DSRM** | Directory Services Restore Mode; its password is set at DC promotion and stored in the consolidated secret. |
| **NetBIOS name** | Legacy short domain name, max 15 characters, used in `NETBIOS\user`. |
| **Route 53 Resolver (169.254.169.253)** | The VPC's built-in DNS resolver; DCs forward non-AD queries to it. |
| **Chocolatey** | Windows package manager, used through `win_chocolatey`. |
| **EPEL / Package Hub** | Extra package repositories for RHEL / SLES, not enabled on stock AMIs. |
| **PAYG** | Pay-as-you-go cloud image (SLES), which carries its own subscription. |

## Naming conventions

| Pattern | Example | Meaning |
|---|---|---|
| `<prefix>_<tag value>` group | `role_web`, `distro_sles`, `osver_15` | Generated from tags by the inventory; hyphens become `_`. |
| `<distro>-<service>.yml` | `ubuntu-apache2.yml`, `rhel-mariadb.yml` | One playbook per service per distro. |
| `windows-<service>.yml` | `windows-adds.yml` | Windows playbooks. |
| `servicedesk-<tier>.yml` | `servicedesk-db.yml` | Service Desk tier playbooks. |
| `flow-*.yml` | `flow-negative.yml` | Flow-test playbooks; never scheduled. |
| `*-setup.yml`, `windows-reset-admin.yml` | `ubuntu-setup.yml` | Manual-only: upgrades, reboots or password resets. |
| `sd_*`, `rolling_*`, `baseline_*` variables | `sd_db_group`, `rolling_serial` | Variables are prefixed by the role or feature that owns them. |
| `ZMS_*`, `ANSIBLE_*` environment variables | `ZMS_ANSIBLE_LOCKED`, `ANSIBLE_ESTATE` | `ANSIBLE_*` come from `estate.env` (or Ansible itself); `ZMS_*` are internal to the scripts. |
| Inventory hostname | `10.192.30.10` | Always the private IP, never the Name tag. |
