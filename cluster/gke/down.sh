#!/usr/bin/env bash
# Removes what cluster/gke/up.sh installed in the cluster: the amp-orbs
# namespace (provider, workers), Substrate with its RustFS volume (every
# snapshot) and CRDs, PostgreSQL and its disk, the pod certificate
# controller. The cluster stays.
#
#   cluster/gke/down.sh                 the cluster's resources only
#   DELETE_CLOUD=1 cluster/gke/down.sh  also the Artifact Registry repository
#                                       (and the images in it)
#
# Takes the same variables as cluster/gke/up.sh.
set -euo pipefail
cd "$(dirname "$0")/../.."

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
LOCATION="${LOCATION:-$(gcloud config get-value compute/zone 2>/dev/null)}"
CLUSTER="${CLUSTER:-amp-orbs}"
: "${PROJECT_ID:?set PROJECT_ID or gcloud config set project}" "${LOCATION:?set LOCATION or gcloud config set compute/zone}"
KUBE_CONTEXT="${KUBE_CONTEXT:-gke_${PROJECT_ID}_${LOCATION}_${CLUSTER}}"
REGISTRY="${REGISTRY:-amp-orbs}"
REGION="$(sed -E 's/-[a-z]$//' <<<"$LOCATION")"
K=(kubectl --context "$KUBE_CONTEXT")
H=(helm --kube-context "$KUBE_CONTEXT")
gc() { gcloud --project "$PROJECT_ID" "$@"; }
step() { printf '\n== %s\n' "$*"; }

step "amp-orbs namespace (provider, workers, actors)"
"${K[@]}" delete namespace amp-orbs --ignore-not-found --timeout=5m

step "substrate, RustFS, PostgreSQL and their volumes"
"${H[@]}" -n ate-system uninstall substrate --ignore-not-found --wait
"${K[@]}" delete namespace ate-system --ignore-not-found --timeout=5m

step "pod certificate controller and CRDs"
"${H[@]}" -n podcertificate-controller-system uninstall substrate-podcert --ignore-not-found --wait
"${K[@]}" delete namespace podcertificate-controller-system --ignore-not-found --timeout=5m
"${H[@]}" uninstall substrate-crds --ignore-not-found --wait

if [ "${DELETE_CLOUD:-0}" = 1 ]; then
  step "Artifact Registry repository ${REGISTRY}"
  if gc artifacts repositories describe "$REGISTRY" --location "$REGION" >/dev/null 2>&1; then
    gc artifacts repositories delete "$REGISTRY" --location "$REGION" --quiet
  fi
else
  echo
  echo "kept the ${REGISTRY} repository in ${REGION}: DELETE_CLOUD=1 removes it"
fi
echo "cluster ${CLUSTER} is still running"
