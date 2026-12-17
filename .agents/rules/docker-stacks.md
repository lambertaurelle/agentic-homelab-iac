---
trigger: glob
globs: "stacks/**/*.yml, stacks/**/*.yaml"
description: Declarative GitOps rules for Docker Compose stacks and Watchtower reconciliation.
---

# Docker Compose Stack Rules

- **Scope Placement**:
  - Core baseline stacks: `stacks/<app>/docker-compose.yml` (generic, no private `192.168.1.x` IPs).
  - Private instance stacks: `stacks/instance/<app>/docker-compose.yml` (real LAN IPs, never `10.0.0.x`).
- **Declarative Convergence**: Never edit `/opt/<app>/docker-compose.yml` directly over SSH or run `docker run|stop|rm`. Commit desired state in Git and converge via:
  ```bash
  ./scripts/reconcile-stacks.sh --dry-run
  ./scripts/reconcile-stacks.sh --app <app>
  ```
- **Secrets Hygiene**: Keep real secrets out of Git; provide `.env.example` templates and sync runtime `.env` via `scripts/bootstrap-secrets.sh` (or `scripts/instance/bootstrap-instance-secrets.sh`).
- **Security**: Comply with Checkov Docker Compose rules (`.checkov.yaml`) and Trivy policies (`.trivy.yaml`).
