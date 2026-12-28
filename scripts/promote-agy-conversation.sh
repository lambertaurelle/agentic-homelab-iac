#!/usr/bin/env bash
# ==============================================================================
# Promote Headless Antigravity CLI Session into Remote Control Web UI
# Path: scripts/promote-agy-conversation.sh
# ==============================================================================
# Usage:
#   promote-agy-conversation.sh [--dry-run] <conversation_id> <title>
#
# Sets `title` and `interactivelyResumed: true` via the local Antigravity
# LanguageServer Connect RPC (UpdateConversationAnnotations) and verifies via
# GetConversation, falling back to atomic .pbtxt update + daemon restart if the
# daemon is unreachable or returns a non-200 response.
# ==============================================================================
set -euo pipefail

AGY_APP_DIR="${AGY_APP_DIR:-/root/.gemini/antigravity-cli}"
AGY_DAEMON_JSON="${AGY_DAEMON_JSON:-${AGY_APP_DIR}/daemon/cli-server.json}"
AGY_ANNOTATIONS_DIR="${AGY_ANNOTATIONS_DIR:-${AGY_APP_DIR}/annotations}"
AGY_DAEMON_SERVICE="${AGY_DAEMON_SERVICE:-antigravity-cli-daemon.service}"
AGY_SKIP_SYSTEMCTL="${AGY_SKIP_SYSTEMCTL:-false}"

DRY_RUN=false
POSITIONAL_ARGS=()

usage() {
    echo "Usage: $0 [--dry-run] <conversation_id> <title>" >&2
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        --)
            shift
            while [[ $# -gt 0 ]]; do
                POSITIONAL_ARGS+=("$1")
                shift
            done
            ;;
        -*)
            echo "[-] Unknown option: $1" >&2
            usage
            exit 2
            ;;
        *)
            POSITIONAL_ARGS+=("$1")
            shift
            ;;
    esac
done

if [[ ${#POSITIONAL_ARGS[@]} -ne 2 ]]; then
    echo "[-] Error: Expected <conversation_id> and <title>." >&2
    usage
    exit 2
fi

CONV_ID="${POSITIONAL_ARGS[0]}"
TITLE="${POSITIONAL_ARGS[1]}"

UUID_REGEX='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
if [[ ! "${CONV_ID}" =~ ${UUID_REGEX} ]]; then
    echo "[-] Error: Invalid conversation_id '${CONV_ID}' (expected UUID)." >&2
    exit 2
fi

if [[ -z "${TITLE}" ]]; then
    echo "[-] Error: Title must not be empty." >&2
    exit 2
fi

if [[ "${DRY_RUN}" == "true" ]]; then
    echo "[DRY-RUN] Would promote conversation ${CONV_ID} with title '${TITLE}' (interactivelyResumed=true)"
    exit 0
fi

DAEMON_PORT=""
DAEMON_CSRF_TOKEN=""

read_daemon_metadata() {
    local pid port csrf
    [[ -f "${AGY_DAEMON_JSON}" ]] || return 1

    pid="$(jq -r '.pid // empty' "${AGY_DAEMON_JSON}" 2>/dev/null || true)"
    port="$(jq -r '.port // empty' "${AGY_DAEMON_JSON}" 2>/dev/null || true)"
    csrf="$(jq -r '.csrfToken // empty' "${AGY_DAEMON_JSON}" 2>/dev/null || true)"

    [[ -n "${pid}" && "${pid}" =~ ^[0-9]+$ ]] || return 1
    kill -0 "${pid}" 2>/dev/null || return 1
    [[ -n "${port}" && "${port}" =~ ^[0-9]+$ && "${port}" -gt 0 ]] || return 1
    [[ -n "${csrf}" ]] || return 1

    DAEMON_PORT="${port}"
    DAEMON_CSRF_TOKEN="${csrf}"
    return 0
}

discover_daemon() {
    if read_daemon_metadata; then
        return 0
    fi

    if [[ "${AGY_SKIP_SYSTEMCTL}" != "true" ]]; then
        XDG_RUNTIME_DIR="/run/user/$(id -u)" systemctl --user start "${AGY_DAEMON_SERVICE}" 2>/dev/null || true
        local _
        for _ in $(seq 1 10); do
            sleep 0.5
            if read_daemon_metadata; then
                return 0
            fi
        done
    fi

    return 1
}

call_daemon_rpc() {
    local endpoint="$1"
    local payload="$2"

    # Pass the CSRF token over stdin (-H @-) so it never appears in curl argv.
    printf 'x-antigravity-csrf-token: %s\n' "${DAEMON_CSRF_TOKEN}" | curl -sS \
        -X POST \
        "http://127.0.0.1:${DAEMON_PORT}${endpoint}" \
        -H "Content-Type: application/json" \
        -H "Connect-Protocol-Version: 1" \
        -H @- \
        --max-time 10 \
        -d "${payload}" \
        -w $'\n%{http_code}' 2>/dev/null
}

try_rpc_promotion() {
    local update_payload update_raw update_code update_body
    local verify_payload verify_raw verify_code verify_body
    local annotations_file="${AGY_ANNOTATIONS_DIR}/${CONV_ID}.pbtxt"

    update_payload="$(jq -n \
        --arg id "${CONV_ID}" \
        --arg title "${TITLE}" \
        '{cascadeId: $id, annotations: {title: $title, interactivelyResumed: true}, mergeAnnotations: true}')"

    if ! update_raw="$(call_daemon_rpc \
        "/exa.language_server_pb.LanguageServerService/UpdateConversationAnnotations" \
        "${update_payload}")"; then
        return 1
    fi

    update_code="${update_raw##*$'\n'}"
    update_body="${update_raw%$'\n'*}"
    if [[ "${update_code}" != "200" ]]; then
        echo "[!] UpdateConversationAnnotations returned HTTP ${update_code}: ${update_body:0:200}" >&2
        return 1
    fi

    verify_payload="$(jq -n --arg id "${CONV_ID}" '{conversationId: $id}')"
    if ! verify_raw="$(call_daemon_rpc \
        "/product.v1.ConversationService/GetConversation" \
        "${verify_payload}")"; then
        return 1
    fi

    verify_code="${verify_raw##*$'\n'}"
    verify_body="${verify_raw%$'\n'*}"
    if [[ "${verify_code}" != "200" ]]; then
        echo "[!] GetConversation verification returned HTTP ${verify_code}" >&2
        return 1
    fi

    if ! jq -e --arg title "${TITLE}" '.annotations.title == $title' >/dev/null 2>&1 <<<"${verify_body}"; then
        echo "[!] GetConversation verification failed: title mismatch for ${CONV_ID}" >&2
        return 1
    fi

    if jq -e '.annotations | has("interactivelyResumed")' >/dev/null 2>&1 <<<"${verify_body}"; then
        if ! jq -e '.annotations.interactivelyResumed == true' >/dev/null 2>&1 <<<"${verify_body}"; then
            echo "[!] GetConversation verification failed: interactivelyResumed is not true for ${CONV_ID}" >&2
            return 1
        fi
    elif [[ -f "${annotations_file}" ]]; then
        if ! grep -Eq '(^|[[:space:]])interactively_resumed:[[:space:]]*true($|[[:space:]])' "${annotations_file}"; then
            echo "[!] Post-RPC verification failed: ${annotations_file} is missing interactively_resumed:true" >&2
            return 1
        fi
    fi

    return 0
}

fallback_pbtxt_promotion() {
    local annotations_file="${AGY_ANNOTATIONS_DIR}/${CONV_ID}.pbtxt"

    python3 - "${annotations_file}" "${TITLE}" <<'EOF'
import os
import sys
import tempfile


def escape_pbtxt_string(value: str) -> str:
    out = []
    for ch in value:
        if ch == "\\":
            out.append("\\\\")
        elif ch == '"':
            out.append('\\"')
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        else:
            out.append(ch)
    return "".join(out)


def parse_pbtxt_entries(text: str):
    entries = []
    n = len(text)
    i = 0

    while i < n:
        while i < n and text[i].isspace():
            i += 1
        if i >= n:
            break
        if text[i] == "#":
            while i < n and text[i] != "\n":
                i += 1
            continue

        start = i
        while i < n and (text[i].isalnum() or text[i] == "_"):
            i += 1
        key = text[start:i]
        if not key:
            # Unrecognized token; advance safely to avoid infinite loop
            i += 1
            continue

        while i < n and text[i].isspace():
            i += 1
        if i < n and text[i] == ":":
            i += 1
            while i < n and text[i].isspace():
                i += 1

        if i >= n:
            break

        if text[i] == '"':
            i += 1
            while i < n:
                if text[i] == "\\":
                    i += 2
                elif text[i] == '"':
                    i += 1
                    break
                else:
                    i += 1
        elif text[i] == "{":
            depth = 1
            i += 1
            while i < n and depth > 0:
                if text[i] == '"':
                    i += 1
                    while i < n:
                        if text[i] == "\\":
                            i += 2
                        elif text[i] == '"':
                            i += 1
                            break
                        else:
                            i += 1
                elif text[i] == "{":
                    depth += 1
                    i += 1
                elif text[i] == "}":
                    depth -= 1
                    i += 1
                else:
                    i += 1
        else:
            while i < n and not text[i].isspace():
                i += 1

        entries.append((key, text[start:i].strip()))

    return entries


def main() -> int:
    ann_file = sys.argv[1]
    title = sys.argv[2]

    preserved = []
    if os.path.isfile(ann_file):
        with open(ann_file, "r", encoding="utf-8") as fh:
            raw = fh.read()
        for key, segment in parse_pbtxt_entries(raw):
            if key not in ("title", "interactively_resumed"):
                preserved.append(segment)

    new_entries = [f'title:"{escape_pbtxt_string(title)}"']
    new_entries.extend(preserved)
    new_entries.append("interactively_resumed:true")
    content = "  ".join(new_entries) + "\n"

    ann_dir = os.path.dirname(ann_file)
    os.makedirs(ann_dir, exist_ok=True)
    tmp_path = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="w",
            encoding="utf-8",
            dir=ann_dir,
            prefix=".promote-",
            suffix=".tmp",
            delete=False,
        ) as tmp:
            tmp.write(content)
            tmp.flush()
            os.fsync(tmp.fileno())
            tmp_path = tmp.name
        os.replace(tmp_path, ann_file)
        tmp_path = None
    finally:
        if tmp_path is not None and os.path.exists(tmp_path):
            os.unlink(tmp_path)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
EOF

    if [[ "${AGY_SKIP_SYSTEMCTL}" != "true" ]]; then
        XDG_RUNTIME_DIR="/run/user/$(id -u)" systemctl --user restart "${AGY_DAEMON_SERVICE}" 2>/dev/null || true
    fi
}

if discover_daemon && try_rpc_promotion; then
    echo "[+] Promoted conversation ${CONV_ID} via Connect RPC ('${TITLE}')."
    exit 0
fi

echo "[!] Falling back to atomic .pbtxt promotion for ${CONV_ID}." >&2
fallback_pbtxt_promotion
echo "[+] Promoted conversation ${CONV_ID} via .pbtxt fallback ('${TITLE}')."
exit 0
