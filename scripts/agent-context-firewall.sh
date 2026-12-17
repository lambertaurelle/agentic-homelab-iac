#!/usr/bin/env bash
# ==============================================================================
# Antigravity PreInvocation Hook — Adaptive Context Firewall & Complex-Mode Latch
# ==============================================================================
# Runs in the ROOT conversation only (never fires inside subagents: step 0 has
# source="SYSTEM" / type="SYSTEM_MESSAGE"). Automatically promotes a "simple"
# conversation into Heavy / Complex Mode BEFORE context rot or auto-compaction
# as soon as ANY of 3 deterministic signals triggers:
#   - Signal A (Intra-turn):   invocationNum >= 4 (> 3 tool rounds in one turn)
#   - Signal B (Slow-burn):    user_turns >= 6 (cumulative USER_INPUT turns)
#   - Signal C (Pre-rot size): active context (input_tokens + cache_read_tokens,
#                              with transcript_full.jsonl byte-size fallback)
#                              crosses 45k (pre-rot), 80k (pre-compaction), or
#                              120k (critical before auto-compaction).
#
# Once promoted (heavy_mode_latched=true):
#   - Orders Root to act strictly as Orchestrator + delegate to subagents +
#     run mandatory final @infra-auditor review on mutations.
#   - On subsequent user turns (inv_num == 0), emits a single 1-line reminder
#     without spamming sub-invocations (inv_num >= 1).
#
# Debounce state: <artifactDirectoryPath>/scratch/.context_firewall_state.json
# Strictly emits PreInvocationHookResult protojson on stdout and exits 0.
# ==============================================================================
set -euo pipefail

# shellcheck disable=SC2016
exec python3 -c '
import json
import os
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

conv_id = payload.get("conversationId") or ""
inv_num = payload.get("invocationNum", 0)
transcript_path = payload.get("transcriptPath") or ""
artifact_dir = payload.get("artifactDirectoryPath") or ""

if not isinstance(inv_num, int) or not conv_id:
    emit({})

# 1. Inspect transcript.jsonl: root-only guard, user_turns count, exact active tokens
user_turns = 0
active_ctx = 0

if transcript_path and os.path.isfile(transcript_path):
    try:
        first_checked = False
        with open(transcript_path, "r", encoding="utf-8", errors="replace") as f:
            for raw_line in f:
                line = raw_line.strip()
                if not line:
                    continue
                try:
                    step = json.loads(line)
                except Exception:
                    continue
                if not isinstance(step, dict):
                    continue
                if not first_checked:
                    first_checked = True
                    # Subagents always start at step 0 with SYSTEM / SYSTEM_MESSAGE
                    if step.get("source") == "SYSTEM" or step.get("type") == "SYSTEM_MESSAGE":
                        emit({})
                if step.get("type") == "USER_INPUT" and step.get("source") == "USER_EXPLICIT":
                    user_turns += 1
                if step.get("type") == "PLANNER_RESPONSE":
                    in_tok = step.get("input_tokens")
                    cache_tok = step.get("cache_read_tokens")
                    if isinstance(in_tok, int) or isinstance(cache_tok, int):
                        total = (in_tok if isinstance(in_tok, int) else 0) + (
                            cache_tok if isinstance(cache_tok, int) else 0
                        )
                        if total > 0:
                            active_ctx = total
    except Exception:
        emit({})

# Fallback token estimate if no PLANNER_RESPONSE token telemetry is present yet
if active_ctx == 0 and transcript_path:
    try:
        full_path = os.path.join(os.path.dirname(transcript_path), "transcript_full.jsonl")
        target = full_path if os.path.isfile(full_path) else transcript_path
        if os.path.isfile(target):
            active_ctx = os.path.getsize(target) // 4
    except Exception:
        active_ctx = 0

# 2. Load idempotent debounce & latch state
state_path = ""
state = {}
if artifact_dir:
    state_path = os.path.join(artifact_dir, "scratch", ".context_firewall_state.json")
    try:
        if os.path.isfile(state_path):
            with open(state_path, "r", encoding="utf-8") as f:
                loaded = json.load(f)
                if isinstance(loaded, dict):
                    state = loaded
    except Exception:
        state = {}

conv_state = state.get(conv_id)
if not isinstance(conv_state, dict):
    conv_state = {}

conv_state.setdefault("triage_alerted", False)
conv_state.setdefault("heavy_mode_latched", False)
conv_state.setdefault("ctx_bucket", 0)
conv_state.setdefault("last_reminded_turn", 0)

def save_state():
    if not state_path:
        return
    try:
        os.makedirs(os.path.dirname(state_path), exist_ok=True)
        state[conv_id] = conv_state
        with open(state_path, "w", encoding="utf-8") as f:
            json.dump(state, f)
    except Exception:
        pass

state_dirty = False

# Reset per-turn triage alert at turn start (DO NOT exit early — evaluate inter-turn & token watermarks!)
if inv_num == 0 and conv_state["triage_alerted"]:
    conv_state["triage_alerted"] = False
    state_dirty = True

# Re-arm token watermarks if /compact reduced active context below 35k
if 0 < active_ctx < 35000 and conv_state["ctx_bucket"] > 0:
    conv_state["ctx_bucket"] = 0
    state_dirty = True

# 3. Evaluate the 3 pre-rot triggers
bucket = 0
for threshold in (120000, 80000, 45000):
    if active_ctx >= threshold:
        bucket = threshold
        break

trigger_intra = (inv_num >= 4 and not conv_state["triage_alerted"])
trigger_turns = (user_turns >= 6 and not conv_state["heavy_mode_latched"])
trigger_ctx = (bucket > conv_state["ctx_bucket"])

reasons = []
if trigger_intra:
    conv_state["triage_alerted"] = True
    state_dirty = True
    reasons.append(f"invocation #{inv_num} (> 3 sondes dans le tour)")
if user_turns >= 6 and (trigger_turns or (not conv_state["heavy_mode_latched"])):
    reasons.append(f"tour utilisateur #{user_turns} (>= 6 tours cumulés)")
if trigger_ctx:
    conv_state["ctx_bucket"] = bucket
    state_dirty = True
    reasons.append(f"contexte actif ~{active_ctx // 1000}k tokens (palier {bucket // 1000}k)")

newly_promoted = False
if (trigger_intra or trigger_turns or bucket >= 45000) and not conv_state["heavy_mode_latched"]:
    conv_state["heavy_mode_latched"] = True
    newly_promoted = True
    state_dirty = True

messages = []

if newly_promoted:
    conv_state["last_reminded_turn"] = user_turns
    state_dirty = True
    reason_str = "; ".join(reasons) if reasons else f"contexte ~{active_ctx // 1000}k tok"
    msg = (
        f"[CONTEXT FIREWALL — PROMOTION AUTOMATIQUE EN MODE CHANTIER COMPLEXE | {reason_str}] "
        "Seuil pré-rot franchi avant dégradation du contexte. Requalifie immédiatement la tâche "
        "en Voie Lourde : (1) le Root bascule en pur Orchestrateur Plan de Contrôle et stoppe "
        "les sondes/éditions directes ; (2) délègue investigation et exécution à des sous-agents "
        "isolés (@proxmox-ops, @haos-ops, @workload-architect ou research/self) ; "
        "(3) active obligatoirement un audit final @infra-auditor en contexte vierge sur toute "
        "mutation avant clôture."
    )
    if bucket >= 80000:
        msg += (
            f" Contexte élevé (~{active_ctx // 1000}k tok) : recommande aussi "
            "`/compact <focus>` avant l'\''auto-compaction."
        )
    messages.append(msg)
elif conv_state["heavy_mode_latched"]:
    if trigger_ctx and bucket >= 80000:
        conv_state["last_reminded_turn"] = user_turns
        state_dirty = True
        severity = "CRITIQUE AVANT AUTO-COMPACTION" if bucket >= 120000 else "PRÉ-COMPACTION"
        messages.append(
            f"[CONTEXT FIREWALL — {severity} (~{active_ctx // 1000}k tok, tour #{user_turns})] "
            "Mode Complexe actif : 0 commande bruyante en Root (délégation sous-agents + "
            "@infra-auditor obligatoires) et propose immédiatement `/compact <focus>` à l'\''utilisateur."
        )
    elif trigger_intra:
        conv_state["last_reminded_turn"] = user_turns
        state_dirty = True
        messages.append(
            f"[CONTEXT FIREWALL — RAPPEL ESCALADE (inv #{inv_num}, ~{active_ctx // 1000}k tok)] "
            "Mode Complexe déjà actif : stoppe les sondes directes en Root et délègue immédiatement "
            "à un sous-agent isolé (+ audit final @infra-auditor sur mutation)."
        )
    elif inv_num == 0 and user_turns > conv_state["last_reminded_turn"]:
        conv_state["last_reminded_turn"] = user_turns
        state_dirty = True
        messages.append(
            f"[CONTEXT FIREWALL — MODE COMPLEXE ACTIF (~{active_ctx // 1000}k tok, tour #{user_turns})] "
            "Root = Orchestrateur : déléguer exploration/exécution aux sous-agents isolés + "
            "audit final @infra-auditor requis sur toute mutation."
        )

if state_dirty:
    save_state()

if not messages:
    emit({})

emit({
    "injectSteps": [
        {
            "systemMessage": {
                "systemMessage": "\n".join(messages),
            }
        }
    ]
})
'
