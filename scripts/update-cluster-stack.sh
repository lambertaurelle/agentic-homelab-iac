#!/usr/bin/env bash
# ==============================================================================
# Homelab Automated Cluster Stack & LXC Container Update Engine
# ==============================================================================
# Scope:
#   1. Proxmox VE Debian 12 host package upgrades
#   2. Dynamic OS package upgrades for all running LXC containers (via pct list)
#   3. Baseline native application updates:
#      - AdGuard Home & adguardhome-sync
#      - Cloudflared Tunnel
#      - Antigravity CLI & Remote Control Daemon
#   4. Extension hook invocation (scripts/instance/update-instance-workloads.sh)
#   5. Dynamic Docker Compose stack discovery, pull, upgrade & prune across /opt/*/
#   6. Logging to /var/log/homelab-updates.log with --dry-run / --check support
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

# Configuration
LOG_FILE="/var/log/homelab-updates.log"
NODE1_HOST="${NODE1_IP:-10.0.0.10}"
NODE2_HOST="${NODE2_IP:-10.0.0.20}"
NODE3_HOST="${NODE3_IP:-}"
EDGE_NODE_NAME="${EDGE_NODE_NAME:-node-3}"

DRY_RUN=false
TARGET_NODE="all"

# Parse arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run|--check|-n)
            DRY_RUN=true
            shift
            ;;
        --node)
            TARGET_NODE="$2"
            shift 2
            ;;
        -h|--help)
            echo "Usage: $0 [OPTIONS]"
            echo ""
            echo "Options:"
            echo "  --dry-run, --check, -n   Simulate updates and check status without applying changes"
            echo "  --node <node-1|node-2|node-3|local|all>  Target specific node (default: all)"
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

# ------------------------------------------------------------------------------
# Concurrency Lock (Prevent simultaneous overlapping update runs)
# ------------------------------------------------------------------------------
LOCK_FILE="/var/run/homelab-updates.lock"
if [ "${HOMELAB_UPDATES_LOCK_HELD:-false}" != "true" ]; then
    exec 200>"${LOCK_FILE}"
    if ! flock -n 200; then
        echo "[-] NOTICE: Another instance of update-cluster-stack.sh is currently running. Exiting cleanly." >&2
        exit 0
    fi
    export HOMELAB_UPDATES_LOCK_HELD=true
fi

DISCORD_WEBHOOK="${DISCORD_MONITORING_WEBHOOK_URL:-${DISCORD_WEBHOOK_URL:-}}"
TOTAL_ERRORS=0
FAILED_COMPONENTS=()

report_failure() {
    local component="$1"
    local error_msg="$2"
    TOTAL_ERRORS=$((TOTAL_ERRORS + 1))
    FAILED_COMPONENTS+=("• **${component}**: ${error_msg}")
}

# Ensure log file and directory exist
mkdir -p "$(dirname "${LOG_FILE}")"
touch "${LOG_FILE}" 2>/dev/null || true

# Detect if stdout already points to LOG_FILE (e.g. cron >> /var/log/homelab-updates.log)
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

# Node execution helper
run_on_node() {
    local node_ip="$1"
    local cmd="$2"

    if ip addr show 2>/dev/null | grep -q "${node_ip}" || [[ "$node_ip" == "localhost" ]] || [[ "$node_ip" == "127.0.0.1" ]]; then
        bash -c "${cmd}"
    else
        local timeout_sec="${CONNECT_TIMEOUT:-3}"
        ssh -o StrictHostKeyChecking=no -o BatchMode=yes -o ConnectTimeout="${timeout_sec}" "root@${node_ip}" "${cmd}"
    fi
}

# Container execution helper
run_in_ct() {
    local node_ip="$1"
    local ct_id="$2"
    local cmd="$3"
    run_on_node "${node_ip}" "pct exec ${ct_id} -- bash -c 'export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:\$PATH; ${cmd//\'/\'\\\'\'}'"
}

# Container status helper
is_ct_running() {
    local node_ip="$1"
    local ct_id="$2"
    local status
    status=$(run_on_node "${node_ip}" "pct status ${ct_id} 2>/dev/null || true")
    if echo "${status}" | grep -q "status: running"; then
        return 0
    fi
    return 1
}

# Dynamic running container query helper
get_running_cts() {
    local node_ip="$1"
    local cts=""

    if ! run_on_node "${node_ip}" "true" >/dev/null 2>&1; then
        return 0
    fi

    cts=$(run_on_node "${node_ip}" "pct list 2>/dev/null | awk 'NR>1 && \$2==\"running\" {print \$1}'" 2>/dev/null || true)
    if [ -n "${cts}" ]; then
        echo "${cts}"
    fi
}

# Mode banner
if [ "$DRY_RUN" = true ]; then
    log_header "HOMELAB CLUSTER UPDATE ENGINE [DRY-RUN / SIMULATION MODE]"
    log "[!] DRY_RUN enabled. No packages, images, or configurations will be modified."
else
    log_header "HOMELAB AUTOMATED CLUSTER UPDATE ENGINE"
fi

PROCESS_NODE1=false
PROCESS_NODE2=false
PROCESS_NODE3=false

case "$TARGET_NODE" in
    node-1|1)
        PROCESS_NODE1=true
        ;;
    node-2|2)
        PROCESS_NODE2=true
        ;;
    node-3|3|edge|"${EDGE_NODE_NAME}")
        if [ -z "${NODE3_HOST}" ]; then
            log "[-] Error: NODE3_IP is not configured. Cannot target node-3."
            exit 1
        fi
        PROCESS_NODE3=true
        ;;
    local)
        if [ -n "${NODE3_HOST}" ] && ip addr show 2>/dev/null | grep -q "${NODE3_HOST}"; then
            PROCESS_NODE3=true
        elif ip addr show 2>/dev/null | grep -q "${NODE2_HOST}"; then
            PROCESS_NODE2=true
        else
            PROCESS_NODE1=true
        fi
        ;;
    all|*)
        PROCESS_NODE1=true
        PROCESS_NODE2=true
        if [ -n "${NODE3_HOST}" ]; then
            PROCESS_NODE3=true
        fi
        ;;
esac

# ------------------------------------------------------------------------------
# 0. Pre-Maintenance Instance Hook (Graceful Workload Warnings & Drain)
# ------------------------------------------------------------------------------
PRE_MAINT_HOOK="${REPO_ROOT}/scripts/instance/pre-maintenance-hook.sh"
if [ "${DRY_RUN}" = false ] && [ -x "${PRE_MAINT_HOOK}" ]; then
    log "[*] Invoking instance pre-maintenance hook (${PRE_MAINT_HOOK})..."
    if ! bash "${PRE_MAINT_HOOK}" --mode update --node "${TARGET_NODE}"; then
        log "[!] Warning: pre-maintenance hook returned non-zero status. Continuing cautiously."
    fi
fi

# ==============================================================================
# 1. Update Proxmox VE Hosts (Hypervisors)
# ==============================================================================
log_header "STAGE 1: Proxmox VE Hypervisor Host Updates"

update_pve_host() {
    local node_name="$1"
    local node_ip="$2"

    log "[*] Connecting to Proxmox VE node '${node_name}' (${node_ip})..."

    if ! run_on_node "${node_ip}" "true" >/dev/null 2>&1; then
        log "[!] Warning: Proxmox node '${node_name}' at ${node_ip} is unreachable. Skipping host update."
        return 0
    fi

    local apt_net_opts="-o Acquire::Retries=3 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20"
    if ! run_on_node "${node_ip}" "ip -6 route show default 2>/dev/null | grep -q ." >/dev/null 2>&1; then
        apt_net_opts="${apt_net_opts} -o Acquire::ForceIPv4=true"
    fi

    if [ "$DRY_RUN" = true ]; then
        log "[DRY-RUN] Node '${node_name}': Checking available Debian/PVE package updates..."
        local upgradable_list
        upgradable_list=$(run_on_node "${node_ip}" "apt-get update -q ${apt_net_opts} >/dev/null 2>&1 && apt-get -s dist-upgrade | grep -E '^[0-9]+ upgraded' || echo '0 upgraded'")
        log "[DRY-RUN] Node '${node_name}': ${upgradable_list}"
    else
        log "[*] Updating package repositories and upgrading packages on '${node_name}'..."
        if run_on_node "${node_ip}" "export DEBIAN_FRONTEND=noninteractive && apt-get update -q ${apt_net_opts} && apt-get dist-upgrade -y ${apt_net_opts} -o Dpkg::Options::=\"--force-confdef\" -o Dpkg::Options::=\"--force-confold\" && apt-get autoremove -y -q --purge && apt-get clean && rm -rf /var/cache/apt/archives/*.deb /var/cache/apt/*.bin 2>/dev/null && journalctl --vacuum-size=100M --vacuum-time=14d >/dev/null 2>&1"; then
            log "[+] Host packages on node '${node_name}' updated successfully."
        else
            log "[-] Error: Package upgrade on '${node_name}' reported a non-zero exit code."
            report_failure "Host ${node_name}" "Package upgrade reported a non-zero exit code"
        fi
    fi
}

if [ "$PROCESS_NODE1" = true ]; then
    update_pve_host "node-1" "${NODE1_HOST}"
fi

if [ "$PROCESS_NODE2" = true ]; then
    update_pve_host "node-2" "${NODE2_HOST}"
fi

if [ "$PROCESS_NODE3" = true ] && [ -n "${NODE3_HOST}" ]; then
    update_pve_host "node-3" "${NODE3_HOST}"
fi

# ==============================================================================
# 2. Dynamic Guest OS Updates across all LXC Containers
# ==============================================================================
log_header "STAGE 2: Guest OS Updates for Running Containers"

get_ct_apt_opts() {
    local node_ip="$1"
    local ct_id="$2"
    local opts="-o Acquire::Retries=3 -o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20"
    if ! run_in_ct "${node_ip}" "${ct_id}" "ip -6 route show default 2>/dev/null | grep -q ." >/dev/null 2>&1; then
        opts="${opts} -o Acquire::ForceIPv4=true"
    fi
    echo "${opts}"
}

update_lxc_container() {
    local node_name="$1"
    local node_ip="$2"
    local ct_id="$3"

    if ! is_ct_running "${node_ip}" "${ct_id}"; then
        log "[!] CT ${ct_id} on ${node_name} is not running. Skipping."
        return 0
    fi

    local ct_name
    ct_name=$(run_on_node "${node_ip}" "pct config ${ct_id} 2>/dev/null | grep -E '^hostname:' | awk '{print \$2}' || echo 'ct-${ct_id}'")

    local apt_net_opts
    apt_net_opts=$(get_ct_apt_opts "${node_ip}" "${ct_id}")

    if [ "$DRY_RUN" = true ]; then
        log "[DRY-RUN] CT ${ct_id} (${ct_name} on ${node_name}): Checking package updates..."
        local ct_upgradable
        ct_upgradable=$(run_in_ct "${node_ip}" "${ct_id}" "apt-get update -q ${apt_net_opts} >/dev/null 2>&1 && apt-get -s dist-upgrade | grep -E '^[0-9]+ upgraded' || echo '0 upgraded'")
        log "[DRY-RUN] CT ${ct_id} (${ct_name}): ${ct_upgradable}"
    else
        log "[*] Updating CT ${ct_id} (${ct_name} on ${node_name})..."
        if run_in_ct "${node_ip}" "${ct_id}" "export DEBIAN_FRONTEND=noninteractive && apt-get update -q ${apt_net_opts} && apt-get dist-upgrade -y ${apt_net_opts} -o Dpkg::Options::=\"--force-confdef\" -o Dpkg::Options::=\"--force-confold\" && apt-get autoremove -y -q --purge && apt-get clean && rm -rf /var/cache/apt/archives/*.deb /var/cache/apt/*.bin 2>/dev/null && journalctl --vacuum-size=100M --vacuum-time=14d >/dev/null 2>&1 && if [ \"${ct_id}\" = \"900\" ]; then rm -rf /root/.cache/go-build/* /root/.cache/pip/* 2>/dev/null || true; fi"; then
            log "[+] CT ${ct_id} (${ct_name}) updated successfully."
        else
            log "[!] Warning: CT ${ct_id} (${ct_name}) OS package update reported non-zero status. Continuing with next container..."
            report_failure "CT ${ct_id} (${ct_name})" "OS package upgrade returned non-zero status"
        fi
    fi
}

ACTIVE_NODE1_CTS=()
ACTIVE_NODE2_CTS=()
ACTIVE_NODE3_CTS=()

if [ "$PROCESS_NODE1" = true ]; then
    log "[*] Discovering active containers on Utility Node (${NODE1_HOST})..."
    mapfile -t ACTIVE_NODE1_CTS < <(get_running_cts "${NODE1_HOST}")
    log "[+] Active containers on node-1: ${ACTIVE_NODE1_CTS[*]:-none}"
    for ct in "${ACTIVE_NODE1_CTS[@]}"; do
        [ -z "${ct}" ] || [ "${ct}" = "602" ] && continue
        update_lxc_container "node-1" "${NODE1_HOST}" "${ct}"
    done
fi

if [ "$PROCESS_NODE2" = true ]; then
    log "[*] Discovering active containers on Compute Node (${NODE2_HOST})..."
    mapfile -t ACTIVE_NODE2_CTS < <(get_running_cts "${NODE2_HOST}")
    log "[+] Active containers on node-2: ${ACTIVE_NODE2_CTS[*]:-none}"
    for ct in "${ACTIVE_NODE2_CTS[@]}"; do
        [ -z "${ct}" ] || [ "${ct}" = "602" ] && continue
        update_lxc_container "node-2" "${NODE2_HOST}" "${ct}"
    done
fi

if [ "$PROCESS_NODE3" = true ] && [ -n "${NODE3_HOST}" ]; then
    log "[*] Discovering active containers on Edge Node (${NODE3_HOST})..."
    mapfile -t ACTIVE_NODE3_CTS < <(get_running_cts "${NODE3_HOST}")
    log "[+] Active containers on node-3: ${ACTIVE_NODE3_CTS[*]:-none}"
    for ct in "${ACTIVE_NODE3_CTS[@]}"; do
        [ -z "${ct}" ] || [ "${ct}" = "602" ] && continue
        update_lxc_container "node-3" "${NODE3_HOST}" "${ct}"
    done
fi

# ==============================================================================
# 3. Update Baseline Native Applications & Run Instance Workload Hook
# ==============================================================================
log_header "STAGE 3: Native Application Updates"

# 3a. AdGuard Home (CT 501 / CT 502)
update_adguard_home() {
    local node_name="$1"
    local node_ip="$2"
    local ct_id="$3"

    if ! is_ct_running "${node_ip}" "${ct_id}"; then
        return 0
    fi

    log "[*] Updating Native App: AdGuard Home (CT ${ct_id} on ${node_name})..."
    if [ "$DRY_RUN" = true ]; then
        agh_ver=$(run_in_ct "${node_ip}" "${ct_id}" "/opt/AdGuardHome/AdGuardHome --version 2>&1 | head -n 1 || echo 'unknown'")
        log "[DRY-RUN] AdGuard Home (CT ${ct_id}) current: ${agh_ver}"
    else
        run_in_ct "${node_ip}" "${ct_id}" "/opt/AdGuardHome/AdGuardHome -c /opt/AdGuardHome/AdGuardHome.yaml -w /opt/AdGuardHome/data --update 2>/dev/null || true; (systemctl is-active --quiet AdGuardHome || systemctl restart AdGuardHome)"
        new_agh_ver=$(run_in_ct "${node_ip}" "${ct_id}" "/opt/AdGuardHome/AdGuardHome --version 2>&1 | head -n 1 || echo 'unknown'")
        log "[+] AdGuard Home (CT ${ct_id}) active version: ${new_agh_ver}"
    fi
}

if [ "$PROCESS_NODE1" = true ]; then
    update_adguard_home "node-1" "${NODE1_HOST}" "501"
fi

if [ "$PROCESS_NODE2" = true ]; then
    update_adguard_home "node-2" "${NODE2_HOST}" "502"
fi

# 3b. adguardhome-sync (CT 501 on node-1)
if [ "$PROCESS_NODE1" = true ] && is_ct_running "${NODE1_HOST}" "501"; then
    log "[*] Updating Native App: adguardhome-sync (CT 501)..."
    if [ "$DRY_RUN" = true ]; then
        sync_ver=$(run_in_ct "${NODE1_HOST}" "501" "/usr/local/bin/adguardhome-sync --version 2>&1 || echo 'unknown'")
        log "[DRY-RUN] adguardhome-sync current: ${sync_ver}"
    else
        run_in_ct "${NODE1_HOST}" "501" "
            LATEST_TAG=\$(curl -fsSL --connect-timeout 5 https://api.github.com/repos/bakito/adguardhome-sync/releases/latest 2>/dev/null | grep '\"tag_name\":' | sed -E 's/.*\"([^\"]+)\".*/\1/' || true)
            if [ -n \"\$LATEST_TAG\" ]; then
                CURRENT_VER=\$(/usr/local/bin/adguardhome-sync --version 2>&1 | awk '{print \$NF}' || true)
                if [ \"\$CURRENT_VER\" != \"\${LATEST_TAG#v}\" ]; then
                    echo \"[*] Upgrading adguardhome-sync from \$CURRENT_VER to \$LATEST_TAG...\"
                    curl -fsSL -o /tmp/agh-sync.tar.gz \"https://github.com/bakito/adguardhome-sync/releases/download/\${LATEST_TAG}/adguardhome-sync_\${LATEST_TAG#v}_linux_amd64.tar.gz\"
                    tar -xzf /tmp/agh-sync.tar.gz -C /tmp adguardhome-sync
                    install -m 755 /tmp/adguardhome-sync /usr/local/bin/adguardhome-sync
                    rm -f /tmp/agh-sync.tar.gz /tmp/adguardhome-sync
                    systemctl restart adguardhome-sync
                    echo \"[+] adguardhome-sync upgraded to \$LATEST_TAG\"
                else
                    echo \"[+] adguardhome-sync is already at latest version (\$CURRENT_VER)\"
                fi
            else
                echo \"[!] Unable to query latest release for adguardhome-sync\"
            fi
        "
        new_sync_ver=$(run_in_ct "${NODE1_HOST}" "501" "/usr/local/bin/adguardhome-sync --version 2>&1 || echo 'unknown'")
        log "[+] adguardhome-sync status: ${new_sync_ver}"
    fi
fi

# 3c. Cloudflared Tunnel Connector (CT 510 on node-1 & CT 511 on node-2)
update_cloudflared() {
    local node_name="$1"
    local node_ip="$2"
    local ct_id="$3"

    if ! is_ct_running "${node_ip}" "${ct_id}"; then
        return 0
    fi

    log "[*] Updating Native App: Cloudflared Tunnel (CT ${ct_id} on ${node_name})..."
    if [ "$DRY_RUN" = true ]; then
        cf_ver=$(run_in_ct "${node_ip}" "${ct_id}" "cloudflared --version 2>&1 || echo 'unknown'")
        log "[DRY-RUN] Cloudflared (CT ${ct_id}) current: ${cf_ver}"
    else
        local apt_net_opts
        apt_net_opts=$(get_ct_apt_opts "${node_ip}" "${ct_id}")
        run_in_ct "${node_ip}" "${ct_id}" "
            TMP_DEB=\$(mktemp /tmp/cloudflared.XXXXXX.deb)
            if curl -fsSL --retry 3 --connect-timeout 10 -o \"\$TMP_DEB\" \"https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-amd64.deb\"; then
                dpkg -i \"\$TMP_DEB\" >/dev/null 2>&1 || apt-get ${apt_net_opts} install -f -y -q >/dev/null 2>&1
                rm -f \"\$TMP_DEB\"
                systemctl restart cloudflared
            else
                rm -f \"\$TMP_DEB\"
                echo '[-] Failed to download cloudflared deb'
            fi
        "
        new_cf_ver=$(run_in_ct "${node_ip}" "${ct_id}" "cloudflared --version 2>&1 || echo 'unknown'")
        log "[+] Cloudflared (CT ${ct_id}) active version: ${new_cf_ver}"
    fi
}

if [ "$PROCESS_NODE1" = true ]; then
    update_cloudflared "node-1" "${NODE1_HOST}" "510"
fi

if [ "$PROCESS_NODE2" = true ]; then
    update_cloudflared "node-2" "${NODE2_HOST}" "511"
fi

# 3d. Antigravity CLI & Remote Control Daemon (CT 900)
if [ "$PROCESS_NODE1" = true ] && is_ct_running "${NODE1_HOST}" "900"; then
    log "[*] Updating Native App: Antigravity CLI & Remote Control Daemon (CT 900)..."
    if [ "$DRY_RUN" = true ]; then
        agy_ver=$(run_in_ct "${NODE1_HOST}" "900" "PATH=\"/root/.local/bin:\$PATH\" agy --version 2>&1 || echo 'unknown'")
        log "[DRY-RUN] Antigravity CLI version: ${agy_ver}"
    else
        run_in_ct "${NODE1_HOST}" "900" "
            export PATH=\"/root/.local/bin:\$PATH\"
            export XDG_RUNTIME_DIR=\"/run/user/0\"
            if command -v agy >/dev/null 2>&1; then
                agy update || true
            fi
            if systemctl --user is-active --quiet antigravity-cli-daemon.service 2>/dev/null; then
                systemctl --user restart antigravity-cli-daemon.service
                echo '[+] Restarted antigravity-cli-daemon.service'
            fi
        "
        new_agy_ver=$(run_in_ct "${NODE1_HOST}" "900" "PATH=\"/root/.local/bin:\$PATH\" agy --version 2>&1 || echo 'unknown'")
        log "[+] Antigravity active version: ${new_agy_ver}"
    fi
fi

# 3e. Offsite Backup Worker Script, Targets Config & Service Sync (CT 602 on node-1)
if [ "$PROCESS_NODE1" = true ]; then
    log "[*] Synchronizing Offsite Cloud Backup Runner & Targets for CT 602..."
    if [ "$DRY_RUN" = true ]; then
        log "[DRY-RUN] Would synchronize run-offsite-backup.sh and backup-targets.yaml to node-1:/var/lib/homelab-offsite-sync"
    else
        if run_on_node "${NODE1_HOST}" "pct status 602 >/dev/null 2>&1"; then
            run_on_node "${NODE1_HOST}" "mkdir -p /var/lib/homelab-offsite-sync && chmod 755 /var/lib/homelab-offsite-sync"
            if [ -f "${REPO_ROOT}/scripts/run-offsite-backup.sh" ]; then
                if ip addr show 2>/dev/null | grep -q "${NODE1_HOST}" || [[ "${NODE1_HOST}" == "localhost" ]] || [[ "${NODE1_HOST}" == "127.0.0.1" ]]; then
                    install -m 755 "${REPO_ROOT}/scripts/run-offsite-backup.sh" /var/lib/homelab-offsite-sync/run-offsite-backup
                else
                    ssh -o StrictHostKeyChecking=no -o BatchMode=yes "root@${NODE1_HOST}" \
                        "cat > /var/lib/homelab-offsite-sync/run-offsite-backup.tmp && chmod 755 /var/lib/homelab-offsite-sync/run-offsite-backup.tmp && mv -f /var/lib/homelab-offsite-sync/run-offsite-backup.tmp /var/lib/homelab-offsite-sync/run-offsite-backup" < "${REPO_ROOT}/scripts/run-offsite-backup.sh"
                fi
                log "[+] Offsite Backup runner synchronized to node-1 staging (/var/lib/homelab-offsite-sync)."
            fi
            TARGETS_SYNC_SRC=""
            if [ -f "${REPO_ROOT}/config/instance/backup-targets.yaml" ]; then
                TARGETS_SYNC_SRC="${REPO_ROOT}/config/instance/backup-targets.yaml"
            elif [ -f "${REPO_ROOT}/config/backup-targets.example.yaml" ]; then
                TARGETS_SYNC_SRC="${REPO_ROOT}/config/backup-targets.example.yaml"
            fi
            if [ -n "${TARGETS_SYNC_SRC}" ]; then
                if ip addr show 2>/dev/null | grep -q "${NODE1_HOST}" || [[ "${NODE1_HOST}" == "localhost" ]] || [[ "${NODE1_HOST}" == "127.0.0.1" ]]; then
                    install -m 644 "${TARGETS_SYNC_SRC}" /var/lib/homelab-offsite-sync/backup-targets.yaml
                else
                    ssh -o StrictHostKeyChecking=no -o BatchMode=yes "root@${NODE1_HOST}" \
                        "cat > /var/lib/homelab-offsite-sync/backup-targets.yaml.tmp && chmod 644 /var/lib/homelab-offsite-sync/backup-targets.yaml.tmp && mv -f /var/lib/homelab-offsite-sync/backup-targets.yaml.tmp /var/lib/homelab-offsite-sync/backup-targets.yaml" < "${TARGETS_SYNC_SRC}"
                fi
                log "[+] Offsite Backup targets YAML synchronized to node-1 staging."
            fi
            # Only perform live pct push/pull if CT 602 happens to be running
            run_on_node "${NODE1_HOST}" "
                if pct status 602 2>/dev/null | grep -q 'running'; then
                    pct push 602 /var/lib/homelab-offsite-sync/run-offsite-backup /usr/local/bin/run-offsite-backup --perms 755 2>/dev/null || true
                    [ -f /var/lib/homelab-offsite-sync/backup-targets.yaml ] && pct push 602 /var/lib/homelab-offsite-sync/backup-targets.yaml /etc/offsite-backup/backup-targets.yaml --perms 644 2>/dev/null || true
                    if pct pull 602 /etc/systemd/system/offsite-backup.service /tmp/offsite-backup.service 2>/dev/null; then
                        if ! grep -q TimeoutStartSec /tmp/offsite-backup.service; then
                            sed -i '/ExecStart=/a TimeoutStartSec=14400' /tmp/offsite-backup.service
                            pct push 602 /tmp/offsite-backup.service /etc/systemd/system/offsite-backup.service --perms 644
                            pct exec 602 -- systemctl daemon-reload 2>/dev/null || true
                        fi
                        rm -f /tmp/offsite-backup.service
                    fi
                fi
            " 2>/dev/null || true
        else
            log "[!] CT 602 not found on node-1, skipping script sync."
        fi
    fi
fi

# 3f. Execute Instance Workload Hook (if present)
INSTANCE_UPDATE_HOOK="${REPO_ROOT}/scripts/instance/update-instance-workloads.sh"
if [ -f "${INSTANCE_UPDATE_HOOK}" ]; then
    log "[*] Found instance workload update hook at ${INSTANCE_UPDATE_HOOK}. Executing..."
    bash "${INSTANCE_UPDATE_HOOK}" "${TARGET_NODE}" "${DRY_RUN}" || true
fi

# ==============================================================================
# 4. Update Docker Compose Stacks (Dynamic /opt/* Discovery)
# ==============================================================================
log_header "STAGE 4: Docker Compose Stacks (Pull, Update & Prune)"

update_docker_stack() {
    local node_name="$1"
    local node_ip="$2"
    local ct_id="$3"
    local stack_name="$4"
    local stack_dir="$5"

    if ! is_ct_running "${node_ip}" "${ct_id}"; then
        log "[!] CT ${ct_id} (${stack_name}) is not running. Skipping Docker stack update."
        return 0
    fi

    log "[*] Updating Docker Compose Stack: ${stack_name} (CT ${ct_id} on ${node_name})..."

    if [ "$DRY_RUN" = true ]; then
        log "[DRY-RUN] Checking compose stack at ${stack_dir} in CT ${ct_id}..."
        run_in_ct "${node_ip}" "${ct_id}" "
            if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
                echo '[!] Docker compose is not available in CT ${ct_id}. Skipping.'
                exit 0
            fi
            if [ -d '${stack_dir}' ] && { [ -f '${stack_dir}/docker-compose.yml' ] || [ -f '${stack_dir}/docker-compose.yaml' ] || [ -f '${stack_dir}/compose.yml' ] || [ -f '${stack_dir}/compose.yaml' ]; }; then
                cd '${stack_dir}'
                echo '[DRY-RUN] Compose config check:'
                docker compose config --services
            else
                echo '[!] Compose file not found in ${stack_dir}'
            fi
        "
    else
        # Invoke optional instance pre-stack-update hook (exit 42 = intentionally deferred)
        PRE_STACK_HOOK="${REPO_ROOT}/scripts/instance/pre-stack-update-hook.sh"
        if [ -x "${PRE_STACK_HOOK}" ]; then
            HOOK_RC=0
            bash "${PRE_STACK_HOOK}" "${node_name}" "${node_ip}" "${ct_id}" "${stack_name}" "${stack_dir}" "${DRY_RUN}" || HOOK_RC=$?
            if [ "${HOOK_RC}" -eq 42 ]; then
                log "[*] Instance hook deferred update for ${stack_name} (CT ${ct_id}). Skipping cleanly."
                return 0
            elif [ "${HOOK_RC}" -ne 0 ]; then
                log "[!] Warning: pre-stack-update hook exited with ${HOOK_RC} for ${stack_name}."
            fi
        fi

        log "[*] Pulling latest images, rebuilding stack and pruning unused images for ${stack_name}..."
        if run_in_ct "${node_ip}" "${ct_id}" "
            if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
                echo '[!] Docker compose is not available in CT ${ct_id}. Skipping.'
                exit 0
            fi
            if [ -d '${stack_dir}' ]; then
                cd '${stack_dir}'
                echo '[*] Executing docker compose pull...'
                docker compose pull
                echo '[*] Applying updated container definitions...'
                STOPPED_MANAGED=\$(docker inspect --format '{{if and (ne .State.Status \"running\") (or (eq .HostConfig.RestartPolicy.Name \"no\") (eq (index .Config.Labels \"homelab.managed-lifecycle\") \"true\"))}}{{index .Config.Labels \"com.docker.compose.service\"}}{{end}}' \$(docker compose ps -a -q) 2>/dev/null | grep . || true)
                SERVICES_TO_START=\"\"
                for srv in \$(docker compose config --services 2>/dev/null || true); do
                    if echo \"\${STOPPED_MANAGED}\" | grep -qw \"\${srv}\"; then
                        continue
                    fi
                    SERVICES_TO_START=\"\${SERVICES_TO_START} \${srv}\"
                done
                SERVICES_TO_START=\$(echo \"\${SERVICES_TO_START}\" | xargs)
                if [ -n \"\${SERVICES_TO_START}\" ]; then
                    docker compose up -d --remove-orphans \${SERVICES_TO_START}
                else
                    docker compose up -d --remove-orphans
                fi
                # Refresh dependency links (e.g. network_mode: service:gluetun) for stopped scale-to-zero containers without starting them
                docker compose up --no-start 2>/dev/null || true
                echo '[*] Pruning unused legacy Docker images...'
                docker image prune -f
                echo '[+] Docker stack ${stack_name} is running latest images:'
                docker compose ps
            else
                echo '[-] Error: ${stack_dir} directory does not exist!'
                exit 1
            fi
        "; then
            log "[+] Docker Compose stack ${stack_name} (CT ${ct_id}) successfully updated."
        else
            log "[!] Warning: Docker Compose stack ${stack_name} (CT ${ct_id}) update encountered non-zero status."
            report_failure "Docker ${stack_name} (CT ${ct_id})" "Compose pull/up encountered non-zero status"
        fi
    fi
}

update_node_docker_stacks() {
    local node_name="$1"
    local node_ip="$2"
    shift 2
    local -a cts=("$@")

    if ! run_on_node "${node_ip}" "true" >/dev/null 2>&1; then
        log "[!] Host ${node_name} (${node_ip}) unreachable. Skipping Docker stack scan."
        return 0
    fi

    log "[*] Dynamically scanning active containers on ${node_name} for Docker Compose stacks in /opt/*..."
    for ct_id in "${cts[@]}"; do
        [ -z "${ct_id}" ] || [ "${ct_id}" = "602" ] && continue
        if ! is_ct_running "${node_ip}" "${ct_id}"; then
            continue
        fi

        local discovered_stacks
        # shellcheck disable=SC2016
        discovered_stacks=$(run_in_ct "${node_ip}" "${ct_id}" '
            if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
                exit 0
            fi
            for d in /opt/*/; do
                if [ -d "$d" ] && { [ -f "${d}docker-compose.yml" ] || [ -f "${d}docker-compose.yaml" ] || [ -f "${d}compose.yml" ] || [ -f "${d}compose.yaml" ]; }; then
                    basename "$d"
                fi
            done
        ' 2>/dev/null || true)

        if [ -n "${discovered_stacks}" ]; then
            while IFS= read -r stack_name; do
                [ -z "${stack_name}" ] && continue
                update_docker_stack "${node_name}" "${node_ip}" "${ct_id}" "${stack_name}" "/opt/${stack_name}"
            done <<< "${discovered_stacks}"
        fi
    done
}

if [ "$PROCESS_NODE1" = true ]; then
    if [ ${#ACTIVE_NODE1_CTS[@]} -eq 0 ]; then
        mapfile -t ACTIVE_NODE1_CTS < <(get_running_cts "${NODE1_HOST}")
    fi
    update_node_docker_stacks "node-1" "${NODE1_HOST}" "${ACTIVE_NODE1_CTS[@]}"
fi

if [ "$PROCESS_NODE2" = true ]; then
    if [ ${#ACTIVE_NODE2_CTS[@]} -eq 0 ]; then
        mapfile -t ACTIVE_NODE2_CTS < <(get_running_cts "${NODE2_HOST}")
    fi
    if [ ${#ACTIVE_NODE2_CTS[@]} -gt 0 ]; then
        update_node_docker_stacks "node-2" "${NODE2_HOST}" "${ACTIVE_NODE2_CTS[@]}"
    fi
fi

if [ "$PROCESS_NODE3" = true ] && [ -n "${NODE3_HOST}" ]; then
    if [ ${#ACTIVE_NODE3_CTS[@]} -eq 0 ]; then
        mapfile -t ACTIVE_NODE3_CTS < <(get_running_cts "${NODE3_HOST}")
    fi
    if [ ${#ACTIVE_NODE3_CTS[@]} -gt 0 ]; then
        update_node_docker_stacks "node-3" "${NODE3_HOST}" "${ACTIVE_NODE3_CTS[@]}"
    else
        log "[*] No running containers on node-3. Skipping Docker stack scan."
    fi
fi

# ==============================================================================
# Post-Maintenance Instance Hook (Restore / Notify Availability)
# ==============================================================================
POST_MAINT_HOOK="${REPO_ROOT}/scripts/instance/post-maintenance-hook.sh"
if [ "${DRY_RUN}" = false ] && [ -x "${POST_MAINT_HOOK}" ]; then
    log "[*] Invoking instance post-maintenance hook (${POST_MAINT_HOOK})..."
    if ! bash "${POST_MAINT_HOOK}" --mode update --node "${TARGET_NODE}" --errors "${TOTAL_ERRORS}"; then
        log "[!] Warning: post-maintenance hook returned non-zero status."
    fi
fi

# ==============================================================================
# Completion Summary & Discord Alerting on Failure
# ==============================================================================
log_header "UPDATE SUMMARY & STATUS"
if [ "$DRY_RUN" = true ]; then
    log "[+] DRY-RUN Simulation completed. All components inspected."
elif [ "${TOTAL_ERRORS}" -gt 0 ]; then
    log "[-] Cluster updates completed with ${TOTAL_ERRORS} error(s)."
else
    log "[+] All scheduled updates for homelab cluster completed successfully."
fi
log "=============================================================================="

# Failure Notification Dispatch (Silent on Success)
if [ "${TOTAL_ERRORS}" -gt 0 ] && [ -n "${DISCORD_WEBHOOK}" ] && [ "${DRY_RUN}" = false ]; then
    log "[-] Sending Discord notification for ${TOTAL_ERRORS} update error(s)..."

    FAILURE_LIST=$(printf '%s\n' "${FAILED_COMPONENTS[@]}")
    DISCORD_PAYLOAD=$(python3 -c "
import json, sys
data = {
    'embeds': [{
        'title': '❌ Homelab Cluster Update Failed',
        'description': f'Automated update routine on **{sys.argv[1]}** encountered **{sys.argv[2]}** error(s).\nReview \`/var/log/homelab-updates.log\` for full details.',
        'color': 15158332,
        'fields': [
            {'name': 'Failed Components', 'value': sys.argv[3][:1000], 'inline': False}
        ],
        'footer': {'text': 'Homelab Maintenance Engine • update-cluster-stack.sh'}
    }]
}
print(json.dumps(data))
" "${TARGET_NODE}" "${TOTAL_ERRORS}" "${FAILURE_LIST}" 2>/dev/null || true)

    if [ -n "${DISCORD_PAYLOAD}" ]; then
        curl -s -S -X POST -H "Content-Type: application/json" -H "User-Agent: Homelab-Ops/1.0" -d "${DISCORD_PAYLOAD}" "${DISCORD_WEBHOOK}" >/dev/null 2>&1 || true
    fi
fi
