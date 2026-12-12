#!/usr/bin/env bash
# ==============================================================================
# Proxmox NAS NFS Backup Pool & Automated VZDump Schedule Setup
# ==============================================================================
# Phase 2: Disaster Recovery & Backup Automation
#
# Configures:
#   1. NFS Storage pool 'syno-backup' targeting NFS backup share
#   2. Backup retention policy: keep-daily=3, keep-weekly=2
#   3. Dump directory permissions (/mnt/pve/syno-backup/dump)
#   4. Multi-node storage activation across 'node-1', 'node-2', and optional 'node-3'
#   5. Automated daily snapshot backups for all active LXC containers:
#      Includes: 101 102 201 301 350 351 401 501 502 510 511 520 703 801 802 900
#      Explicitly excludes ephemeral CT 602 and stopped container (902)
#      Scheduled at 03:00 AM daily with uncompressed snapshot mode & failure alerts
# ==============================================================================
set -euo pipefail

# Dynamic configuration sourcing
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if [ -f "${REPO_ROOT}/homelab-secrets.env" ]; then
    # shellcheck disable=SC1091
    . "${REPO_ROOT}/homelab-secrets.env"
fi

NODE1_IP="${NODE1_IP:-10.0.0.10}"
NODE2_IP="${NODE2_IP:-10.0.0.20}"
NODE3_IP="${NODE3_IP:-}"
NFS_SERVER="${NFS_SERVER:-${NAS_IP:-10.0.0.4}}"
NFS_EXPORT="${NFS_EXPORT:-/mnt/nas/data}"
STORAGE_ID="syno-backup"
STORAGE_PATH="/mnt/pve/syno-backup"
PRUNE_RETENTION="keep-daily=3,keep-weekly=2"
# Staggered per-node backup sets to prevent simultaneous 1 Gbps NAS / USB-NIC saturation & Corosync quorum flaps
BACKUP_CTS_NODE3="${BACKUP_CTS_NODE3:-350 351}"
BACKUP_CTS_NODE1="${BACKUP_CTS_NODE1:-201 501 510 520 900}"
BACKUP_CTS_NODE2="${BACKUP_CTS_NODE2:-101 102 301 401 502 511 703 801 802}"
BACKUP_CRON_NODE3="${BACKUP_CRON_NODE3:-20 2 * * *}"
BACKUP_CRON_NODE1="${BACKUP_CRON_NODE1:-30 2 * * *}"
BACKUP_CRON_NODE2="${BACKUP_CRON_NODE2:-55 2 * * *}"
BACKUP_MODE="snapshot"
BACKUP_COMPRESS="0"
BACKUP_MAILNOTIFY="failure"
# Differentiated bandwidth caps: 25 MiB/s on USB-Ethernet nodes (node-1/node-2), 40 MiB/s on 2.5G PCIe (node-3)
VZDUMP_BWLIMIT_KBPS="${VZDUMP_BWLIMIT_KBPS:-25600}"
VZDUMP_BWLIMIT_EDGE_KBPS="${VZDUMP_BWLIMIT_EDGE_KBPS:-40960}"
VZDUMP_IONICE="${VZDUMP_IONICE:-7}"
VZDUMP_HOOK_SCRIPT="/root/homelab-iac/scripts/vzdump-hook.sh"

echo "=============================================================================="
echo "    Proxmox VE Cluster NAS Backup & VZDump Automation Setup                  "
echo "=============================================================================="

# Helper function to execute commands on master node (node-1)
run_on_master() {
    local cmd="$1"
    if ip addr show 2>/dev/null | grep -q "${NODE1_IP}" || [[ "${NODE1_IP}" == "localhost" ]] || [[ "${NODE1_IP}" == "127.0.0.1" ]]; then
        bash -c "${cmd}"
    else
        ssh -o StrictHostKeyChecking=no "root@${NODE1_IP}" "${cmd}"
    fi
}

# Helper function to execute commands on secondary node (node-2)
run_on_secondary() {
    local cmd="$1"
    if ip addr show 2>/dev/null | grep -q "${NODE2_IP}"; then
        bash -c "${cmd}"
    else
        ssh -o StrictHostKeyChecking=no "root@${NODE2_IP}" "${cmd}"
    fi
}

# Helper function to execute commands on optional edge node (node-3)
run_on_edge() {
    local cmd="$1"
    if ip addr show 2>/dev/null | grep -q "${NODE3_IP}"; then
        bash -c "${cmd}"
    else
        ssh -o StrictHostKeyChecking=no "root@${NODE3_IP}" "${cmd}"
    fi
}

# ------------------------------------------------------------------------------
# 1. Check Node Connectivity
# ------------------------------------------------------------------------------
echo "[*] Step 1/4: Checking cluster node connectivity..."
if ! run_on_master "pvecm status" >/dev/null 2>&1; then
    echo "[-] Error: Unable to reach Proxmox master node at ${NODE1_IP}" >&2
    exit 1
fi
echo "[+] Proxmox master node (${NODE1_IP}) is reachable."

if ! run_on_secondary "hostname" >/dev/null 2>&1; then
    echo "[-] Error: Unable to reach Proxmox worker node at ${NODE2_IP}" >&2
    exit 1
fi
echo "[+] Proxmox worker node (${NODE2_IP}) is reachable."

if [ -n "${NODE3_IP}" ]; then
    if ! run_on_edge "hostname" >/dev/null 2>&1; then
        echo "[-] Error: Unable to reach Proxmox edge node at ${NODE3_IP}" >&2
        exit 1
    fi
    echo "[+] Proxmox edge node (${NODE3_IP}) is reachable."
fi

# ------------------------------------------------------------------------------
# 2. Configure NFS Storage Pool 'syno-backup'
# ------------------------------------------------------------------------------
echo "[*] Step 2/4: Configuring NFS Storage Pool '${STORAGE_ID}' on Proxmox cluster..."

STORAGE_EXISTS=$(run_on_master "pvesm status -storage ${STORAGE_ID} >/dev/null 2>&1 && echo 'yes' || echo 'no'")

if [ "${STORAGE_EXISTS}" = "no" ]; then
    echo "[*] Adding NFS storage pool '${STORAGE_ID}'..."
    run_on_master "pvesm add nfs ${STORAGE_ID} \
        --server ${NFS_SERVER} \
        --export ${NFS_EXPORT} \
        --path ${STORAGE_PATH} \
        --content backup \
        --prune-backups ${PRUNE_RETENTION}"
    echo "[+] Storage '${STORAGE_ID}' added successfully."
else
    echo "[*] Storage '${STORAGE_ID}' already exists. Ensuring configuration and retention parameters..."
    run_on_master "pvesm set ${STORAGE_ID} \
        --content backup \
        --prune-backups ${PRUNE_RETENTION} \
        --disable 0"
    echo "[+] Storage '${STORAGE_ID}' configuration updated."
fi

# Ensure dump directory and permissions on Synology share
echo "[*] Verifying dump directory '${STORAGE_PATH}/dump' and permissions on Synology..."
run_on_master "mkdir -p ${STORAGE_PATH}/dump && chmod 777 ${STORAGE_PATH}/dump"
echo "[+] Directory '${STORAGE_PATH}/dump' is ready with read/write permissions."

# ------------------------------------------------------------------------------
# 3. Activate Storage on All Cluster Nodes
# ------------------------------------------------------------------------------
echo "[*] Step 3/4: Activating and verifying '${STORAGE_ID}' on all cluster nodes..."

# Refresh/check node-1
NODE1_STATUS=$(run_on_master "pvesm status -storage ${STORAGE_ID}" | awk 'NR>1 {print $3}')
if [ "${NODE1_STATUS}" != "active" ]; then
    echo "[*] Reactivating storage on node-1..."
    run_on_master "pvesm set ${STORAGE_ID} --disable 0; pvesm status -storage ${STORAGE_ID}"
    NODE1_STATUS=$(run_on_master "pvesm status -storage ${STORAGE_ID}" | awk 'NR>1 {print $3}')
fi

# Refresh/check node-2
NODE2_STATUS=$(run_on_secondary "pvesm status -storage ${STORAGE_ID}" | awk 'NR>1 {print $3}')
if [ "${NODE2_STATUS}" != "active" ]; then
    echo "[*] Activating storage mount on node-2..."
    run_on_secondary "pvesm set ${STORAGE_ID} --disable 0 >/dev/null 2>&1 || true; pvesm status -storage ${STORAGE_ID} >/dev/null 2>&1 || true"
    sleep 2
    NODE2_STATUS=$(run_on_secondary "pvesm status -storage ${STORAGE_ID}" | awk 'NR>1 {print $3}')
fi

NODE3_STATUS="active"
if [ -n "${NODE3_IP}" ]; then
    NODE3_STATUS=$(run_on_edge "pvesm status -storage ${STORAGE_ID}" | awk 'NR>1 {print $3}')
    if [ "${NODE3_STATUS}" != "active" ]; then
        echo "[*] Activating storage mount on node-3..."
        run_on_edge "pvesm set ${STORAGE_ID} --disable 0 >/dev/null 2>&1 || true; pvesm status -storage ${STORAGE_ID} >/dev/null 2>&1 || true"
        sleep 2
        NODE3_STATUS=$(run_on_edge "pvesm status -storage ${STORAGE_ID}" | awk 'NR>1 {print $3}')
    fi
fi

echo "[+] Node 1 ('node-1') storage status: ${NODE1_STATUS}"
echo "[+] Node 2 ('node-2') storage status: ${NODE2_STATUS}"
[ -n "${NODE3_IP}" ] && echo "[+] Node 3 ('node-3') storage status: ${NODE3_STATUS}"

if [ "${NODE1_STATUS}" != "active" ] || [ "${NODE2_STATUS}" != "active" ] || [ "${NODE3_STATUS}" != "active" ]; then
    echo "[-] Error: Storage '${STORAGE_ID}' is not active on all nodes." >&2
    exit 1
fi

# ------------------------------------------------------------------------------
# 4. Configure VZDump Hook, Throttling (/etc/vzdump.conf) & Schedule
# ------------------------------------------------------------------------------
echo "[*] Step 4/4: Configuring /etc/vzdump.conf (bwlimit=${VZDUMP_BWLIMIT_KBPS} KiB/s, ionice=${VZDUMP_IONICE}) and vzdump.cron..."

sync_vzdump_conf() {
    local runner="$1"
    # Ensure hook script exists before referencing it in /etc/vzdump.conf (PVE dies if missing)
    if [ -f "${SCRIPT_DIR}/vzdump-hook.sh" ]; then
        if [ "${runner}" = "master" ]; then
            run_on_master "mkdir -p /root/homelab-iac/scripts/instance"
            if ip addr show 2>/dev/null | grep -q "${NODE1_IP}" || [[ "${NODE1_IP}" == "localhost" ]]; then
                install -m 755 "${SCRIPT_DIR}/vzdump-hook.sh" "${VZDUMP_HOOK_SCRIPT}"
            else
                scp -o StrictHostKeyChecking=no "${SCRIPT_DIR}/vzdump-hook.sh" "root@${NODE1_IP}:${VZDUMP_HOOK_SCRIPT}"
                run_on_master "chmod 755 ${VZDUMP_HOOK_SCRIPT}"
            fi
        elif [ "${runner}" = "secondary" ]; then
            run_on_secondary "mkdir -p /root/homelab-iac/scripts/instance"
            if ip addr show 2>/dev/null | grep -q "${NODE2_IP}"; then
                install -m 755 "${SCRIPT_DIR}/vzdump-hook.sh" "${VZDUMP_HOOK_SCRIPT}"
            else
                scp -o StrictHostKeyChecking=no "${SCRIPT_DIR}/vzdump-hook.sh" "root@${NODE2_IP}:${VZDUMP_HOOK_SCRIPT}"
                run_on_secondary "chmod 755 ${VZDUMP_HOOK_SCRIPT}"
            fi
        else
            run_on_edge "mkdir -p /root/homelab-iac/scripts/instance"
            if ip addr show 2>/dev/null | grep -q "${NODE3_IP}"; then
                install -m 755 "${SCRIPT_DIR}/vzdump-hook.sh" "${VZDUMP_HOOK_SCRIPT}"
            else
                scp -o StrictHostKeyChecking=no "${SCRIPT_DIR}/vzdump-hook.sh" "root@${NODE3_IP}:${VZDUMP_HOOK_SCRIPT}"
                run_on_edge "chmod 755 ${VZDUMP_HOOK_SCRIPT}"
            fi
        fi
    fi

    local node_bwlimit="${VZDUMP_BWLIMIT_KBPS}"
    if [ "${runner}" = "edge" ]; then
        node_bwlimit="${VZDUMP_BWLIMIT_EDGE_KBPS}"
    fi

    local conf_cmd="cat << 'VZDCONF' > /etc/vzdump.conf
# vzdump default settings (Managed by setup-proxmox-nas-backups.sh)
bwlimit: ${node_bwlimit}
ionice: ${VZDUMP_IONICE}
script: ${VZDUMP_HOOK_SCRIPT}
VZDCONF"
    if [ "${runner}" = "master" ]; then
        run_on_master "${conf_cmd}"
    elif [ "${runner}" = "secondary" ]; then
        run_on_secondary "${conf_cmd}"
    else
        run_on_edge "${conf_cmd}"
    fi
}

sync_vzdump_conf "master"
sync_vzdump_conf "secondary"
if [ -n "${NODE3_IP}" ]; then
    sync_vzdump_conf "edge"
    echo "[+] /etc/vzdump.conf and hook script synchronized across node-1, node-2, and node-3."
else
    echo "[+] /etc/vzdump.conf and hook script synchronized across node-1 and node-2."
fi

# Format /etc/pve/vzdump.cron (staggered windows per node to avoid simultaneous USB-NIC / NAS saturation)
run_on_master "cat << 'CRONEOF' > /etc/pve/vzdump.cron
# cluster wide vzdump cron schedule (staggered per node)
# Automatically generated file - do not edit

PATH=\"/usr/sbin:/usr/bin:/sbin:/bin\"

${BACKUP_CRON_NODE3}         root vzdump ${BACKUP_CTS_NODE3} --compress ${BACKUP_COMPRESS} --mailnotification ${BACKUP_MAILNOTIFY} --mode ${BACKUP_MODE} --storage ${STORAGE_ID}
${BACKUP_CRON_NODE1}         root vzdump ${BACKUP_CTS_NODE1} --compress ${BACKUP_COMPRESS} --mailnotification ${BACKUP_MAILNOTIFY} --mode ${BACKUP_MODE} --storage ${STORAGE_ID}
${BACKUP_CRON_NODE2}         root vzdump ${BACKUP_CTS_NODE2} --compress ${BACKUP_COMPRESS} --mailnotification ${BACKUP_MAILNOTIFY} --mode ${BACKUP_MODE} --storage ${STORAGE_ID}
CRONEOF"

echo "[+] vzdump.cron updated successfully on cluster filesystem (/etc/pve)."

# ------------------------------------------------------------------------------
# Verification Summary
# ------------------------------------------------------------------------------
echo "=============================================================================="
echo "    Verification & Status Summary                                             "
echo "=============================================================================="

echo "[*] Proxmox Storage Status (node-1):"
run_on_master "pvesm status -storage ${STORAGE_ID}"

echo "[*] Proxmox Storage Status (node-2):"
run_on_secondary "pvesm status -storage ${STORAGE_ID}"

if [ -n "${NODE3_IP}" ]; then
    echo "[*] Proxmox Storage Status (node-3):"
    run_on_edge "pvesm status -storage ${STORAGE_ID}"
fi

echo "[*] /etc/pve/storage.cfg configuration for '${STORAGE_ID}':"
run_on_master "sed -n '/nfs: ${STORAGE_ID}/,/^$/p' /etc/pve/storage.cfg"

echo "[*] /etc/pve/vzdump.cron content:"
run_on_master "cat /etc/pve/vzdump.cron"

echo "[*] Cluster Backup Jobs (pvesh get /cluster/backup):"
run_on_master "pvesh get /cluster/backup"

echo "=============================================================================="
echo "    NAS Backup Storage & VZDump Automation Configured Successfully!           "
echo "=============================================================================="
