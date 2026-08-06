#!/bin/bash
# update_password.sh — reset ALL provisioned users (admin, listener, agent,
# user1-3) to one shared new password via the Synapse admin API.
#
# Usage:
#   ADMIN_PASSWORD='<current admin password>' ./scripts/update_password.sh [new-password] [admin-new-password]
#
# - new-password: optional; a random 16-char password is generated when omitted.
# - admin-new-password: optional; gives the admin account a DIFFERENT password
#   from the shared one. When omitted, admin gets the shared password too.
# - Requires the CURRENT admin password to authenticate;
#   admin's own password is reset too, so subsequent runs need the new one.
# - Uses logout_devices=false: existing sessions and the bot access tokens in
#   the deployment stay valid — only the login password changes.
# - Rate limiting (M_LIMIT_EXCEEDED / HTTP 429) is retried automatically:
#   3s between attempts, max 10 retries per request.
#
set -euo pipefail

MATRIX_URL="${MATRIX_URL:-https://matrix.example.com}"
SERVER_NAME="${SERVER_NAME:-matrix.example.com}"
ADMIN_USER="${ADMIN_USER:-admin}"
USERS=(admin listener agent user1 user2 user3)

RETRY_DELAY_SECONDS=3
RETRY_MAX=10

: "${ADMIN_PASSWORD:?ADMIN_PASSWORD is required (current password of ${ADMIN_USER})}"

# NOTE: avoid `tr < /dev/urandom | head` here — head closing the pipe sends
# tr a SIGPIPE (exit 141), which aborts the script under `set -o pipefail`.
NEW_PASSWORD="${1:-$(python3 -c "import secrets,string; print(''.join(secrets.choice(string.ascii_letters+string.digits) for _ in range(16)))")}"
# Optional distinct password for the admin account (2nd arg); falls back to
# the shared password when not given.
ADMIN_NEW_PASSWORD="${2:-$NEW_PASSWORD}"

fail() { echo "[passwd] ERROR: $*" >&2; exit 1; }
json_get() { python3 -c "import json,sys; print(json.load(sys.stdin).get(sys.argv[1],''))" "$1" 2>/dev/null || true; }
urlenc()   { python3 -c "import urllib.parse,sys; print(urllib.parse.quote(sys.argv[1]))" "$1"; }

# api_call <curl args...> — run the request, retrying on Synapse rate limiting
# (M_LIMIT_EXCEEDED / HTTP 429) every ${RETRY_DELAY_SECONDS}s, up to
# ${RETRY_MAX} retries. Prints the response body on success.
api_call() {
    local attempt resp errcode
    for (( attempt = 0; attempt <= RETRY_MAX; attempt++ )); do
        resp="$(curl -s "$@")"
        errcode="$(echo "$resp" | json_get errcode)"
        if [[ "$errcode" != "M_LIMIT_EXCEEDED" ]]; then
            echo "$resp"
            return 0
        fi
        if (( attempt < RETRY_MAX )); then
            echo "[passwd] rate-limited, retrying in ${RETRY_DELAY_SECONDS}s (attempt $((attempt + 1))/${RETRY_MAX})..." >&2
            sleep "$RETRY_DELAY_SECONDS"
        fi
    done
    echo "$resp"
    return 1
}

echo "[passwd] Logging in as ${ADMIN_USER}..."
login_resp="$(api_call -X POST "${MATRIX_URL}/_matrix/client/v3/login" \
    -H 'Content-Type: application/json' \
    -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"${ADMIN_USER}\"},\"password\":\"${ADMIN_PASSWORD}\"}")" \
    || fail "admin login still rate-limited after ${RETRY_MAX} retries: ${login_resp}"
ADMIN_TOKEN="$(echo "$login_resp" | json_get access_token)"
[[ -z "$ADMIN_TOKEN" ]] && fail "admin login failed: ${login_resp}"

for user in "${USERS[@]}"; do
    user_id="@${user}:${SERVER_NAME}"
    if [[ "$user" == "$ADMIN_USER" ]]; then
        password="$ADMIN_NEW_PASSWORD"
    else
        password="$NEW_PASSWORD"
    fi
    # logout_devices=false keeps sessions + bot tokens alive.
    resp="$(api_call -X PUT "${MATRIX_URL}/_synapse/admin/v2/users/$(urlenc "$user_id")" \
        -H "Authorization: Bearer ${ADMIN_TOKEN}" \
        -H 'Content-Type: application/json' \
        -d "{\"password\":\"${password}\",\"logout_devices\":false}")" \
        || fail "reset for ${user_id} still rate-limited after ${RETRY_MAX} retries: ${resp}"
    if [[ -z "$(echo "$resp" | json_get name)" ]]; then
        fail "reset failed for ${user_id}: ${resp}"
    fi
    echo "[passwd] reset: ${user_id}"
done

echo ""
if [[ "$ADMIN_NEW_PASSWORD" != "$NEW_PASSWORD" ]]; then
    echo "[passwd] ${ADMIN_USER} password:            ${ADMIN_NEW_PASSWORD}"
    echo "[passwd] Shared password (other $(( ${#USERS[@]} - 1 )) users): ${NEW_PASSWORD}"
else
    echo "[passwd] All ${#USERS[@]} users now share the password: ${NEW_PASSWORD}"
fi
