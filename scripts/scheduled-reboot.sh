#!/usr/bin/env bash
# ==============================================================================
# Homelab Safety-First Scheduled Rolling Reboot Engine
# ==============================================================================
# Target Schedule:
#   - Node 1 (node-1): Sunday 05:15 AM
#   - Node 2 (node-2): Monday 05:15 AM
#   - Node 3 (node-3, optional): Tuesday 05:15 AM
#
# Pre-Reboot Safety Guards:
#   1. Peer Nodes Ping Reachability (all active peers + cluster quorum preserved).
#   2. Peer AdGuard DNS Resolution:
#      - On node-1: Validates DNS query against secondary AdGuard.
#      - On node-2: Validates DNS query against primary AdGuard.
#      - On node-3: Validates DNS query against primary OR secondary AdGuard.
#   3. Active Operations Check (VZDump backup, CT 602 offsite streaming, update-cluster-stack.sh).
#   4. Aborts safely if peer or operations unhealthy and alerts via Discord.
#   5. If all guards pass, executes disk sync & systemctl reboot.
#   6. Supports --dry-run / --check to test health checks without rebooting.
# ==============================================================================
set -euo pipefail

# Ensure sbin directories are in PATH even when invoked from minimal cron environments
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# Dynamic configuration sourcing
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [ -f "${REPO_ROOT}/secrets.env" ]; then
    # shellcheck disable=SC1091
    . "${REPO_ROOT}/secrets.env"
elif [ -f "${REPO_ROOT}/homelab-secrets.env" ]; then
    # shellcheck disable=SC1091
    . "${REPO_ROOT}/homelab-secrets.env"
fi

if [ -f "${SCRIPT_DIR}/lib/common.sh" ]; then
    # shellcheck disable=SC1091
    . "${SCRIPT_DIR}/lib/common.sh"
fi

LOG_FILE="/var/log/homelab-reboot.log"
DRY_RUN=false
FORCE_NODE=""
TEST_DOMAIN="google.com"

# Configuration map
NODE1_IP="${NODE1_IP:-10.0.0.10}"
NODE2_IP="${NODE2_IP:-10.0.0.20}"
NODE3_IP="${NODE3_IP:-}"
EDGE_NODE_NAME="${EDGE_NODE_NAME:-node-3}"
PRIMARY_ADGUARD_IP="${ADGUARD_PRIMARY_IP:-${PRIMARY_ADGUARD_IP:-10.0.0.201}}"
SECONDARY_ADGUARD_IP="${ADGUARD_SECONDARY_IP:-${SECONDARY_ADGUARD_IP:-10.0.0.202}}"

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run|--check|-n)
            DRY_RUN=true
            shift
            ;;
        --node)
            FORCE_NODE="$2"
            shift 2
            ;;
        --domain)
            TEST_DOMAIN="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --dry-run, --check, -n   Run health checks without triggering reboot"
            echo "  --node <node-1|node-2|node-3>  Explicitly specify host identity"
            echo "  --domain <domain>        Domain name for peer DNS test (default: google.com)"
            echo "  -h, --help               Show this help message"
            exit 0
            ;;
        *)
            echo "[-] Unknown option: $1" >&2
            echo "Run '$0 --help' for usage." >&2
            exit 1
            ;;
    esac
done

# Ensure log directory and file
mkdir -p "$(dirname "${LOG_FILE}")"
touch "${LOG_FILE}" 2>/dev/null || true

# Note: Use bash -ef directly; command substitution $(stat ... /proc/self/fd/1) redirects fd 1 to a pipe.
STDOUT_IS_LOG=false
if [ -e /proc/self/fd/1 ] && [ -e "${LOG_FILE}" ] && [ /proc/self/fd/1 -ef "${LOG_FILE}" ]; then
    STDOUT_IS_LOG=true
fi

# Logging helper
log() {
    local timestamp
    timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local message="[$timestamp] $1"
    echo -e "$message"
    if [ "${STDOUT_IS_LOG}" != "true" ] && [ -w "${LOG_FILE}" ]; then
        echo -e "$message" >> "${LOG_FILE}"
    fi
}

log_header() {
    log "=============================================================================="
    log "  $1"
    log "=============================================================================="
}

DISCORD_WEBHOOK="${DISCORD_MONITORING_WEBHOOK_URL:-${DISCORD_WEBHOOK_URL:-}}"

send_reboot_abort_alert() {
    local reason_title="$1"
    local reason_desc="$2"
    local color="${3:-15105570}" # Orange by default

    if [ -z "${DISCORD_WEBHOOK}" ] || [ "${DRY_RUN}" = true ]; then
        return 0
    fi

    local payload
    payload=$(python3 -c "
import json, sys
data = {
    'embeds': [{
        'title': sys.argv[1],
        'description': sys.argv[2],
        'color': int(sys.argv[3]),
        'fields': [
            {'name': 'Node', 'value': sys.argv[4], 'inline': True},
            {'name': 'Scheduled Time', 'value': '05:15 AM', 'inline': True}
        ],
        'footer': {'text': 'Homelab High Availability Engine • scheduled-reboot.sh'}
    }]
}
print(json.dumps(data))
" "${reason_title}" "${reason_desc}" "${color}" "${CURRENT_NODE}" 2>/dev/null || true)

    if [ -n "${payload}" ]; then
        curl -s -S -X POST -H "Content-Type: application/json" -H "User-Agent: Homelab-Ops/1.0" -d "${payload}" "${DISCORD_WEBHOOK}" >/dev/null 2>&1 || true
    fi
}

# Determine Current Node
if [ -n "${FORCE_NODE}" ]; then
    CURRENT_NODE="${FORCE_NODE}"
else
    HOST_DETECT=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo "")
    if [[ "$HOST_DETECT" == "node-1" ]] || [[ "$HOST_DETECT" == "${UTILITY_NODE_NAME:-node-1}" ]] || (ip -o addr show 2>/dev/null | grep -qwF "${NODE1_IP}"); then
        CURRENT_NODE="node-1"
    elif [[ "$HOST_DETECT" == "node-2" ]] || [[ "$HOST_DETECT" == "${COMPUTE_NODE_NAME:-node-2}" ]] || (ip -o addr show 2>/dev/null | grep -qwF "${NODE2_IP}"); then
        CURRENT_NODE="node-2"
    elif [[ "$HOST_DETECT" == "node-3" ]] || [[ "$HOST_DETECT" == "${EDGE_NODE_NAME}" ]] || ( [ -n "${NODE3_IP}" ] && ip -o addr show 2>/dev/null | grep -qwF "${NODE3_IP}" ); then
        CURRENT_NODE="node-3"
    else
        log "[-] ERROR: Unable to determine node identity (hostname: '${HOST_DETECT}')."
        log "[-] Specify with '--node node-1', '--node node-2', or '--node node-3'."
        exit 1
    fi
fi

# Configure Peer Parameters based on Current Node (2-node and 3-node quorum-safe)
PEER_SPECS=()
PEER_DNS_LIST=()
if [[ "${CURRENT_NODE}" == "node-1" ]]; then
    CURRENT_IP="${NODE1_IP}"
    PEER_SPECS+=("node-2:${NODE2_IP}")
    [ -n "${NODE3_IP}" ] && PEER_SPECS+=("node-3:${NODE3_IP}")
    PEER_DNS_LIST+=("${SECONDARY_ADGUARD_IP}")
    SCHEDULED_DAY="Sunday"
elif [[ "${CURRENT_NODE}" == "node-2" ]]; then
    CURRENT_IP="${NODE2_IP}"
    PEER_SPECS+=("node-1:${NODE1_IP}")
    [ -n "${NODE3_IP}" ] && PEER_SPECS+=("node-3:${NODE3_IP}")
    PEER_DNS_LIST+=("${PRIMARY_ADGUARD_IP}")
    SCHEDULED_DAY="Monday"
elif [[ "${CURRENT_NODE}" == "node-3" ]]; then
    if [ -z "${NODE3_IP}" ]; then
        log "[-] ERROR: NODE3_IP is not configured for node-3."
        exit 1
    fi
    CURRENT_IP="${NODE3_IP}"
    PEER_SPECS+=("node-1:${NODE1_IP}" "node-2:${NODE2_IP}")
    PEER_DNS_LIST+=("${PRIMARY_ADGUARD_IP}" "${SECONDARY_ADGUARD_IP}")
    SCHEDULED_DAY="Tuesday"
else
    log "[-] ERROR: Unrecognized node name '${CURRENT_NODE}'."
    exit 1
fi

if [ "$DRY_RUN" = true ]; then
    log_header "SCHEDULED REBOOT SAFETY CHECK [DRY-RUN]"
else
    log_header "SCHEDULED REBOOT EXECUTION [LIVE]"
fi

log "[*] Current Host:  ${CURRENT_NODE} (${CURRENT_IP})"
log "[*] Target Peers:  ${PEER_SPECS[*]}"
log "[*] Peer AdGuard:  ${PEER_DNS_LIST[*]}"
log "[*] Target Day:    ${SCHEDULED_DAY} (05:15 AM)"

# ==============================================================================
# PRE-REBOOT SAFETY GUARDS
# ==============================================================================

# Guard 1: All Active Peer Nodes Reachability & Cluster Quorum
log "[*] Guard 1/3: Testing peer node reachability (${PEER_SPECS[*]})..."
for spec in "${PEER_SPECS[@]}"; do
    peer_name="${spec%%:*}"
    peer_ip="${spec#*:}"
    if ping -c 3 -W 2 "${peer_ip}" >/dev/null 2>&1; then
        log "[+] Guard 1 peer OK: ${peer_name} (${peer_ip}) is responsive."
    else
        log "[-] CRITICAL FAILURE: Guard 1 FAILED! Peer host ${peer_name} (${peer_ip}) is UNREACHABLE."
        log "[-] ABORTING REBOOT: Cluster quorum & high availability would be compromised."
        send_reboot_abort_alert "🚨 Scheduled Reboot Aborted on ${CURRENT_NODE}" \
            "Peer host **${peer_name}** (${peer_ip}) is unreachable. Reboot aborted to protect cluster quorum." "15158332"
        exit 2
    fi
done
if command -v pvecm >/dev/null 2>&1; then
    if ! pvecm status 2>/dev/null | grep -qiE '^Quorate:[[:space:]]+Yes'; then
        log "[-] CRITICAL FAILURE: Guard 1 FAILED! Cluster is NOT Quorate."
        send_reboot_abort_alert "🚨 Scheduled Reboot Aborted on ${CURRENT_NODE}" \
            "Proxmox cluster is not Quorate (pvecm status). Reboot aborted." "15158332"
        exit 2
    fi
fi
log "[+] Guard 1 PASSED: All peer hosts responsive and cluster is Quorate."

# Guard 2: Peer AdGuard DNS Resolution (at least one peer resolver healthy)
log "[*] Guard 2/3: Testing peer AdGuard DNS resolution (${PEER_DNS_LIST[*]} -> ${TEST_DOMAIN})..."
DNS_RESOLVED=false
RESOLVED_BY=""

for dns_ip in "${PEER_DNS_LIST[@]}"; do
    if command -v dig >/dev/null 2>&1; then
        if DNS_RAW=$(dig @"${dns_ip}" "${TEST_DOMAIN}" +time=3 +tries=2 +short 2>/dev/null); then
            DNS_OUTPUT=$(printf '%s\n' "${DNS_RAW}" | grep -v '^;' | grep -E '^[0-9A-Za-z.:-]+$' || true)
            if [ -n "${DNS_OUTPUT}" ]; then
                DNS_RESOLVED=true
                RESOLVED_BY="${dns_ip}"
                log "[+] DNS query resolved via ${dns_ip}: $(echo "${DNS_OUTPUT}" | tr '\n' ' ')"
                break
            fi
        fi
    elif command -v nslookup >/dev/null 2>&1; then
        if nslookup -timeout=3 "${TEST_DOMAIN}" "${dns_ip}" >/dev/null 2>&1; then
            DNS_RESOLVED=true
            RESOLVED_BY="${dns_ip}"
            break
        fi
    fi
done

if [ "${DNS_RESOLVED}" = true ]; then
    log "[+] Guard 2 PASSED: Peer AdGuard instance (${RESOLVED_BY}) is actively serving DNS."
else
    log "[-] CRITICAL FAILURE: Guard 2 FAILED! Peer AdGuard (${PEER_DNS_LIST[*]}) failed DNS resolution."
    log "[-] ABORTING REBOOT: DNS outage would occur if current node restarts."
    send_reboot_abort_alert "🚨 Scheduled Reboot Aborted on ${CURRENT_NODE}" \
        "Peer AdGuard DNS (**${PEER_DNS_LIST[*]}**) failed query resolution. Reboot aborted to preserve LAN DNS availability." "15158332"
    exit 3
fi

# Guard 3: Active Operations Protection (VZDump, CT 602, and Updates)
log "[*] Guard 3/3: Verifying no active backups or updates in progress..."
ACTIVE_OP=""

if pgrep -x vzdump >/dev/null 2>&1; then
    ACTIVE_OP="Local VZDump snapshot backup is currently active"
elif pct status 602 2>/dev/null | grep -q 'running'; then
    ACTIVE_OP="Ephemeral offsite backup container (CT 602) is currently streaming to cloud"
elif pgrep -f update-cluster-stack.sh >/dev/null 2>&1; then
    ACTIVE_OP="Cluster update stack engine (update-cluster-stack.sh) is currently running"
fi

if [ -n "${ACTIVE_OP}" ]; then
    log "[-] CRITICAL FAILURE: Guard 3 FAILED! ${ACTIVE_OP}."
    log "[-] ABORTING REBOOT: Rebooting now would corrupt backups or disrupt updates."
    send_reboot_abort_alert "⚠️ Scheduled Reboot Postponed on ${CURRENT_NODE}" \
        "Reboot aborted because critical workload is active: **${ACTIVE_OP}**." "15105570"
    exit 4
fi
log "[+] Guard 3 PASSED: No active backup or update processes detected."

# ==============================================================================
# REBOOT INVOCATION
# ==============================================================================
log "[+] All Pre-Reboot Safety Guards PASSED successfully."

if [ "${DRY_RUN}" = true ]; then
    log "[DRY-RUN] Pre-flight checks successful. Reboot skipped because --dry-run was specified."
    log "=============================================================================="
    exit 0
fi

PRE_MAINT_HOOK="${REPO_ROOT}/scripts/instance/pre-maintenance-hook.sh"
if [ -x "${PRE_MAINT_HOOK}" ]; then
    log "[*] Invoking instance pre-maintenance hook before reboot (${PRE_MAINT_HOOK})..."
    if ! bash "${PRE_MAINT_HOOK}" --mode reboot --node "${CURRENT_NODE}" --downtime-min "${REBOOT_ESTIMATED_MIN:-4}"; then
        log "[!] Warning: pre-maintenance hook returned non-zero status; proceeding with reboot."
    fi
fi

log "[*] Syncing filesystem buffers..."
sync

log "[*] Initiating system reboot on ${CURRENT_NODE}..."
log "=============================================================================="

# Gracefully trigger reboot
systemctl reboot
