#!/usr/bin/env bash
# ==============================================================================
# Unit & Integration Tests: Alert Noise Reduction & Daily Consolidated Summary
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

assert_eq() {
    local actual="$1"
    local expected="$2"
    local msg="$3"
    if [ "${actual}" = "${expected}" ]; then
        echo "[PASS] ${msg}"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        echo "[FAIL] ${msg} (expected='${expected}', actual='${actual}')" >&2
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="$3"
    if printf '%s' "${haystack}" | grep -Fq -- "${needle}"; then
        echo "[PASS] ${msg}"
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        echo "[FAIL] ${msg} (missing '${needle}')" >&2
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# ==============================================================================
# Test 1: scan-security.sh (--discord-on-fail vs --discord + JSON status)
# ==============================================================================
echo "--- Test 1: scan-security.sh ---"
T1_DIR="${TMP_ROOT}/t1"
mkdir -p "${T1_DIR}/repo/scripts" "${T1_DIR}/repo/tofu" "${T1_DIR}/bin"
cp "${REPO_ROOT}/scripts/scan-security.sh" "${T1_DIR}/repo/scripts/scan-security.sh"
chmod +x "${T1_DIR}/repo/scripts/scan-security.sh"
cat <<'EOF' > "${T1_DIR}/repo/scripts/dummy.sh"
#!/usr/bin/env bash
echo ok
EOF

cat <<'EOF' > "${T1_DIR}/bin/shellcheck"
#!/usr/bin/env bash
exit "${MOCK_SHELLCHECK_EXIT:-0}"
EOF
cat <<'EOF' > "${T1_DIR}/bin/tofu"
#!/usr/bin/env bash
exit 0
EOF
cat <<'EOF' > "${T1_DIR}/bin/pre-commit"
#!/usr/bin/env bash
exit 0
EOF
cat <<'EOF' > "${T1_DIR}/bin/checkov"
#!/usr/bin/env bash
exit 0
EOF
cat <<'EOF' > "${T1_DIR}/bin/curl"
#!/usr/bin/env bash
printf 'CALL %s\n' "$(printf '%s' "$*" | tr '\n' ' ')" >> "${CURL_LOG}"
EOF
chmod +x "${T1_DIR}/bin/"*

# 1a. --discord-on-fail with 0 failures -> no curl, status JSON PASSED
T1A_STATUS="${T1_DIR}/status_pass.json"
T1A_CURL="${T1_DIR}/curl_1a.log"
: > "${T1A_CURL}"
PATH="${T1_DIR}/bin:${PATH}" \
    DISCORD_MONITORING_WEBHOOK_URL="https://example.invalid/webhook" \
    SECURITY_STATUS_FILE="${T1A_STATUS}" \
    CURL_LOG="${T1A_CURL}" \
    MOCK_SHELLCHECK_EXIT=0 \
    bash "${T1_DIR}/repo/scripts/scan-security.sh" --discord-on-fail >/dev/null
assert_eq "$(wc -l < "${T1A_CURL}" | tr -d ' ')" "0" "scan-security --discord-on-fail suppresses Discord on 0 failures"
T1A_PARSED=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(f"{d['\''status'\'']}|{d['\''failures'\'']}|{isinstance(d['\''epoch'\''], int)}")' "${T1A_STATUS}")
assert_eq "${T1A_PARSED}" "PASSED|0|True" "scan-security writes PASSED status JSON"

# 1b. --discord-on-fail with 1 failure -> sends curl, status JSON FAILED
T1B_STATUS="${T1_DIR}/status_fail.json"
T1B_CURL="${T1_DIR}/curl_1b.log"
: > "${T1B_CURL}"
set +e
PATH="${T1_DIR}/bin:${PATH}" \
    DISCORD_MONITORING_WEBHOOK_URL="https://example.invalid/webhook" \
    SECURITY_STATUS_FILE="${T1B_STATUS}" \
    CURL_LOG="${T1B_CURL}" \
    MOCK_SHELLCHECK_EXIT=1 \
    bash "${T1_DIR}/repo/scripts/scan-security.sh" --discord-on-fail >/dev/null 2>&1
RC_1B=$?
set -e
assert_eq "${RC_1B}" "1" "scan-security exits 1 on failure"
assert_eq "$(wc -l < "${T1B_CURL}" | tr -d ' ')" "1" "scan-security --discord-on-fail alerts Discord on failure"
T1B_PARSED=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(f"{d['\''status'\'']}|{d['\''failures'\'']}")' "${T1B_STATUS}")
assert_eq "${T1B_PARSED}" "FAILED|1" "scan-security writes FAILED status JSON"

# 1c. --discord (legacy flag) with 0 failures -> still sends curl
T1C_STATUS="${T1_DIR}/status_legacy.json"
T1C_CURL="${T1_DIR}/curl_1c.log"
: > "${T1C_CURL}"
PATH="${T1_DIR}/bin:${PATH}" \
    DISCORD_MONITORING_WEBHOOK_URL="https://example.invalid/webhook" \
    SECURITY_STATUS_FILE="${T1C_STATUS}" \
    CURL_LOG="${T1C_CURL}" \
    MOCK_SHELLCHECK_EXIT=0 \
    bash "${T1_DIR}/repo/scripts/scan-security.sh" --discord >/dev/null
assert_eq "$(wc -l < "${T1C_CURL}" | tr -d ' ')" "1" "scan-security --discord preserves notification on 0 failures"

# ==============================================================================
# Test 2: run-offsite-backup.sh (OFFSITE_NOTIFY_ON_SUCCESS + warnings/errors)
# ==============================================================================
echo "--- Test 2: run-offsite-backup.sh ---"
T2_DIR="${TMP_ROOT}/t2"
mkdir -p "${T2_DIR}/bin" "${T2_DIR}/data"
echo "dummy" > "${T2_DIR}/data/file.txt"
: > "${T2_DIR}/empty.env"

cat <<EOF > "${T2_DIR}/targets_ok.yaml"
targets:
  - name: test-target
    enabled: true
    source: ${T2_DIR}/data
EOF
cat <<EOF > "${T2_DIR}/targets_missing.yaml"
targets:
  - name: missing-target
    enabled: true
    source: ${T2_DIR}/does-not-exist
EOF

cat <<'EOF' > "${T2_DIR}/bin/rclone"
#!/usr/bin/env bash
if [ -n "${MOCK_RCLONE_JSON:-}" ]; then
    printf '%s\n' "${MOCK_RCLONE_JSON}"
else
    printf '%s\n' '{"total": 1000, "used": 100, "free": 900}'
fi
EOF
cat <<'EOF' > "${T2_DIR}/bin/curl"
#!/usr/bin/env bash
printf 'CALL %s\n' "$(printf '%s' "$*" | tr '\n' ' ')" >> "${CURL_LOG}"
EOF
chmod +x "${T2_DIR}/bin/"*

# 2a. Default OFFSITE_NOTIFY_ON_SUCCESS=false, normal quota -> suppressed
T2A_CURL="${T2_DIR}/curl_2a.log"
: > "${T2A_CURL}"
PATH="${T2_DIR}/bin:${PATH}" \
    RESTIC_PASSWORD="dummy" \
    DISCORD_MONITORING_WEBHOOK_URL="https://example.invalid/webhook" \
    OFFSITE_ENV_FILE="${T2_DIR}/empty.env" \
    OFFSITE_TARGETS_FILE="${T2_DIR}/targets_ok.yaml" \
    CURL_LOG="${T2A_CURL}" \
    bash "${REPO_ROOT}/scripts/run-offsite-backup.sh" --dry-run >/dev/null
assert_eq "$(wc -l < "${T2A_CURL}" | tr -d ' ')" "0" "run-offsite-backup suppresses green success Discord embed by default"

# 2b. --notify-success -> sends green success embed
T2B_CURL="${T2_DIR}/curl_2b.log"
: > "${T2B_CURL}"
PATH="${T2_DIR}/bin:${PATH}" \
    RESTIC_PASSWORD="dummy" \
    DISCORD_MONITORING_WEBHOOK_URL="https://example.invalid/webhook" \
    OFFSITE_ENV_FILE="${T2_DIR}/empty.env" \
    OFFSITE_TARGETS_FILE="${T2_DIR}/targets_ok.yaml" \
    CURL_LOG="${T2B_CURL}" \
    bash "${REPO_ROOT}/scripts/run-offsite-backup.sh" --dry-run --notify-success >/dev/null
assert_eq "$(wc -l < "${T2B_CURL}" | tr -d ' ')" "1" "run-offsite-backup --notify-success sends green embed"
assert_contains "$(cat "${T2B_CURL}")" "Offsite Backup Completed Successfully" "run-offsite-backup --notify-success uses success title"

# 2c. Quota >= 85% with default quiet-on-success -> STILL alerts warning!
T2C_CURL="${T2_DIR}/curl_2c.log"
: > "${T2C_CURL}"
PATH="${T2_DIR}/bin:${PATH}" \
    RESTIC_PASSWORD="dummy" \
    DISCORD_MONITORING_WEBHOOK_URL="https://example.invalid/webhook" \
    OFFSITE_ENV_FILE="${T2_DIR}/empty.env" \
    OFFSITE_TARGETS_FILE="${T2_DIR}/targets_ok.yaml" \
    MOCK_RCLONE_JSON='{"total": 1000, "used": 900, "free": 100}' \
    CURL_LOG="${T2C_CURL}" \
    bash "${REPO_ROOT}/scripts/run-offsite-backup.sh" --dry-run >/dev/null
assert_eq "$(wc -l < "${T2C_CURL}" | tr -d ' ')" "1" "run-offsite-backup still sends quota warning when OFFSITE_NOTIFY_ON_SUCCESS=false"
assert_contains "$(cat "${T2C_CURL}")" "Quota Warning" "run-offsite-backup sends Quota Warning embed"

# 2d. Target failure with default quiet-on-success -> STILL alerts error!
T2D_CURL="${T2_DIR}/curl_2d.log"
: > "${T2D_CURL}"
PATH="${T2_DIR}/bin:${PATH}" \
    RESTIC_PASSWORD="dummy" \
    DISCORD_MONITORING_WEBHOOK_URL="https://example.invalid/webhook" \
    OFFSITE_ENV_FILE="${T2_DIR}/empty.env" \
    OFFSITE_TARGETS_FILE="${T2_DIR}/targets_missing.yaml" \
    CURL_LOG="${T2D_CURL}" \
    bash "${REPO_ROOT}/scripts/run-offsite-backup.sh" --dry-run >/dev/null 2>&1
assert_eq "$(wc -l < "${T2D_CURL}" | tr -d ' ')" "1" "run-offsite-backup still sends error alert when OFFSITE_NOTIFY_ON_SUCCESS=false"
assert_contains "$(cat "${T2D_CURL}")" "Completed with Errors" "run-offsite-backup sends error embed"

# ==============================================================================
# Test 3: daily-sre-check.sh --dry-run + Security Scan JSON Probe
# ==============================================================================
echo "--- Test 3: daily-sre-check.sh --dry-run ---"
T3_DIR="${TMP_ROOT}/t3"
mkdir -p "${T3_DIR}/repo/scripts" "${T3_DIR}/repo/tofu" "${T3_DIR}/bin"
cp "${REPO_ROOT}/scripts/daily-sre-check.sh" "${T3_DIR}/repo/scripts/daily-sre-check.sh"
chmod +x "${T3_DIR}/repo/scripts/daily-sre-check.sh"

cat <<'EOF' > "${T3_DIR}/bin/ping"
#!/usr/bin/env bash
exit 0
EOF
cat <<'EOF' > "${T3_DIR}/bin/dig"
#!/usr/bin/env bash
echo "10.0.0.1"
EOF
cat <<'EOF' > "${T3_DIR}/bin/tofu"
#!/usr/bin/env bash
exit 0
EOF
cat <<'EOF' > "${T3_DIR}/bin/git"
#!/usr/bin/env bash
if [[ "$*" == *"branch --show-current"* ]]; then
    echo "main"
fi
exit 0
EOF
cat <<'EOF' > "${T3_DIR}/bin/ssh"
#!/usr/bin/env bash
shift
cmd="$*"
if [[ "${cmd}" == *"pvecm status"* ]]; then
    printf 'Nodes: 2\nExpected votes: 2\nQuorate: Yes\n'
elif [[ "${cmd}" == *"df -h /"* ]]; then
    echo "25"
elif [[ "${cmd}" == *"free"* ]]; then
    echo "40"
elif [[ "${cmd}" == *"syno-backup"* ]]; then
    echo "OK:15:15"
elif [[ "${cmd}" == *"pct status 602"* ]]; then
    echo "status: stopped"
elif [[ "${cmd}" == *"vzstart:602"* ]]; then
    echo "1"
fi
exit 0
EOF
chmod +x "${T3_DIR}/bin/"*

NOW_EPOCH=$(date -u +%s)
STALE_EPOCH=$((NOW_EPOCH - 27 * 3600))

# 3a. Fresh PASSED security scan -> consolidated green dry-run output
cat <<EOF > "${T3_DIR}/sec_ok.json"
{"timestamp_utc": "2026-12-18T05:45:00Z", "epoch": ${NOW_EPOCH}, "failures": 0, "status": "PASSED", "report_file": ""}
EOF
OUT_3A=$(PATH="${T3_DIR}/bin:${PATH}" SECURITY_STATUS_FILE="${T3_DIR}/sec_ok.json" \
    bash "${T3_DIR}/repo/scripts/daily-sre-check.sh" --dry-run)
assert_contains "${OUT_3A}" "[DRY-RUN] Consolidated Green Discord Payload:" "daily-sre-check --dry-run prints consolidated embed"
assert_contains "${OUT_3A}" "Homelab Daily Consolidated Summary" "daily-sre-check green embed uses consolidated summary title"
assert_contains "${OUT_3A}" "Scan PASSED (0 fail" "daily-sre-check green embed includes Security Scan metric"

# 3b. FAILED security scan -> exits 1 with anomaly
cat <<EOF > "${T3_DIR}/sec_fail.json"
{"timestamp_utc": "2026-12-18T05:45:00Z", "epoch": ${NOW_EPOCH}, "failures": 2, "status": "FAILED", "report_file": ""}
EOF
set +e
OUT_3B=$(PATH="${T3_DIR}/bin:${PATH}" SECURITY_STATUS_FILE="${T3_DIR}/sec_fail.json" \
    bash "${T3_DIR}/repo/scripts/daily-sre-check.sh" --dry-run 2>&1)
RC_3B=$?
set -e
assert_eq "${RC_3B}" "1" "daily-sre-check exits 1 when security scan FAILED"
assert_contains "${OUT_3B}" "Audit sécurité nocturne EN ÉCHEC" "daily-sre-check flags failed security scan"

# 3c. Stale (>= 26h) security scan -> exits 1 with stale warning
cat <<EOF > "${T3_DIR}/sec_stale.json"
{"timestamp_utc": "2026-12-17T02:00:00Z", "epoch": ${STALE_EPOCH}, "failures": 0, "status": "PASSED", "report_file": ""}
EOF
set +e
OUT_3C=$(PATH="${T3_DIR}/bin:${PATH}" SECURITY_STATUS_FILE="${T3_DIR}/sec_stale.json" \
    bash "${T3_DIR}/repo/scripts/daily-sre-check.sh" --dry-run 2>&1)
RC_3C=$?
set -e
assert_eq "${RC_3C}" "1" "daily-sre-check exits 1 when security scan is stale (>= 26h)"
assert_contains "${OUT_3C}" "Audit sécurité nocturne obsolète" "daily-sre-check flags stale security scan"

# ==============================================================================
# Test 4: Static configuration invariants
# ==============================================================================
echo "--- Test 4: setup-discord-alerts.sh & setup-maintenance-cron.sh ---"
assert_contains "$(cat "${REPO_ROOT}/scripts/setup-discord-alerts.sh")" "--no-test-ping" "setup-discord-alerts supports --no-test-ping"
assert_contains "$(cat "${REPO_ROOT}/scripts/setup-discord-alerts.sh")" "--match-severity warning" "setup-discord-alerts filters warning severity"
assert_contains "$(cat "${REPO_ROOT}/scripts/setup-discord-alerts.sh")" "--match-severity error" "setup-discord-alerts filters error severity"
assert_contains "$(cat "${REPO_ROOT}/scripts/setup-discord-alerts.sh")" "--match-severity unknown" "setup-discord-alerts filters unknown severity"
assert_contains "$(cat "${REPO_ROOT}/scripts/setup-maintenance-cron.sh")" "scan-security.sh --discord-on-fail --report" "setup-maintenance-cron uses --discord-on-fail"

echo "=============================================================================="
echo "Tests Passed: ${PASS_COUNT} | Tests Failed: ${FAIL_COUNT}"
echo "=============================================================================="
[ "${FAIL_COUNT}" -eq 0 ]
