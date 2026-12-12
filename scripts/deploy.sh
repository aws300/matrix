#!/bin/bash
# deploy.sh — Push the Helm chart OCI and deploy Matrix to the current Kubernetes cluster.
#
# All container images are OFFICIAL upstream images (Synapse, Element Web,
# Synapse Admin) — nothing is built or pushed here except the Helm chart.
# The current kubeconfig / in-cluster context is used as-is; no cluster
# switching is performed.
#
# Usage:
#   ./deploy.sh <command>
#
# Commands:
#   chart    — Package and push Helm chart to ghcr.io OCI
#   deploy   — Deploy the chart to the current cluster
#   all      — Push chart + deploy
#   test     — Smoke-test the deployed services
#   image    — Build+push the matrix-gc image (ghcr.io/aws300/matrix:gc)
#   gc       — Build+push the matrix-gc image, then run the room GC once
#   delete   — Uninstall the Helm release

set -euo pipefail

# ============================================================
# Config
# ============================================================
# GitHub Container Registry: the Helm chart and the matrix-gc image.
GHCR_OWNER="${GHCR_OWNER:-aws300}"
GHCR_REGISTRY="ghcr.io"

HELM_RELEASE_NAME="${HELM_RELEASE_NAME:-matrix}"
HELM_NAMESPACE="${HELM_NAMESPACE:-matrix}"
HELM_CHART_PATH="${HELM_CHART_PATH:-charts/}"
HELM_VALUES_FILE="${HELM_VALUES_FILE:-}"

FRONTEND_HOST="${FRONTEND_HOST:-matrix.example.com}"
ADMIN_HOST="${ADMIN_HOST:-matrix-admin.example.com}"

# The only custom image (matrix-gc) shares the chart's ghcr repository under
# the "gc" tag. The package is public, so the cluster needs no pull secret.
GC_IMAGE="${GC_IMAGE:-${GHCR_REGISTRY}/${GHCR_OWNER}/matrix:gc}"
# The cluster mixes arm64 and amd64 nodes; build both.
IMAGE_PLATFORM="${IMAGE_PLATFORM:-linux/arm64,linux/amd64}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ============================================================
# Helpers
# ============================================================
log()  { echo "[deploy] $*"; }
info() { echo "[deploy] INFO:  $*"; }
warn() { echo "[deploy] WARN:  $*" >&2; }
fail() { echo "[deploy] ERROR: $*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: $0 <command>

Deploys Matrix (Synapse + Element Web + Synapse Admin) using official
upstream images and the current kube context.

Commands:
  chart     Package and push Helm chart to oci://${GHCR_REGISTRY}/${GHCR_OWNER}
  deploy    Deploy the chart to the current cluster
  all       Push chart + deploy
  test      Smoke-test the deployed services
  image     Build+push the matrix-gc image to ${GC_IMAGE}
  gc        Build+push the matrix-gc image, then run the room GC once.
            Flags: --dry-run (list only), --no-build (skip image build/push).
  delete    Uninstall the Helm release

GHCR authentication for 'chart' (any one of):
  GHCR_TOKEN / GITHUB_TOKEN   GitHub token with write:packages scope
  gh auth token               Used automatically if the GitHub CLI is logged in

Optional environment variables:
  GHCR_OWNER          ghcr namespace (default: aws300)
  GC_IMAGE            default: ghcr.io/aws300/matrix:gc
  IMAGE_PLATFORM      default: linux/arm64,linux/amd64
  HELM_RELEASE_NAME   default: matrix
  HELM_NAMESPACE      default: matrix
  HELM_VALUES_FILE    default: (none, uses charts/values.yaml)
  FRONTEND_HOST       default: matrix.example.com
  ADMIN_HOST          default: matrix-admin.example.com
EOF
}

check_deps() {
    # Per-command tool requirements. gc builds/pushes an image and runs the
    # cleaner locally; the rest drive Helm/kubectl.
    local cmds
    case "${1:-}" in
        image) cmds="docker" ;;
        gc) cmds="docker python3" ;;
        *)  cmds="kubectl helm" ;;
    esac
    local missing=()
    for cmd in $cmds; do
        command -v "$cmd" &>/dev/null || missing+=("$cmd")
    done
    [[ ${#missing[@]} -gt 0 ]] && fail "Missing tools: ${missing[*]}"
    info "Dependencies OK: ${cmds// / / }"
}

_ghcr_token() {
    if [[ -n "${GHCR_TOKEN:-}" ]]; then
        echo "$GHCR_TOKEN"
    elif [[ -n "${GITHUB_TOKEN:-}" ]]; then
        echo "$GITHUB_TOKEN"
    elif command -v gh &>/dev/null; then
        gh auth token 2>/dev/null || true
    fi
}

ghcr_helm_login() {
    log "Logging Helm into ${GHCR_REGISTRY} OCI registry..."
    local token user
    token="$(_ghcr_token)"
    user="${GHCR_USER:-${USER:-token}}"
    [[ -z "$token" ]] && fail "No GHCR token. Set GHCR_TOKEN / GITHUB_TOKEN, or run 'gh auth login'."
    echo "$token" | helm registry login "$GHCR_REGISTRY" --username "$user" --password-stdin \
        || fail "GHCR helm login failed"
    info "GHCR helm login OK"
}

# ============================================================
# Chart
# ============================================================
push_chart() {
    log "========== Packaging and pushing Helm chart to ghcr.io OCI =========="
    ghcr_helm_login

    local chart_dir="$SCRIPT_DIR/$HELM_CHART_PATH"
    [[ -d "$chart_dir" ]] || fail "Helm chart directory not found: $chart_dir"

    local version
    version="$(grep '^version:' "$chart_dir/Chart.yaml" | awk '{print $2}')"
    [[ -z "$version" ]] && fail "Could not read version from Chart.yaml"
    info "Chart version: $version"

    local pkg_dir
    pkg_dir="$(mktemp -d)"
    # Expand now: pkg_dir is local and gone by the time EXIT fires.
    # shellcheck disable=SC2064
    trap "rm -rf '$pkg_dir'" EXIT

    helm package "$chart_dir" --destination "$pkg_dir" \
        || fail "helm package failed"

    local pkgs pkg_file
    pkgs=("$pkg_dir"/*.tgz)
    pkg_file="${pkgs[0]}"

    helm push "$pkg_file" "oci://${GHCR_REGISTRY}/${GHCR_OWNER}" \
        || fail "helm push failed"

    info "Helm chart pushed: oci://${GHCR_REGISTRY}/${GHCR_OWNER}/matrix:${version}"
    log "========== Helm chart pushed =========="
}

# ============================================================
# Deploy
# ============================================================
deploy_helm() {
    log "========== Deploying Helm chart =========="

    [[ -d "$SCRIPT_DIR/$HELM_CHART_PATH" ]] \
        || fail "Helm chart directory not found: $SCRIPT_DIR/$HELM_CHART_PATH"

    info "Release:    $HELM_RELEASE_NAME"
    info "Namespace:  $HELM_NAMESPACE"
    info "Chart:      $SCRIPT_DIR/$HELM_CHART_PATH"

    local values_args=()
    if [[ -n "$HELM_VALUES_FILE" ]]; then
        [[ -f "$SCRIPT_DIR/$HELM_VALUES_FILE" ]] \
            || fail "Helm values file not found: $SCRIPT_DIR/$HELM_VALUES_FILE"
        values_args=(--values "$SCRIPT_DIR/$HELM_VALUES_FILE")
        info "Values:     $SCRIPT_DIR/$HELM_VALUES_FILE"
    fi

    helm upgrade --install "$HELM_RELEASE_NAME" "$SCRIPT_DIR/$HELM_CHART_PATH" \
        --namespace "$HELM_NAMESPACE" \
        --create-namespace \
        --wait --timeout 10m \
        "${values_args[@]}" \
        "$@" \
        || fail "Helm deploy failed"

    log "Helm deploy successful"

    log "Checking deployment status..."
    kubectl get all -n "$HELM_NAMESPACE" 2>&1 || true
}

# ============================================================
# Test / delete
# ============================================================
test_deployment() {
    log "========== Testing deployment =========="

    log "1. Synapse health (in-cluster):"
    if kubectl run --rm -i matrix-test-health --image=curlimages/curl:8.14.1 --restart=Never \
        -n "$HELM_NAMESPACE" -- \
        curl -sf "http://matrix-synapse.${HELM_NAMESPACE}.svc.cluster.local:8008/health"; then
        info "Synapse healthy"
    else
        warn "Synapse not responding"
    fi

    log "2. Matrix client API versions (public):"
    if curl -sf "https://${FRONTEND_HOST}/_matrix/client/versions" > /dev/null; then
        info "Public client API OK"
    else
        warn "Public client API not reachable (DNS/cert may not be ready)"
    fi

    log "3. Element Web (public):"
    if curl -sf "https://${FRONTEND_HOST}/" > /dev/null; then
        info "Element Web OK"
    else
        warn "Element Web not reachable"
    fi

    log "4. Admin panel (public):"
    if curl -sf "https://${ADMIN_HOST}/" > /dev/null; then
        info "Admin panel OK"
    else
        warn "Admin panel not reachable"
    fi

    log "Pods:"
    kubectl get pods -n "$HELM_NAMESPACE"
}

delete_release() {
    log "Uninstalling Helm release '$HELM_RELEASE_NAME' from namespace '$HELM_NAMESPACE' ..."
    helm uninstall "$HELM_RELEASE_NAME" --namespace "$HELM_NAMESPACE" || warn "uninstall failed"
    warn "PVC 'matrix-data' and the 'synapse' database are NOT deleted automatically."
}

# ============================================================
# GC (single-member room cleanup) — build image + run once
# ============================================================
ghcr_docker_login() {
    # Reuse an existing `docker login ghcr.io` when no token is supplied.
    local token user
    token="$(_ghcr_token)"
    if [[ -z "$token" ]]; then
        info "No GHCR token; using the existing docker credentials for ${GHCR_REGISTRY}"
        return
    fi
    user="${GHCR_USER:-${USER:-token}}"
    echo "$token" | docker login "$GHCR_REGISTRY" --username "$user" --password-stdin \
        || fail "GHCR docker login failed"
}

build_push_gc() {
    log "========== Building and pushing matrix-gc image =========="
    ghcr_docker_login
    docker buildx build --platform "$IMAGE_PLATFORM" -t "$GC_IMAGE" --push \
        "$SCRIPT_DIR/docker/gc" || fail "matrix-gc build/push failed"
    info "Pushed: $GC_IMAGE ($IMAGE_PLATFORM)"
}

# Run the GC once, locally, against the live Synapse admin API — for manual
# testing of the same process the CronJob runs in-cluster.
run_gc() {
    local dry_run="false" do_build="true"
    for a in "$@"; do
        case "$a" in
            --dry-run) dry_run="true" ;;
            --no-build) do_build="false" ;;
            *) fail "Unknown gc flag: $a" ;;
        esac
    done

    [[ "$do_build" == "true" ]] && build_push_gc

    log "========== Running room GC once (dry_run=${dry_run}) =========="
    command -v python3 &>/dev/null || fail "python3 required to run gc locally"

    # Pull the registration shared secret straight from the chart values so the
    # local run matches what the in-cluster CronJob uses.
    local secret
    secret="$(grep -A6 'secrets:' "$SCRIPT_DIR/$HELM_CHART_PATH/values.yaml" \
        | grep 'registrationSharedSecret:' | head -1 | sed -E 's/.*"(.*)".*/\1/')"
    [[ -z "$secret" ]] && fail "Could not read registrationSharedSecret from values.yaml"

    SYNAPSE_URL="${GC_SYNAPSE_URL:-https://${FRONTEND_HOST}}" \
    REGISTRATION_SHARED_SECRET="$secret" \
    GC_DRY_RUN="$dry_run" \
    GC_MEMBER_THRESHOLD="${GC_MEMBER_THRESHOLD:-1}" \
    GC_BLOCK="${GC_BLOCK:-false}" \
        python3 -u "$SCRIPT_DIR/docker/gc/gc.py" || fail "GC run failed"

    log "========== GC run complete =========="
}

# ============================================================
# Main
# ============================================================
COMMAND="${1:-}"
if [[ -z "$COMMAND" ]]; then
    usage >&2
    exit 1
fi
shift || true

check_deps "$COMMAND"

case "$COMMAND" in
    chart)    push_chart ;;
    image)    build_push_gc ;;
    deploy)   deploy_helm "$@" ;;
    all)      push_chart && deploy_helm "$@" ;;
    test)     test_deployment ;;
    gc)       run_gc "$@" ;;
    delete)   delete_release ;;
    *)        echo "[deploy] ERROR: Unknown command: $COMMAND" >&2
              echo "" >&2
              usage >&2
              exit 1 ;;
esac
