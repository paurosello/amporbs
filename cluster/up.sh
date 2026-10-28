#!/usr/bin/env bash
# Creates a kind cluster with a local registry and installs Agent Substrate
# from its published Helm charts, then the amp-orbs namespace and WorkerPool.
# cluster/gke/up.sh does the same on a GKE cluster.
#
#   cluster/up.sh                      cluster "amp-orbs", registry on :5001
#   CLUSTER=foo REGISTRY_PORT=5002 cluster/up.sh
#
# SUBSTRATE_VERSION (default from versions.env) is a kagent-dev/substrate
# release; deploy/substrate/<series>/ holds the manifests for its vX.Y.
# Upgrading an existing cluster to a new release is not supported: run
# cluster/down.sh first (see "Bumping versions" in the README).
#
# Needs docker, kind, kubectl, helm and go (substrate's ate-setup and
# PostgreSQL bootstrap run from a pinned checkout). Safe to rerun.
set -euo pipefail
cd "$(dirname "$0")/.."

CLUSTER="${CLUSTER:-amp-orbs}"
CONTEXT="kind-${CLUSTER}"
REGISTRY=kind-registry
REGISTRY_PORT="${REGISTRY_PORT:-5001}"
VALUES=cluster/substrate-values.yaml
WORKERPOOL=workerpool.yaml
POSTGRES_ARGS=(--kind)
HELM_EXTRA=()
. cluster/lib.sh
check_substrate_version

step "local registry ${REGISTRY} on 127.0.0.1:${REGISTRY_PORT}"
if [ "$(docker inspect -f '{{.State.Running}}' "$REGISTRY" 2>/dev/null || true)" != true ]; then
  docker run -d --restart=always -p "127.0.0.1:${REGISTRY_PORT}:5000" --name "$REGISTRY" registry:3 >/dev/null
fi

step "kind cluster ${CLUSTER}"
if ! kind get clusters | grep -qx "$CLUSTER"; then
  kind create cluster --name "$CLUSTER" --config cluster/kind-config.yaml
fi
# containerd pulls localhost:<port>/... from the registry container.
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec "$node" mkdir -p "/etc/containerd/certs.d/localhost:${REGISTRY_PORT}"
  printf '[host."http://%s:5000"]\n' "$REGISTRY" \
    | docker exec -i "$node" cp /dev/stdin "/etc/containerd/certs.d/localhost:${REGISTRY_PORT}/hosts.toml"
done
if [ "$(docker inspect -f '{{json .NetworkSettings.Networks.kind}}' "$REGISTRY")" = null ]; then
  docker network connect kind "$REGISTRY"
fi

substrate_checkout
install_substrate
install_amp_orbs

printf '\nSubstrate %s is up on %s. Next: ./build.sh && ./deploy.sh\n' "$SUBSTRATE_VERSION" "$CONTEXT"
