#!/bin/bash
# set-avatars.sh — upload docs/avatars/<user>.png to the Matrix media repo and
# set each as the user's profile avatar.
#
# Uses the Synapse admin "login as user" API so individual user passwords are
# NOT needed — only the admin credentials below.
#
# Usage:
#   MATRIX_URL=https://matrix.example.com ADMIN_USER=admin ADMIN_PASSWORD=... ./scripts/set-avatars.sh
#
# Requires: curl, python3.
set -euo pipefail

MATRIX_URL="${MATRIX_URL:-https://matrix.example.com}"
SERVER_NAME="${SERVER_NAME:-matrix.example.com}"
ADMIN_USER="${ADMIN_USER:-admin}"
: "${ADMIN_PASSWORD:?ADMIN_PASSWORD is required}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AVATAR_DIR="$SCRIPT_DIR/docs/avatars"

json_get() { python3 -c "import json,sys; print(json.load(sys.stdin)[sys.argv[1]])" "$1"; }

echo "[avatars] Logging in as ${ADMIN_USER}..."
ADMIN_TOKEN="$(curl -sf -X POST "${MATRIX_URL}/_matrix/client/v3/login" \
    -H 'Content-Type: application/json' \
    -d "{\"type\":\"m.login.password\",\"identifier\":{\"type\":\"m.id.user\",\"user\":\"${ADMIN_USER}\"},\"password\":\"${ADMIN_PASSWORD}\"}" \
    | json_get access_token)"

for png in "$AVATAR_DIR"/*.png; do
    user="$(basename "$png" .png)"
    user_id="@${user}:${SERVER_NAME}"
    echo "[avatars] ${user_id}"

    # Token for the target user: admin uses own token, others get one minted
    # via the admin login-as-user API (no password needed).
    if [[ "$user" == "$ADMIN_USER" ]]; then
        token="$ADMIN_TOKEN"
    else
        token="$(curl -sf -X POST "${MATRIX_URL}/_synapse/admin/v1/users/${user_id}/login" \
            -H "Authorization: Bearer ${ADMIN_TOKEN}" -d '{}' \
            | json_get access_token)"
    fi

    # 1. Upload the image to the media repository → returns an mxc:// URI.
    mxc="$(curl -sf -X POST "${MATRIX_URL}/_matrix/media/v3/upload?filename=${user}.png" \
        -H "Authorization: Bearer ${token}" \
        -H 'Content-Type: image/png' \
        --data-binary "@${png}" \
        | json_get content_uri)"
    echo "  uploaded: ${mxc}"

    # 2. Point the user's profile avatar at the mxc URI.
    curl -sf -X PUT "${MATRIX_URL}/_matrix/client/v3/profile/${user_id}/avatar_url" \
        -H "Authorization: Bearer ${token}" \
        -H 'Content-Type: application/json' \
        -d "{\"avatar_url\":\"${mxc}\"}" > /dev/null
    echo "  avatar set"

    # Clean up the minted session so we don't accumulate devices.
    if [[ "$user" != "$ADMIN_USER" ]]; then
        curl -sf -X POST "${MATRIX_URL}/_matrix/client/v3/logout" \
            -H "Authorization: Bearer ${token}" > /dev/null || true
    fi
done

echo "[avatars] Done."
