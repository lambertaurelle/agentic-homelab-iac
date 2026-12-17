#!/usr/bin/env bash
# ==============================================================================
# Antigravity PreToolUse Safety Hook (Zero-Token Deterministic Guardrail)
# ==============================================================================
# Enforces non-negotiable homelab declarative policies before run_command executes:
#   - DENY: imperative pct/qm lifecycle (except ephemeral CT 602 start/stop)
#   - DENY: tofu apply/destroy with -auto-approve
#   - DENY: imperative docker run/stop/rm or docker compose down via SSH/pct
#   - DENY: direct write edits to /opt/ over SSH/pct exec
#   - DENY: force-push or branch deletion targeting upstream remote
#   - FORCE_ASK: live tofu apply/destroy, HAOS updates/restarts/restores,
#                rolling reboots, and bulk LXC restores
#
# Protocol: reads Antigravity PreToolUse JSON from stdin, writes strict
# protojson response on stdout, and always exits 0.
# ==============================================================================
set -euo pipefail

# shellcheck disable=SC2016
exec python3 -c '
import json
import re
import sys

def emit(obj):
    sys.stdout.write(json.dumps(obj, ensure_ascii=False) + "\n")
    sys.exit(0)

try:
    payload = json.load(sys.stdin)
except Exception:
    emit({})

if not isinstance(payload, dict):
    emit({})

tool_call = payload.get("toolCall")
if not isinstance(tool_call, dict) or tool_call.get("name") != "run_command":
    emit({})

args = tool_call.get("args")
cmd = args.get("CommandLine", "") if isinstance(args, dict) else ""
if not isinstance(cmd, str) or not cmd.strip():
    emit({})

# 1. DENY: Imperative Proxmox LXC/VM lifecycle (sole exception: ephemeral CT 602 start/stop)
pct_matches = list(re.finditer(
    r"\bpct\s+(stop|start|shutdown|reboot|set|destroy|resize|move_volume)\b(?:\s+(\d+))?",
    cmd,
))
for m in pct_matches:
    action, ctid = m.group(1), m.group(2)
    if action in ("start", "stop") and ctid == "602":
        continue
    emit({
        "decision": "deny",
        "reason": (
            f"Politique déclarative Tier 1 : `pct {action}` est interdit "
            "(exception unique : worker éphémère CT 602 start/stop). "
            "Modifier tofu/*.tf et appliquer via `tofu plan` + `tofu apply`."
        ),
    })

if re.search(r"\bqm\s+(stop|shutdown|destroy|set|reboot)\b", cmd):
    emit({
        "decision": "deny",
        "reason": (
            "Politique déclarative Tier 1 : les commandes impératives `qm` "
            "sont interdites. Déclarer le changement dans OpenTofu (`tofu/`)."
        ),
    })

# 2. DENY: Autonomous OpenTofu apply/destroy with -auto-approve
if re.search(r"\btofu\s+(apply|destroy)\b", cmd) and re.search(r"(?:^|\s)--?auto-approve(?:\s|$)", cmd):
    emit({
        "decision": "deny",
        "reason": (
            "HITL obligatoire : `tofu apply/destroy -auto-approve` est interdit. "
            "Exécuter `tofu plan` puis appliquer avec validation utilisateur explicite."
        ),
    })

# 3. DENY: Imperative Docker lifecycle or direct /opt/ writes over SSH/pct exec
if re.search(r"\bdocker\s+(run|stop|rm|kill)\b", cmd) or re.search(r"\bdocker\s+compose\s+down\b", cmd):
    emit({
        "decision": "deny",
        "reason": (
            "Politique déclarative Tier 2 : `docker run/stop/rm` et `docker compose down` "
            "manuels sont interdits. Utiliser Git (`stacks/`) + `./scripts/reconcile-stacks.sh`, "
            "ou `started = false` dans OpenTofu pour un arrêt propre ACPI."
        ),
    })

if re.search(r"\b(ssh|pve-exec\.sh|pct\s+exec)\b", cmd) and re.search(
    r"(?:>|>>|\btee\b|\bsed\s+-i\b|\bcat\s+<<).*?/opt/", cmd
):
    emit({
        "decision": "deny",
        "reason": (
            "Politique déclarative Tier 2 : édition directe dans `/opt/` interdite. "
            "Modifier `stacks/<app>/` dans Git puis lancer `./scripts/reconcile-stacks.sh`."
        ),
    })

# 4. DENY: Force-push or branch deletion on upstream remote
if re.search(r"\bgit\b.*\bpush\b", cmd) and re.search(r"\bupstream\b", cmd):
    if re.search(r"(?:^|\s)(--force|--force-with-lease|-f|--delete)(?:\s|$)", cmd) or re.search(
        r"\bupstream\s+:[a-zA-Z0-9._/-]+", cmd
    ):
        emit({
            "decision": "deny",
            "reason": (
                "Protection upstream : force-push et suppression de branche sur "
                "`upstream` sont strictement interdits."
            ),
        })

# 5. FORCE_ASK: High-impact live mutations requiring explicit confirmation
is_dry_or_help = bool(re.search(r"(?:^|\s)(--dry-run|--help|-h)(?:\s|$)", cmd))

if re.search(r"\btofu\s+(apply|destroy)\b", cmd):
    emit({
        "decision": "force_ask",
        "reason": "Mutation OpenTofu live détectée (`tofu apply/destroy`) : vérifier le plan et confirmer explicitement.",
    })

if re.search(r"\bha\s+(core|os|supervisor|addons)\s+(update|restart|rebuild)\b", cmd) or re.search(
    r"\bha\s+backups\s+restore\b", cmd
):
    emit({
        "decision": "force_ask",
        "reason": "Opération critique sur Home Assistant OS (update/restart/restore) : confirmation explicite requise.",
    })

if not is_dry_or_help and re.search(r"\b(scheduled-reboot\.sh|restore-all-lxc\.sh)\b", cmd):
    emit({
        "decision": "force_ask",
        "reason": "Opération critique sur le cluster (reboot ou restauration LXC) : confirmation explicite requise.",
    })

emit({})
'
