#!/usr/bin/env bash
# render-values.sh — emit a deploy-time Helm values override on stdout.
#
# Keeps the chart's value structure (the matrix.* keys) out of CI: the
# workflow passes only generic inputs via env vars, this script owns the schema.
#
# Inputs (env):
#   HOST           optional  public frontend host (e.g. matrix.example.com); also
#                            used as the Matrix serverName.
#   ADMIN_HOST     optional  public admin-panel host (e.g. matrix-admin.example.com)
#   OIDC_ENABLED   optional  "false" → password login only. Unset/anything
#                            else keeps OIDC/SSO enabled alongside password
#                            login (default).
#   OIDC_AUTH      optional  OIDC connection string (oidc://CLIENT_ID:SECRET@HOST?scope=...).
#                            Emitted only when set; otherwise the chart's
#                            values.yaml default applies.
#
# All container images are official upstream images pinned in charts/values.yaml;
# there is no per-environment image override.
set -euo pipefail

{
  echo "matrix:"
  if [ -n "${HOST:-}" ]; then
    echo "  serverName: \"${HOST}\""
  fi
  if [ -n "${HOST:-}" ] || [ -n "${ADMIN_HOST:-}" ]; then
    echo "  host:"
    [ -n "${HOST:-}" ]       && echo "    frontend: \"${HOST}\""
    [ -n "${ADMIN_HOST:-}" ] && echo "    admin: \"${ADMIN_HOST}\""
  fi
  if [ "${OIDC_ENABLED:-}" = "false" ]; then
    echo "  auth:"
    echo "    oidcEnabled: false"
  fi
  if [ -n "${OIDC_AUTH:-}" ]; then
    echo "  config:"
    echo "    auth: \"${OIDC_AUTH}\""
  fi
}
