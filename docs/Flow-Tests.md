# ZMS flow tests

Ported from the Azure lab (`FLOW-TESTS.md` there). The playbooks, probe engines and
runner are the same; this page lists what differs on AWS.

Generates traffic for every flow in Table 5 so it appears in ZMS flow data, and later checks the
enforced policy: allowed flows must connect, denied flows must not. **Manual use only**: nothing
here is called by `converge.sh`, `orchestrate.yml` or any timer.

## Two commands

```bash
sudo /opt/control-repo/scripts/flow-test.sh learn    # while ZMS learns flows
sudo /opt/control-repo/scripts/flow-test.sh verify   # after the policy is enforced
```

| | `learn` | `verify` |
|---|---|---|
| `flow-exercise.yml` F1-F3, F7-F10 | yes | yes |
| `flow-internet.yml` F10 sites | yes | yes |
| `flow-bastion.yml` F5, F6 | yes | yes, plus bastion negatives (N6) |
| `flow-negative.yml` N1-N5 | **never** | yes |
| Rounds | 6, 30 s apart | 1 |
| A denied flow that connects | not tested | **fails the run** |

`learn` never sends a denied flow, so the learning data holds only the flows you intend to allow.
Extra arguments go to `ansible-playbook`, e.g. `flow-test.sh learn -e flow_rounds=12`.
Skip a playbook with `FLOW_SKIP=flow-bastion sudo -E .../flow-test.sh learn`.

Results: one line per probe in `/var/log/ansible/flow-exercise.log`, each tagged `run=<id>`;
the script prints a per-flow summary and every failure at the end.

To reach the control node without SSH, open a Session Manager shell
(`terraform output ansible_control_instance_id`, then
`aws ssm start-session --target <id>`) and run the same commands.

## Which flows exist in which estate

The Azure flow table is built around Azure's `web-app-adds` estate, which runs the Service
Desk and the AD forest together. AWS has no such example: the Service Desk is in
`examples/web-app` (and in each ring of `multi-environment-ring-fencing`), the forest in
`examples/adds`. Every probe is built from the inventory, so a flow whose source or target
role is absent is simply not generated:

| Estate | Flows generated |
|---|---|
| `web-app` | F1-F3, F5 (Linux bastion), F7, F10, N1-N3, N5, N6 |
| `multi-environment-ring-fencing` | the same, once per ring (F1-F3 stay inside the host's ring) |
| `adds` | F5 (Windows bastion -> control node), F6, F8, F9, F10, N1, N2, N6 |
| `custom` | whatever its `linux_hosts` / `windows_hosts` contain |

To exercise the whole table in one estate, build it in `custom` with the Service Desk roles
(the recipe in section 6b of its tfvars example) plus `dc`, `adc` and `rodc` Windows hosts and both bastions.

## What each flow test does

Every probe runs **on the flow's source host**, so ZMS records the right source. No logins, no
changes to any host.

| Flow | Source -> destination | Probe |
|---|---|---|
| F1 | client -> web 8090 | HTTP GET `/api/tickets` (the web tier proxies it, so it also drives real F2 and F3) |
| F2 | web -> middleware 8091 | HTTP GET `/health` |
| F3 | middleware -> db 3306 | MySQL server greeting |
| F5 | Linux and/or Windows bastion -> web, middleware, db, client, control node 22 | SSH banner exchange |
| F6 | Linux and/or Windows bastion -> DCs 3389 | RDP connection request and negotiation |
| F7 | control node -> web, middleware, db, client 22 | Ansible's own SSH session |
| F8 | control node -> DCs 5986 | Ansible's own WinRM session |
| F9 | dc <-> adc / rodc | `dcdiag /s:<peer>` and `repadmin /showrepl <peer>` on each DC; `repadmin /replicate` from the forest root |
| F10 | web, middleware, db, control node, DCs -> Internet 443 | HTTPS GET (github.com, plus the sites in `vars/flows.yml`) |
| N1 | every host except the client -> portquiz.net:666 | HTTP GET |
| N2 | every host except the client -> neverssl.com:80, httpforever.com:80 | HTTP GET |
| N3 | web, middleware, db -> every other Linux host, incl. the Linux bastion, 22 | SSH banner exchange |
| N4 | web, middleware, db -> DCs and the Windows bastion 3389 | RDP connection request |
| N5 | web -> db 3306 | MySQL server greeting |
| N6 | each bastion -> web 8090, middleware 8091, db 3306, DCs 5986 and 445 | TCP connect |

Every negative target has a listener, so a failure to connect is the policy, not a closed port.

Results: `OPEN` connected, `REFUSED` reset, `TIMEOUT` dropped, `ERROR` (DNS, unreachable).
Verdicts: `PASS` matches Table 5, `FAIL` does not, `INFO` a denied flow connected before enforcement.

F9 addresses each DC by IP: the AWS inventory has no Windows computer name (EC2 does not set
one), so `dcdiag` and `repadmin` get the DC's fixed private IP instead.

## Running one playbook

```bash
cd /opt/control-repo
sudo scripts/estate-shell.sh ansible-playbook playbooks/flow-exercise.yml
sudo scripts/estate-shell.sh ansible-playbook playbooks/flow-internet.yml -e flow_mode=all
sudo scripts/estate-shell.sh ansible-playbook playbooks/flow-bastion.yml
sudo scripts/estate-shell.sh ansible-playbook playbooks/flow-negative.yml -e flow_enforced=true
```

| Variable | Default | Meaning |
|---|---|---|
| `flow_mode` | `positive` | `positive` allowed only, `negative` denied only, `all` both (internet and bastion playbooks) |
| `flow_enforced` | `false` | `true`: a denied flow that connects fails the run |
| `flow_rounds`, `flow_interval` | 1, 30 | repeat the probes N times, seconds apart |
| `flow_timeout` | 5 | seconds per connect or read |
| `flow_validate_certs` | `true` | `false` for ZIA SSL inspection without the Zscaler root CA |
| `flow_ignore_lock` | `false` | run even while a converge holds the run lock |

The Windows bastion script also works by hand on that bastion (RDP to it first). Its default
RDP targets are the fixed DC addresses of `examples/adds` on its default VPC
(`terraform output domain_controller_ips` gives yours):

```powershell
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass
$t = @{ web='10.191.10.25'; middleware='10.191.11.40'; db='10.191.11.7'; client='10.191.10.80'; ansible_control='10.191.30.4' }
.\flow-bastion.ps1 -SshTargets $t
.\flow-bastion.ps1 -SshTargets $t -Mode All -Enforced      # after enforcement
```

## Prerequisites and policy notes

- **Bastions** for F5/F6: `flow-bastion.yml` runs from whichever exist
  (`enable_linux_bastion`, `enable_windows_bastion`). Terraform tags both `Role=bastion`; only
  the Windows one has `OS=bastion`.
  - **Linux bastion** (`role_bastion` minus `os_bastion`): reached over SSH as `ubuntu` with the
    estate key. Terraform admits SSH to it from the control node's security group. Override
    detection with `-e flow_linux_bastion=<IP>`.
  - **Windows bastion** (`os_bastion`): Terraform gives it a WinRM HTTPS listener on 5986,
    reachable only from the control node's security group (`modules/bastion-windows`,
    `bootstrap_winrm`; estate variable `windows_bastion_winrm`, default true). The listener is
    set up by the first-boot script, so a bastion built before this change gets it when it is
    rebuilt. Its admin is the WinRM account in the consolidated Secrets Manager secret.
  - Limit to one with `-e flow_bastion_kinds=linux` (or `windows`).
- **Control node -> bastion** (TCP 22 for the Linux bastion, 5986 for the Windows one) is used
  by `flow-bastion.yml` and is not in Table 5. It appears in the learning data; allow it, or
  `flow-bastion.yml` stops working once ZMS enforces.
- **Do not run negatives while ZMS is learning.** `flow-test.sh learn` never does; running
  `flow-negative.yml` or `-e flow_mode=all|negative` by hand during that window puts denied flows
  into the data the recommendations are built from.
- **Ubuntu and Amazon Linux packages use TCP 80** (`<region>.ec2.archive.ubuntu.com` and the
  Amazon Linux repositories). Denying outbound 80 (N2) also breaks package installs on those
  hosts unless the mirrors are allowed.
- If a converge or the repo refresh holds `.git/zms-ansible.lock`, `flow-test.sh` says which and
  waits for it (up to 30 minutes; `FLOW_LOCK_WAIT=0` to stop at once). A playbook run on its own
  stops instead. `converge.sh` and `reconverge.sh` take that lock (also ported from Azure), so a
  test never probes hosts a converge is changing.

## Files

```
scripts/flow-test.sh             one-command runner (learn | verify)
vars/flows.yml                   sites, negative targets, phase defaults
playbooks/flow-exercise.yml      F1-F3, F7-F10
playbooks/flow-internet.yml      F10 sites
playbooks/flow-bastion.yml       F5, F6, N6 (Linux and Windows bastions)
playbooks/flow-negative.yml      N1-N5
playbooks/flow-preflight.yml     lock check, run ID (imported)
playbooks/flow-report.yml        summary, fail on FAIL (imported)
playbooks/tasks/flow-run.yml     runs the probe engine for the host's OS
playbooks/tasks/flow-record.yml  tags results, appends to the log
playbooks/files/flow-probe.py    Linux probe engine (stdlib, Python 3.6+)
playbooks/files/flow-probe.ps1   Windows probe engine (PowerShell 5.1+)
playbooks/files/flow-bastion.ps1 Windows bastion F5/F6/N6 script (also for manual use)
```
