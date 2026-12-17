---
trigger: glob
globs: "tofu/*.tf"
description: OpenTofu safety invariants, naming conventions, validation sequence, and destruction HITL gate.
---

# OpenTofu Infrastructure Rules

- **Naming & Scope**:
  - Public baseline containers: `tofu/ct-<app>.tf` (never hardcode `192.168.1.x`; use variables).
  - Private instance containers: `tofu/instance-ct-<app>.tf` (always use real LAN subnet, never `10.0.0.x`).
- **Validation Sequence**: After any `.tf` edit, run from `tofu/`:
  ```bash
  tofu fmt -check
  tofu validate
  tofu plan -compact-warnings
  ```
- **Destruction / Replacement HITL Gate**: If `tofu plan` contains `to destroy` or `forces replacement` on any existing container or persistent disk, stop immediately, highlight CTID + hostname + triggering attribute + irreversible data loss, and wait for explicit user approval. Never pass `-auto-approve`.
- **Lifecycle**: Toggle `started = false|true` in HCL to stop/start LXCs cleanly (ACPI SIGTERM). Do not run `docker compose down` over SSH beforehand.
- **Doc Sync**: Any container add/remove/resize/IP/unprivileged change MUST update `docs/instance/INVENTORY.md` (for instance) or `docs/*.md` (for core) in the same commit, verified via `./scripts/check-doc-sync.sh --audit`.
