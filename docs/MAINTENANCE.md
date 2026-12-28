# Homelab Operations & Maintenance Guide

Comprehensive operational guide for automated updates, rolling reboot scheduling with failover guards, backup lifecycle management, and standard procedures for onboarding new workloads into the homelab infrastructure.

---

## 📅 Automated Maintenance Schedules

All maintenance operations in the homelab are fully automated, logged, and designed around zero downtime and high availability.

```mermaid
gantt
    title Automated Daily & Weekly Maintenance Timeline
    dateFormat HH:mm
    axisFormat %H:%M

    section Daily Backups
    NAS VZDump Snapshots (03:00)       :active, 03:00, 30m
    Offsite Cloud Differential (03:45) :active, 03:45, 30m

    section Daily Updates
    node-1/2/3 Updates (04:30/04:45/05:00):done, 04:30, 45m

    section Weekly Rolling Reboots
    Utility Node node-1 Reboot (Sun 05:15) :crit, 05:15, 15m
    Compute Node node-2 Reboot (Mon 05:15) :crit, 05:15, 15m
    Edge Node node-3 Reboot (Tue 05:15)    :crit, 05:15, 15m

    section Daily Audits & SRE
    DevSecOps Compliance Scan (05:45)  :active, 05:45, 15m
    Morning SRE Check (06:00)          :active, 06:00, 15m
    Doc-vs-Live Coherence Audit (06:20):active, 06:20, 15m

    section Continuous HA Sync
    AdGuard HA Sync (Every 5 min)      :milestone, 00:00, 0m
```

| Schedule | Target / Scope | Script / Tool | Description & Guards | Log Location |
| :--- | :--- | :--- | :--- | :--- |
| **Daily 03:00 AM** | Active LXC Containers | `/etc/pve/vzdump.cron` | Daily uncompressed (`.tar`, `--compress 0`) VZDump snapshot backups to backup storage (`syno-backup`) for optimal Restic CDC deduplication. Retention: 3 daily, 2 weekly. | `/var/log/vzdump/` |
| **Daily 03:45 AM** | VZDump & Stateful Datasets | `scripts/setup-offsite-backup-schedule.sh` | Automated differential offsite cloud backup (pCloud, S3, B2 via Restic/Rclone in CT 602). Prunes retention (3 daily, 2 weekly), audits remote quota, and sends Discord alerts on failure/quota warning (`--quiet-on-success` default; success consolidated at `06:00`). | `CT 602 journald` |
| **Daily 04:30 / 04:45 / 05:00 AM** | `node-1` (04:30), `node-2` (04:45) & optional `node-3` (05:00) | `scripts/update-cluster-stack.sh` | OS dist-upgrade across hypervisors and LXC containers, native app updates, CT 602 sync, Docker Compose pull/restart/prune. | `/var/log/homelab-updates.log` |
| **Sunday 05:15 AM** | Utility Node (`node-1`) | `scripts/scheduled-reboot.sh` | Weekly rolling reboot of Utility Node. Requires all active peer nodes (`node-2`, optional `node-3`), cluster quorum, and Secondary DNS (`10.0.0.202`). | `/var/log/homelab-reboot.log` |
| **Monday 05:15 AM** | Compute Node (`node-2`) | `scripts/scheduled-reboot.sh` | Weekly rolling reboot of Compute Node. Requires all active peer nodes (`node-1`, optional `node-3`), cluster quorum, and Primary DNS (`10.0.0.201`). | `/var/log/homelab-reboot.log` |
| **Tuesday 05:15 AM** | Edge Node (`node-3`, optional) | `scripts/scheduled-reboot.sh` | Weekly rolling reboot of Edge Node (installed when `NODE3_IP` is set). Requires `node-1`, `node-2`, cluster quorum, and at least one AdGuard DNS (`10.0.0.201` or `10.0.0.202`). | `/var/log/homelab-reboot.log` |
| **Daily 05:45 AM** | Hypervisors & Management Workspace | `scripts/scan-security.sh` | Daily automated DevSecOps scan (`--discord-on-fail --report`: ShellCheck, Tofu fmt/validate, pre-commit, Checkov), persisting `/var/log/homelab-security-scan.json`, alerting Discord only on failure, and archiving audit reports. | `/var/log/homelab-security-audit.log` |
| **Daily 06:00 AM** | Management Workspace (CT 900) & Cluster | `scripts/daily-sre-check.sh` | Morning SRE Proactive Health Check (Quorum, Storage/RAM, Backups, Updates, Docker stacks, DNS HA, OpenTofu drift, doc sync, nocturnal security scan status + optional `scripts/instance/daily-sre-instance-probes.sh` hook). Dispatches consolidated daily green summary (or supports `--dry-run`) / triggers Antigravity incident session on anomalies. | `/var/log/daily-sre-check.log` |
| **Daily 06:20 AM** | Docs vs Live Cluster / HAOS / Restic | `scripts/audit-doc-vs-live.sh` | Deterministic read-only drift audit comparing live LXC/VZDump/Restic/HAOS backup mount & Restore docs against reality. Spawns interactive Antigravity session + Discord alert only on divergence. | `/var/log/doc-vs-live-audit.log` |
| **Weekly (Instance Hook)** | Optional Instance Cron (`scripts/instance/setup-instance-cron.sh`) | `scripts/setup-maintenance-cron.sh` | Automatically invokes `scripts/instance/setup-instance-cron.sh` when present to install private instance schedules (e.g., weekly obsolescence/CVE audit) and logrotate policies. | `/var/log/weekly-homelab-audit.log` |
| **Every 5 Minutes** | Primary AdGuard (CT 501) | `adguardhome-sync.service` | Bi-directional replication of DNS rules, rewrites, and static DHCP leases from CT 501 to CT 502. | `journalctl -u adguardhome-sync` |


---

## 🔄 Automated Stack Update Engine (`scripts/update-cluster-stack.sh`)

The update engine provides end-to-end patching across hypervisors, native LXC packages, and nested Docker Compose applications.

### Update Workflow Stages

1. **Stage 1: Proxmox VE Host Updates**
   - Refreshes Proxmox repository indexes (`pve-no-subscription`) and Debian packages, executing `apt-get dist-upgrade -y` with non-interactive dpkg flags across all active hypervisor nodes (`node-1`, `node-2`, and optional `node-3`).
   - Error-resilient host processing ensures container and stack updates continue even during intermittent upstream mirror delays.
   - Cleans orphaned packages and apt cache (`apt-get autoremove`, `apt-get clean`).

2. **Stage 2: LXC Container OS Updates**
   - Iterates through running containers across active nodes:
     - **Utility Node (`node-1`)**: CT 501 (`adguard-primary`), CT 510 (`cloudflared-primary`), CT 520 (`tailscale`), CT 900 (`mgmt-devops`), plus any dynamic workloads on `node-1`.
     - **Compute Node (`node-2`)**: CT 502 (`adguard-secondary`), CT 511 (`cloudflared-secondary`), plus all dynamically discovered application containers.
     - **Edge Node (`node-3`, optional)**: All dynamically discovered edge/AI containers when `NODE3_IP` is configured.
   - Executes Debian security and package upgrades inside each container via `pct exec`.

3. **Stage 3: Native Application Updates**
   - **AdGuard Home (CT 501 & CT 502)**: Invokes `/opt/AdGuardHome/AdGuardHome --update` and restarts systemd service.
   - **adguardhome-sync (CT 501)**: Queries GitHub API for new release binaries and installs updates automatically.
   - **Cloudflared (CT 510 & CT 511)**: Downloads latest Cloudflare Debian release package, upgrades, and verifies tunnel connectivity.
   - **Antigravity CLI & Remote Control Daemon (CT 900)**: Upgrades Antigravity CLI binary via `agy update` and restarts the background user service (`antigravity-cli-daemon.service`).
   - **Instance Workloads Hook**: Executes `scripts/instance/update-instance-workloads.sh` if present to update custom native packages.

4. **Stage 4: Docker Compose Stacks (Pull, Update & Prune)**
   - **Application Stacks**: Pulls latest container images and restarts stacks for all active compose directories in `/opt/` (respecting `homelab.managed-lifecycle=true` scale-to-zero containers).
   - Executes `docker image prune -f` after each stack update to reclaim NVMe disk space.

### CLI Usage & Manual Execution

```bash
# Dry-run / Simulation mode: Check for pending updates across the entire cluster without applying changes
/root/homelab-iac/scripts/update-cluster-stack.sh --dry-run

# Live update of entire cluster
/root/homelab-iac/scripts/update-cluster-stack.sh

# Target a specific node only
/root/homelab-iac/scripts/update-cluster-stack.sh --node node-1
/root/homelab-iac/scripts/update-cluster-stack.sh --node node-2
/root/homelab-iac/scripts/update-cluster-stack.sh --node node-3

# Custom SSH connection timeout for unreachable host fast-fail (default: 3 seconds)
CONNECT_TIMEOUT=5 /root/homelab-iac/scripts/update-cluster-stack.sh

# Tail the real-time update log
tail -f /var/log/homelab-updates.log
```

---

## 🛡 Safety-First Rolling Reboot Engine (`scripts/scheduled-reboot.sh`)

To maintain 100% uptime for high-availability services (DNS, DHCP, Ingress), hypervisor reboots are staggered across days and protected by automated pre-flight safety guards.

```mermaid
flowchart TD
    Start(["Scheduled Reboot Invoked"]) --> Detect["Detect Current Node Identity (node-1 / node-2 / node-3)"]
    Detect --> Guard1{"Guard 1: All Peers Reachable & Quorum OK?"}
    Guard1 -- "Failed" --> Abort1["ABORT: Peer down or quorum lost. Log critical error."]
    Guard1 -- "OK" --> Guard2{"Guard 2: Query Peer AdGuard DNS?"}
    Guard2 -- "Resolution Failed" --> Abort2["ABORT: Peer DNS failed. Log critical error."]
    Guard2 -- "DNS Resolved OK" --> Guard3{"Guard 3: Active Backup/Update & Pre-Hooks?"}
    Guard3 -- "Busy" --> Abort3["ABORT: Maintenance or backup in progress."]
    Guard3 -- "Clear" --> Sync["Sync Filesystem Buffers"]
    Sync --> Reboot["Trigger systemctl reboot"]
```

### Pre-Reboot Safety Guards & Maintenance Extension Hooks

1. **Guard 1: Peer Nodes Reachability & Cluster Quorum**:
   - Verifies every active peer node responds to ping (`node-1`, `node-2`, and `node-3` when `NODE3_IP` is configured) AND verifies `pvecm status` reports `Quorate: Yes` so rebooting one host never drops a 3-node cluster below quorum (`2/3`).
   - **Action if failed**: Aborts reboot immediately with exit code 2.

2. **Guard 2: Peer DNS Service Health**:
   - Queries the peer AdGuard resolver (`ADGUARD_SECONDARY_IP` on `node-1`, `ADGUARD_PRIMARY_IP` on `node-2`, or Primary/Secondary on `node-3`), validating both `dig` exit status and actual answer records (rejecting `;;` error strings).
   - **Action if failed**: Aborts reboot immediately with exit code 3 to avoid total LAN DNS outage.

3. **Guard 3: Active Operations Protection & Graceful Workload Hooks**:
   - Verifies no VZDump, CT 602 offsite streaming, or update engine is running.
   - `update-cluster-stack.sh`, `scheduled-reboot.sh`, `reconcile-stacks.sh`, `vzdump-hook.sh`, and `run-offsite-backup-host.sh` automatically invoke optional instance hooks under `scripts/instance/` (`pre-maintenance-hook.sh`, `post-maintenance-hook.sh`, `pre-stack-update-hook.sh`, `vzdump-hook.sh`, `pre-offsite-backup-hook.sh`, `post-offsite-backup-hook.sh`) so stateful/interactive workloads can notify users, flush saves, and shut down gracefully without data loss.
   - Containers carrying label `homelab.managed-lifecycle=true` that are intentionally stopped by a watchdog/autostopper are preserved in stopped state during `update-cluster-stack.sh` and `reconcile-stacks.sh`.
   - `setup-proxmox-nas-backups.sh` configures `/etc/vzdump.conf` (`bwlimit`, `ionice`, and `vzdump-hook.sh`) across cluster nodes, and `run-offsite-backup.sh` supports `OFFSITE_BACKUP_UPLOAD_LIMIT_KB` (`0` = unlimited by default).

### CLI Usage & Verification

```bash
# Test pre-reboot safety checks without restarting (dry-run)
/root/homelab-iac/scripts/scheduled-reboot.sh --dry-run

# Verify reboot log
tail -n 50 /var/log/homelab-reboot.log
```

---

## 🛠 Re-installing or Syncing Maintenance Cron Jobs

If crontabs ever need to be restored or re-synchronized across nodes:

```bash
/root/homelab-iac/scripts/setup-maintenance-cron.sh
```

This synchronizes all scripts and configurations to `/root/homelab-iac/` on all configured cluster nodes, sets executable permissions, and installs the crontabs:
- `node-1` (Utility Node): `30 4 * * * update-cluster-stack.sh --node node-1`, `15 5 * * 0 scheduled-reboot.sh`, & `45 5 * * * scan-security.sh --discord-on-fail --report`
- `node-2` (Compute Node): `45 4 * * * update-cluster-stack.sh --node node-2` & `15 5 * * 1 scheduled-reboot.sh`
- `node-3` (Edge Node, when `NODE3_IP` is set): `0 5 * * * update-cluster-stack.sh --node node-3` & `15 5 * * 2 scheduled-reboot.sh`
- `CT 900` (`mgmt-devops`): `0 6 * * * daily-sre-check.sh` & `20 6 * * * audit-doc-vs-live.sh`

---

## 🛡️ Security Auditing & Vulnerability Management

The homelab integrates continuous security auditing into routine operational maintenance, ensuring that hypervisors, container templates, Docker images, and IaC definitions remain secure and compliant.

```mermaid
flowchart TD
    Schedule["Operational Maintenance / Pre-Deploy"] --> Scan["Run scripts/scan-security.sh"]
    Scan --> CheckFindings{"Any Security Findings?"}
    CheckFindings -- "No Issues" --> Success["Audit Passed: Safe to Deploy / Update"]
    CheckFindings -- "Vulnerabilities Found" --> Triage["Triage Finding: CVE / Policy Violation"]
    Triage --> CanRemediate{"Can be remediated in code/image?"}
    CanRemediate -- "Yes" --> Patch["Apply Code Patch or Image Upgrade"]
    CanRemediate -- "No" --> RiskEval["Evaluate Compensating Mitigations"]
    RiskEval --> Register["Log in docs/SECURITY_EXCEPTIONS.md"]
    Register --> Suppress["Add to .checkov.yaml or .trivyignore"]
    Suppress --> Expiry["Set 90-Day Review Window"]
```

### 1. Routine Security Audits & Pre-Flight Checks

Run the unified security suite before merging git branches, executing `tofu apply`, or deploying new workloads:

```bash
# Execute full multi-layer security scan
/root/homelab-iac/scripts/scan-security.sh

# Run targeted checks during rapid development
/root/homelab-iac/scripts/scan-security.sh --checkov-only     # OpenTofu HCL & Docker Compose SAST
/root/homelab-iac/scripts/scan-security.sh --trivy-only       # Vulnerability & config scanning
/root/homelab-iac/scripts/scan-security.sh --gitleaks-only    # Secret & token leak detection
/root/homelab-iac/scripts/scan-security.sh --shellcheck-only  # Shell script static analysis
/root/homelab-iac/scripts/scan-security.sh --tofu-only        # OpenTofu format & validation
```

### 2. Triaging and Managing CVE Exceptions (90-Day Review Cycle)

When static analysis or vulnerability scanning flags an issue:

1. **Remediation Priority**:
   - Always attempt code remediation first: upgrade Docker base image tags, enforce unprivileged user execution (`user: "1000:1000"`), or configure container security options (`no-new-privileges:true`).
2. **Exception Justification**:
   - If a finding cannot be remediated due to third-party appliance architecture or hardware constraints (e.g. GPU passthrough, VoIP UDP routing), evaluate defense-in-depth compensating controls.
3. **Formal Exception Registration**:
   - Document the finding in **[`docs/SECURITY_EXCEPTIONS.md`](SECURITY_EXCEPTIONS.md)** under the active register with:
     - Exception ID (`EXC-XXX`)
     - Tool finding ID (e.g. `CKV_DOCKER_2`, `AVD-DS-0002`)
     - Affected target / resource
     - Technical justification & architectural constraints
     - Compensating mitigating controls
     - Owner / Approver
     - Expiration date (**maximum 90 days** for CVEs, annual for hardware passthrough).
4. **Suppression Configuration**:
   - Add suppression comment and ID in [`.checkov.yaml`](../.checkov.yaml) (`skip-check`) or [`.trivyignore`](../.trivyignore).
5. **Periodic Exception Audits**:
   - Review all active suppressions every 90 days. Retire suppressions as soon as upstream maintainers release patches.

### 3. Pre-Commit Hook Maintenance & Upgrades

Keep local git hook definitions and linter engines up to date:

```bash
# Update pre-commit hook versions to latest upstream releases
pre-commit autoupdate

# Test all updated hooks against repository files
pre-commit run --all-files
```

### 4. OpenTofu & Docker Compose Security Linting During Updates

Whenever updating OpenTofu container configurations or Docker Compose application stacks in `stacks/`:

```bash
# Verify HCL formatting and provider schema validity
tofu fmt -check tofu/
tofu -chdir=tofu validate

# Scan modified Docker Compose stacks for security policy compliance
/root/homelab-iac/scripts/scan-security.sh --checkov-only
/root/homelab-iac/scripts/scan-security.sh --trivy-only
```

---

---

## 📋 New Workload Onboarding Checklist

Follow this checklist whenever adding a new LXC container or Docker Compose stack to the homelab.

### Step 1: OpenTofu Resource Definition

1. Create a new OpenTofu configuration file `tofu/ct-<name>.tf`.
2. Define the container specifications:
   - Assign the next available CTID (e.g. `701`) and deterministic MAC (`bc:24:11:00:XX:YY`, e.g. `bc:24:11:00:07:01`).
   - Assign target node: `var.utility_node_name` (Utility Node `node-1`), `var.compute_node_name` (Compute Node `node-2`), or `var.edge_node_name` (optional Edge Node `node-3`).
   - Set `started = true` and `start_on_boot = true`.
   - Set startup boot order: `startup { order = 3, up_delay = 10 }` (application workloads).
   - Inject cluster SSH public keys (`var.<name>_ssh_public_keys`).
   - Set privileged mode according to workload (e.g. `unprivileged = false` for Docker nesting / GPU / NAS bind mounts; `unprivileged = true` for isolated network daemons).
3. Add corresponding variables to `tofu/variables.tf`.
4. Add output definitions to `tofu/outputs.tf`.

*Example snippet (`tofu/ct-example.tf`):*
```hcl
resource "proxmox_virtual_environment_container" "example" {
  node_name     = var.compute_node_name
  vm_id         = var.example_ct_id
  description   = "Managed by OpenTofu | Example Service"
  tags          = ["opentofu", "example"]
  unprivileged  = false
  started       = true
  start_on_boot = true

  startup {
    order    = 3
    up_delay = 10
  }

  cpu {
    cores = 2
  }

  memory {
    dedicated = 2048
    swap      = 512
  }

  disk {
    datastore_id = "local-lvm"
    size         = 20
  }

  operating_system {
    # Debian 12 (Bookworm) or Debian 13 (Trixie) standard template
    template_file_id = "local:vztmpl/debian-13-standard_13.6-1_amd64.tar.zst"
    type             = "debian"
  }

  initialization {
    hostname = "example"
    ip_config {
      ipv4 {
        address = "dhcp"
      }
    }
    user_account {
      keys = var.example_ssh_public_keys
    }
  }

  network_interface {
    name        = "eth0"
    bridge      = "vmbr0"
    mac_address = "bc:24:11:00:07:01"
  }
}
```

---

### Step 2: Automated Proxmox NAS Backups

1. **Zero-Touch Backup Coverage**:
   - `scripts/setup-proxmox-nas-backups.sh` configures cluster-wide VZDump cron with `--all 1 --mode snapshot --storage syno-backup`.
   - Any newly provisioned LXC container is automatically included in nightly backups at 03:00 AM without manual list edits.
2. Edit `scripts/restore-all-lxc.sh`:
   - Add the CTID to `get_default_node()` and `get_known_name()` tables for disaster recovery runbooks.

---

### Step 2b: Managing Offsite Differential Backups (CT 602)

1. **Declarative Target Management**:
   - Backup targets are configured in `config/backup-targets.yaml` (or `config/instance/backup-targets.yaml`).
   - Use the management CLI to inspect or update targets:
     ```bash
     # List all backup targets and existence status
     ./scripts/manage-backup-targets.sh list

     # Verify reachability of mount points inside CT 602
     pct exec 602 -- manage-backup-targets verify

     # Add or update a target directory
     ./scripts/manage-backup-targets.sh add --name "my-data" --path "/mnt/backup-source/nas-data/my-data"

     # Enable or disable a dataset target
     ./scripts/manage-backup-targets.sh enable --name "my-data"
     ./scripts/manage-backup-targets.sh disable --name "my-data"
     ```

2. **Daily 03:45 AM Host Cron**:
   - Installed via `scripts/setup-offsite-backup-schedule.sh` onto `node-1` at `/etc/cron.d/homelab-offsite-backup`.
   - Starts CT 602, runs `run-offsite-backup --ephemeral`, prunes snapshots (`keep-daily 3, keep-weekly 2`), audits remote quota, dispatches Discord embed alerts on failure or quota warning (`>= 85%`) while keeping routine success quiet (`OFFSITE_NOTIFY_ON_SUCCESS=false` / `--quiet-on-success`, override via `--notify-success`), and cleanly shuts down.
   - Cluster-level Proxmox notifications are configured via `scripts/setup-discord-alerts.sh [--no-test-ping]` with `default-matcher` filtered to `warning,error,unknown` severities (suppressing routine `info`/`notice` chatter).

3. **Triggering On-Demand Backups**:
   ```bash
   # Start container to trigger one-shot backup and auto-poweroff
   pct start 602

   # Or trigger backup service directly if already running
   pct exec 602 -- systemctl start offsite-backup.service
   ```

4. **Auditing Cloud Storage Quota & Snapshots**:
   ```bash
   # Check cloud storage used, free, and total quota
   pct exec 602 -- rclone about offsite-remote:

   # View list of cloud snapshots
   pct exec 602 -- restic snapshots
   ```

---

### Step 3: Automated Stack Updates

1. **Dynamic Container & Compose Discovery**:
   - `scripts/update-cluster-stack.sh` dynamically queries running containers on each node (`pct list`) for OS upgrades.
   - Stage 4 dynamically inspects `/opt/*/` across all active containers for `docker-compose.yml` definitions, pulling latest images and applying updates automatically during the staggered daily update windows (`04:30` / `04:45` / `05:00 AM`).
2. If the workload requires custom native update commands or non-standard binaries, register a dedicated helper in **Stage 3**.
3. Sync updated maintenance scripts to all cluster nodes:
   ```bash
   /root/homelab-iac/scripts/setup-maintenance-cron.sh
   ```

---

### Step 4: 1Password Secrets Management

1. Add required secret template variables to `secrets.env.example` and `secrets.env.op.tmpl`.
2. Add secrets to 1Password vault item (`Homelab Master Secrets`) or update local environment:
   ```bash
   # Authenticate with 1Password CLI
   eval $(op signin)

   # Inject secrets from template
   op inject -i secrets.env.op.tmpl -o homelab-secrets.env
   chmod 600 homelab-secrets.env
   ```
3. Update `scripts/bootstrap-secrets.sh` to parse the new variables and generate:
   - `tofu/terraform.tfvars` entries.
   - `stacks/<name>/.env` file with restrictive permissions (`chmod 600`).
4. Run `scripts/bootstrap-secrets.sh` and verify generated `.env` and `terraform.tfvars`.

---

### Step 5: Rolling Reboot Health Checks

1. Verify that the new container starts cleanly on boot.
2. Confirm that service restarts gracefully when its host is rebooted.
3. If the service is HA or clustered, ensure peer instance handles failover during the rolling reboot schedule.

---

### Step 6: Health Checks & SRE Probe Verification
1. Verify the container is running and healthy:
   ```bash
   pct exec <CTID> -- docker compose ps
   ```
2. Verify the workload passes the deterministic morning SRE health check (and optional instance HTTP/Docker probes under `scripts/instance/daily-sre-instance-probes.sh`):
   ```bash
   ./scripts/daily-sre-check.sh --dry-run
   ```

---

### Step 7: DevSecOps Pre-Flight & Security Auditing

1. Execute the comprehensive security test suite locally:
   ```bash
   /root/homelab-iac/scripts/scan-security.sh
   ```
2. Verify all five audit stages complete with `[✓ PASS]`:
   - Checkov IaC SAST on `tofu/ct-<name>.tf` and Docker Compose
   - Trivy vulnerability and misconfiguration analysis
   - Gitleaks secret and token leak detection
   - ShellCheck syntax analysis on any added or modified scripts
   - OpenTofu HCL formatting (`tofu fmt -check`) and validation (`tofu validate`)
3. If the workload requires an architectural exception (e.g. GPU passthrough, host port binding), document it in [`docs/SECURITY_EXCEPTIONS.md`](SECURITY_EXCEPTIONS.md) and add corresponding suppressions to [`.checkov.yaml`](../.checkov.yaml) or [`.trivyignore`](../.trivyignore).
4. Run pre-commit hooks before committing:
   ```bash
   pre-commit run --all-files
   ```
