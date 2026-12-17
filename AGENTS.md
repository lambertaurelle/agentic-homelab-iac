# AGENTS.md

## Repository Overview

Declarative IaC and container stacks for Proxmox VE homelabs:
- **IaC**: OpenTofu (`tofu/`) — source of truth for LXC/VM lifecycle.
- **Stacks**: Docker Compose (`stacks/`, `stacks/instance/`).
- **Automation & Gates**: `scripts/`, `.pre-commit-config.yaml` (Checkov, Trivy, Gitleaks, ShellCheck, subnet & doc-sync checks), and `.agents/hooks.json`.
- **Docs**: Core guides (`docs/`, `README.md`) and private instance overlay (`docs/instance/`).

---

## Adaptive Context Firewall & Execution Model

Run under native **`Orchestrator (Neon)`** (or active model) with a **two-speed model** — direct execution on short tasks, isolated subagents as a context firewall on heavy/noisy work.

### 1. Fast Path (Direct Root Session — 0 Spawn)
Work directly in the main thread (using `/plan` or Plan Mode before mutations) for bounded, low-noise tasks:
- Questions, short checks (`1–2` commands), or focused edits (`1–2` files, single target).
- Use `/btw` for side lookups and `/compact <focus>` between milestones if a direct session grows.

### 2. Heavy Path & Automatic Promotion (Anti-Context-Rot Firewall)
Keep the root thread clean as a control plane and delegate to isolated subagents whenever:
- **Upfront signals (`t = 0`)**: OS/cluster upgrades (`proxmox-maintenance`, `haos-maintenance`), Day-0 bootstrap, adding/rebuilding a node, backup/restore ops, broad multi-service/Lovelace audits, or multi-target edits (`>= 3` files, `>= 2` hosts/CTs, or cross-stack `tofu/` + `stacks/` + HAOS).
- **In-flight & slow-burn automatic promotion ("Complex Mode Latch")**: On tasks that *look* short, run **at most 3 fast, bounded probes** in root (`--tail 30`, targeted `jq`, bounded `read_file` — never unfiltered dumps). The conversation **automatically promotes irreversibly into Heavy / Complex Mode** (enforced by `.agents/hooks.json` `PreInvocation` telemetry) as soon as **ANY** pre-rot threshold fires:
  1. **Intra-turn**: `> 3` tool rounds (`invocationNum >= 4`) or an unfiltered dump / debug loop is needed;
  2. **Multi-turn slow-burn**: `>= 6` user turns in the same thread;
  3. **Pre-rot token watermark**: active context (`input_tokens + cache_read_tokens`) reaches **`45k`** (far before rot; `80k`/`120k` also prompt `/compact <focus>` before auto-compaction).
- **Once promoted to Complex Mode**: (a) Root acts strictly as a clean **Orchestrator control plane** (no further direct probes/edits), (b) delegates investigation & execution to isolated subagents with a concise summary, and (c) runs a mandatory final **`@infra-auditor`** review in a fresh context on any mutation before completion.

### 3. Subagent Models & Auto-Discovered Roles
- **`Model: "inherit"`**: Analysis, planning, complex debugging, or independent post-op review.
- **`Model: "flash"`**: Mechanical or parallel execution work packages on an approved plan (always spawn a fresh instance; never `send_message` execution to an `inherit` planner).
- **Roles** (`research` / `self` for generic tasks):
  - `@proxmox-ops`: Proxmox health, drift, debug, maintenance, CT 602 offsite backup.
  - `@workload-architect`: LXC/Compose/Watchtower sizing & scaffolding.
  - `@haos-ops` *(plugin `haos-iac`)*: Bare-metal HAOS ops, YAML, Lovelace, upgrades, backups.
  - `@infra-auditor`: Read-only clean-context post-change auditor for high-stakes ops.

### 4. Plan-Before-Mutate (HITL Gate)
- Publish a reviewable `implementation_plan.md` (verified IDs + validation commands) and wait for explicit approval before mutating files or live infrastructure. Purely analytical/read-only requests are exempt.

### 5. Mandatory Definition of Done & Prod Auditor Gate
Before closing **any** mutation (even on the Fast Path, before any `git commit`):
1. **Domain & Live Validation**: Run the domain check (`tofu fmt -check && tofu validate && tofu plan` for `tofu/`, `./scripts/reconcile-stacks.sh --dry-run` for `stacks/`, `./scripts/instance/ha-api.sh POST config/core/check_config` for HAOS, unit tests for scripts/skills) + verify live state post-apply.
2. **Pre-Commit & Doc-Sync Gate**: Run `pre-commit run --files <modified_files>` (or `./scripts/check-subnet-isolation.sh && ./scripts/check-doc-sync.sh --audit`) before reporting completion.
3. **Belt-and-Suspenders Prod Review (`@infra-auditor`)**: Always invoke `@infra-auditor` (read-only fresh context) before closing any change touching prod (`tofu/`, `stacks/`, live ops scripts, or HAOS configs/automations/Lovelace — **even small Fast-Path edits**) OR any mutation in Complex Mode (`heavy_mode_latched = true`). *(Read-only requests and non-prod doc/meta Fast-Path edits are exempt.)*

---

## Execution Topology (`mgmt-devops` — CT 900)

- Agents run inside **CT 900 (`mgmt-devops`)**, not on bare-metal Proxmox or HAOS.
- Hypervisor binaries (`pct`, `pvecm`, `pvesm`, `qm`) are absent locally — route via [`scripts/pve-exec.sh`](file:///root/homelab-iac/scripts/pve-exec.sh) (`./scripts/pve-exec.sh node-1 pvecm status`) or passwordless SSH (`ssh root@node-1 ...`).
- Inspect CT 602 offsite backups non-destructively via `./scripts/inspect-backup.sh [--tail 50] [--snapshots]`.

---

## Declarative Policy & Deterministic Hooks

1. **Tier 1 — Proxmox LXC/VM (`tofu/*.tf`)**: Manage lifecycle/sizing via `tofu plan` + `tofu apply`. Imperative `pct stop|start|set|destroy` and `qm stop|destroy` are blocked by `.agents/hooks.json` (**sole exception**: ephemeral worker `CT 602` start/stop). `started = false` triggers clean ACPI SIGTERM (never run `docker compose down` beforehand). If `tofu plan` shows `to destroy` or `forces replacement`, pause and alert with CTID, hostname, irreversible data loss, and triggering attribute (`-auto-approve` is blocked).
2. **Tier 2 — Docker Stacks (`stacks/`)**: Commit changes in Git and converge via [`scripts/reconcile-stacks.sh`](file:///root/homelab-iac/scripts/reconcile-stacks.sh) (never edit `/opt/<app>/` directly or run `docker run|stop|rm`).
3. **Runtime Hooks (`.agents/hooks.json`)**: `PreToolUse` (`scripts/agent-safety-hook.sh`) deterministically enforces Tier 1/2 & upstream safety; `PreInvocation` (`scripts/agent-context-firewall.sh`) auto-promotes the root into Complex Mode (`>= 4` invocations, `>= 6` user turns, or `45k/80k/120k` active tokens) before context rot.

---

## Core vs. Instance Isolation & Zero Doc-Drift

- **Core (`upstream` = `agentic-homelab-iac`)**: `tofu/ct-*.tf`, `stacks/<app>/`, `scripts/*.sh`, `docs/*.md`, `.agents/{agents,plugins,rules,hooks.json}`. Never hardcode `192.168.1.x` (use `NODE1_IP`, `LAN_SUBNET_CIDR`).
- **Instance (`origin` = `homelab-iac`)**: `tofu/instance-ct-*.tf`, `stacks/instance/`, `scripts/instance/`, `docs/instance/`, `.agents/instance/`. Never use `10.0.0.x`. See [`docs/instance/AGENTS.md`](file:///root/homelab-iac/docs/instance/AGENTS.md) for instance governance and `INVENTORY.md` sync (HAOS invariants auto-load via plugin `haos-iac`).
- **Zero Upstream Leak**: Never push `*/instance/*`, `instance-*`, or `.agents/plugins.json` to `upstream`; force-push and branch deletion on `upstream` are forbidden.
- **Zero Doc-Drift**: Every code/infra edit MUST update its matching doc (`docs/*.md`, `README.md`, or `docs/instance/INVENTORY.md`) in the same commit — enforced automatically on commit/push by `check-subnet-isolation.sh` and `check-doc-sync.sh` (`--git-hook`, `--audit`).
- **Alignment**: Use `/grill-me` on ambiguous designs; `/skill-creator` or `writing-for-agents` for skills.
