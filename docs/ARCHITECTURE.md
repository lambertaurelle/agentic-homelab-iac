# Homelab Infrastructure Architecture & Topology

Declarative, high-availability, agentic-first homelab infrastructure architecture running on Proxmox VE, managed with OpenTofu, containerized via LXC and Docker Compose, and automated with Google Antigravity.

---

## 🏗 Physical & Compute Topology

The architecture supports flexible topologies ranging from a **single mini-PC** to an **N-node high-availability Proxmox VE cluster** with shared API control plane, deterministic networking, and optional centralized NAS storage.

```mermaid
graph TB
    subgraph WAN ["External Access & Ingress"]
        Internet(("Public Internet"))
        CF["Cloudflare Edge / Zero Trust"]
    end

    subgraph Cluster ["Proxmox VE Hypervisor Layer (1 to N Nodes)"]
        subgraph ControlPlane ["Control Plane (CT 900)"]
            CT900["CT 900: mgmt-devops<br/>• OpenTofu CLI Engine<br/>• Antigravity AI Pair Programmer"]
        end

        subgraph CoreBaseline ["Day-0 Core Baseline Services"]
            CT501["CT 501: AdGuard Home (Primary DNS / DHCP)"]
            CT510["CT 510: Cloudflare Tunnel (Primary Ingress)"]
            CT520["CT 520: Tailscale Subnet Router & SSH Bastion (VPN)"]
            SRE["daily-sre-check.sh (Zero-Token SRE & Discord Alerts)"]
            CT602["CT 602: Offsite Cloud Backup (Restic/Rclone Differential Engine)"]
        end

        subgraph DynamicWorkloads ["Dynamic Workload Archetypes"]
            App1["Custom Apps (e.g. CT 701 with Watchtower CD)"]
            App2["Third-Party Stacks (e.g. Immich, Plex, Vaultwarden)"]
            App3["Native Services (e.g. WireGuard, AdGuard replica)"]
        end
    end

    subgraph StorageLayer ["Storage Layer (Local / NAS / Cloud)"]
        LocalStorage[("Local Storage Pools<br/>local-lvm / local-zfs")]
        SharedNAS[("Optional Centralized NAS<br/>NFS / SMB / PBS Snapshots")]
        CloudRemote[("Encrypted Cloud Remote<br/>pCloud / S3 / B2 / GDrive")]
    end

    Internet -->|Zero Trust Tunnel| CF
    CF --> CT510
    CT900 <--> CoreBaseline
    CT900 <--> DynamicWorkloads

    Cluster --- LocalStorage
    Cluster --- SharedNAS
    CT602 -.->|Streaming Encrypted Chunks| CloudRemote
```

> 💡 **Instance-Specific Private Overlays**: Custom hardware configurations, personal container stacks, and specialized scripts reside in dedicated `instance/` subdirectories or `instance-` prefixes (ignored on the public starter template):
> - **Documentation & Agent Overlay ([`docs/instance/`](instance/))**: [Physical Node Specs](instance/TOPOLOGY.md), [Container Inventory & Allocation Matrix](instance/INVENTORY.md), [Storage & Backup Schedules](instance/STORAGE_AND_BACKUPS.md), and [Instance Subagents Registry](instance/AGENTS.md).
> - **OpenTofu Container Overlay (`tofu/instance-ct-*.tf`)**: Private LXC container definitions.
> - **Stacks Overlay ([`stacks/instance/`](../stacks/instance/))**: Private Docker Compose stacks (e.g. Vaultwarden, Media Server, Custom App).
> - **Scripts Overlay ([`scripts/instance/`](../scripts/instance/))**: Custom host installer scripts and maintenance hooks.
> - **AI Agents & Skills Overlay (`.agents/instance/`)**: Private subagent definitions (`agents/`) and hardware plugins (`plugins/`).

---

## 🔄 Topology Flexibility & Node Decoupling

The OpenTofu architecture is fully decoupled from physical hostnames and node counts via declarative variables (`tofu/variables.tf`):
- **`utility_node_name`** (Default: `node-1` or `pve`): Hosts cluster lead services, DNS master, ingress primary, offsite backups, and management workspaces.
- **`compute_node_name`** (Default: `node-2` or `pve`): Hosts compute-heavy services, media transcoding, and application stacks.
- **`edge_node_name` / `edge_node_address`** (Optional, default: `""`): Dedicated 3rd node (`node-3`) for edge/AI compute workloads (e.g. OpenVINO iGPU/NPU vision, dedicated databases), enabled conditionally in `tofu/providers.tf` and all core scripts when `NODE3_IP` is set.
- **`app_node_name`** (Default: `node-2` or `pve`): Default target node for standalone application containers (kept stable during 3-node expansion to avoid moving existing containers).

```text
┌────────────────────────────────────────────────────────────────────────┐
│                        Proxmox VE Cluster Layouts                      │
├───────────────────────┬────────────────────────┬───────────────────────┤
│   Single-Node Setup   │   Dual-Node Setup      │   Three-Node Scale    │
├───────────────────────┼────────────────────────┼───────────────────────┤
│ utility_node = "pve"  │ utility_node = node-1  │ utility_node = node-1 │
│ compute_node = "pve"  │ compute_node = node-2  │ compute_node = node-2 │
│ edge_node    = ""     │ edge_node    = ""      │ edge_node    = node-3 │
│ (All CTs on 1 host)   │ (Utility + Compute)    │ (Quorum 3/3 + Edge AI)│
└───────────────────────┴────────────────────────┴───────────────────────┘
```

In a single-node environment, setting all three variables to your single Proxmox node allows the entire stack to deploy seamlessly without code modifications.

---

## 📦 Workload Archetypes & Sizing

Workloads onboarded via `@workload-architect` and `scripts/scaffold-app.sh` map to three standard architectural patterns:

| Archetype | Description | Deployment & Update Mechanism | Resource Profile |
| :--- | :--- | :--- | :--- |
| **Type 1: Custom In-House Application** | Personal Git repositories with continuous deployment | In-cluster **Watchtower sidecar** (polls GHCR every 60s or authenticated webhook) | `2 Cores`, `2048 MB RAM`, `20 GB Disk` |
| **Type 2: Third-Party Application Stack** | Standard off-the-shelf Docker Compose stacks (e.g. Immich, Plex, Vaultwarden) | Nightly automated maintenance engine (`scripts/update-cluster-stack.sh` at 05:00 AM) | Sized per workload profile (2-6 Cores, 2-8 GB RAM, optional `/dev/dri` GPU) |
| **Type 3: Native Bare-Metal Service** | Native Debian `.deb` packages or systemd daemons running directly inside an LXC | Debian `apt-get` upgrades via automated maintenance engine | Minimal footprint (`1-2 Cores`, `512-1024 MB RAM`) |

---

## 🛡 High Availability & Redundancy Design

### 1. Dual-Node Active-Active DNS & DHCP Failover
- **Primary DNS / DHCP Server**: `adguard-primary` (CT 501 on Utility Node).
- **Secondary DNS Replica**: `adguard-secondary` (CT 502 on Compute Node).
- **Synchronization**: `adguardhome-sync` synchronizes DNS filters, rewrites, and static DHCP leases between CT 501 and CT 502 every 5 minutes.
- **Failover**: Both DNS server IPs are broadcast to DHCP clients via DHCP Option 6. If either hypervisor restarts, DNS resolution remains uninterrupted.

### 2. Dual-Node Active-Active Cloudflare Ingress
- Two independent `cloudflared` instances (CT 510 on Utility Node and CT 511 on Compute Node) join the same Cloudflare Zero Trust Tunnel connector pool.
- Cloudflare edge automatically balances ingress requests across both nodes and fails over instantly if either node is offline.

### 3. Startup Boot Order Hierarchy
During host reboot or recovery, LXC containers start in strict dependency order:
1. **Order 1 (Delay: 0s)**: Core network & DNS resolver (`CT 501`, `CT 502`).
2. **Order 2 (Delay: 5s)**: External ingress & VPN layer (`CT 510`, `CT 511`, `CT 520`).
3. **Order 3 (Delay: 10s)**: Application workloads (app containers).
4. **Host Default**: Management Workspace (`CT 900`).

### 4. Morning SRE Proactive Agent & Event-Driven Observability
- **Engine (`scripts/daily-sre-check.sh`)**: Runs daily at 06:00 AM inside Management Workspace (`mgmt-devops`, CT 900; supports `--dry-run` for local verification).
- **Zero-Token Routine Probing**: Executes deterministic local bash probes across the cluster (Quorum status, Disk/RAM utilization, VZDump backup completion at 03:00, Offsite pCloud backup completion at 03:45, systemd upgrade logs, Docker crashloop detection, AdGuard DNS resolution, OpenTofu state drift detection, code-documentation synchronization, and nocturnal security scan status in `/var/log/homelab-security-scan.json`).
- **Consolidated Daily Green Summary (100% RAS)**: If all probes report healthy, dispatches a single consolidated green Discord embed (`✅ Homelab Daily Consolidated Summary — All Checks Passed`) consuming 0 LLM tokens, while upstream Proxmox `default-matcher` (`warning,error,unknown`), `run-offsite-backup.sh` (`OFFSITE_NOTIFY_ON_SUCCESS=false`), and `scan-security.sh --discord-on-fail` remain quiet on routine success.
- **Autonomous Incident Remediation Loop**: If any anomaly is detected, automatically triggers `agy --mode plan --model gemini-pro-orchestrator-neon` (or `${ANTIGRAVITY_MODEL}`) to spawn a dedicated, isolated Antigravity incident conversation that publishes a commentable `implementation_plan.md` UI artifact (via Gate 1 `exit_plan_mode` publication-only handoff) and notifies the operator via a red Discord alert containing the incident ID.
- **Remote Control Web UI Promotion**: Automated Phase 1 `agy --mode plan` incident and doc-drift sessions are promoted into the Remote Control Web UI in real time via `scripts/promote-agy-conversation.sh` (`UpdateConversationAnnotations` local Connect RPC setting `title` and `interactivelyResumed: true` with CSRF header passed over stdin via `curl -H @-`, post-RPC verification of `title` via `GetConversation` and `interactively_resumed:true` on disk, and atomic `.pbtxt` fallback) without restarting the `antigravity-cli-daemon` service.
- Provides lightweight, event-driven deterministic observability with zero idle polling overhead.


---

## 🔐 Security Architecture & DevSecOps Governance

The homelab infrastructure enforces a proactive, multi-tier **Defense-in-Depth** security posture:

```mermaid
graph TD
    subgraph DevSecOps ["DevSecOps Governance Pipeline"]
        L1["Layer 1: Secret Exfiltration Gate<br/>• 1Password local runtime injection<br/>• Git staging Gitleaks & key detection"]
        L2["Layer 2: IaC SAST & Static Policy<br/>• Checkov OpenTofu HCL rules<br/>• Checkov Docker Compose CIS rules"]
        L3["Layer 3: SCA & Vulnerability Auditing<br/>• Trivy vulnerability scanner<br/>• Trivy filesystem & misconfig scanner"]
        L4["Layer 4: Code Quality & Shell Hygiene<br/>• ShellCheck bash linter<br/>• tofu fmt -check & tofu validate"]
        L1 --> L2 --> L3 --> L4
    end

    subgraph Boundaries ["Boundary Controls & Runtime Isolation"]
        ZT["Ingress: Cloudflare Zero Trust Tunnels<br/>0 Open Inbound Firewall Ports"]
        Unpriv["Unprivileged LXC Execution<br/>Shifted UIDs (100000+)"]
        Priv["Controlled Privileged Passthrough<br/>Scanned GPU & TUN devices"]
    end

    L4 --> Boundaries
    Boundaries --> Reg["Central Risk Acceptance Register<br/>docs/SECURITY_EXCEPTIONS.md"]
```

### DevSecOps Layers
1. **Layer 1: Secret Exfiltration Gate**: 1Password CLI (`op`), Gitleaks, `.gitignore`, and GitHub Secret Push Protection guarantee zero credentials enter git.
2. **Layer 2: IaC SAST & Static Policy**: Checkov (`.checkov.yaml`) audits OpenTofu HCL and Docker Compose YAML against CIS benchmarks.
3. **Layer 3: Dependency SCA**: Trivy (`.trivy.yaml`) scans packages and container layers for known CVEs.
4. **Layer 4: Code Hygiene & Doc Sync**: ShellCheck, `tofu fmt`, `tofu validate`, `check-subnet-isolation.sh`, and `check-doc-sync.sh` run automatically on every commit via `.pre-commit-config.yaml`.
5. **Layer 5: Deterministic Agent Runtime Guardrails**: Antigravity lifecycle hooks (`.agents/hooks.json`) enforce zero-token safety boundaries (`scripts/agent-safety-hook.sh` on `PreToolUse`) and adaptive anti-context-rot telemetry (`scripts/agent-context-firewall.sh` on `PreInvocation`).

---

## ☁️ Differential Cloud Offsite Backup Architecture (CT 602)

The architecture includes a declarative, ephemeral offsite cloud backup pipeline ensuring multi-tier disaster recovery:
- **Tier 1 (Local Rapid Recovery)**: Daily local/NAS VZDump container snapshots at 03:00 AM (< 5 min RTO).
- **Tier 2 (Offsite Cloud Disaster Recovery)**: Ephemeral worker container (`CT 602: offsite-backup`) streams deduplicated, client-side encrypted snapshots and dataset targets to offsite cloud storage at 03:45 AM.

### Architectural Principles
1. **Zero-Knowledge Client-Side Encryption**: AES-256 encryption via Restic occurs entirely in memory before chunks leave the hypervisor; cloud providers never receive plaintext.
2. **Provider-Agnostic Backend**: Leverages Rclone as a local REST translation bridge, supporting pCloud, Backblaze B2, AWS S3, Google Drive, and generic WebDAV/SFTP endpoints.
3. **Content-Defined Chunking (CDC)**: In-memory differential deduplication minimizes bandwidth and upload times, transmitting only changed byte blocks.
4. **Ephemeral Lifecycle**: CT 602 boots via host cron, executes streaming backups of all enabled targets, audits cloud storage quota via `rclone about`, dispatches Discord embeds on failure or quota warning (`>= 85%`) (quiet on routine success unless `--notify-success` / `OFFSITE_NOTIFY_ON_SUCCESS=true`), and automatically issues `poweroff`.
5. **Declarative Target Management**: Targets are configured declaratively in `config/backup-targets.yaml` (with instance overlays taking precedence) and managed via the `manage-backup-targets.sh` CLI.
