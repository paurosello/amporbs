#!/usr/bin/env bash
# Installs Agent Substrate on an existing GKE cluster, then the amp-orbs
# namespace and WorkerPool: what cluster/up.sh does on kind, with the
# images in Artifact Registry.
#
#   cluster/gke/up.sh
#   CLUSTER=my-cluster LOCATION=europe-west1-b cluster/gke/up.sh
#
# Variables, with their defaults:
#   PROJECT_ID    gcloud config get-value project
#   LOCATION      the cluster's zone or region: gcloud config get-value compute/zone
#   CLUSTER       amp-orbs
#   KUBE_CONTEXT  gke_<PROJECT_ID>_<LOCATION>_<CLUSTER> (what get-credentials writes)
#   REGISTRY      amp-orbs, an Artifact Registry docker repository in the cluster's region
#
# The cluster must exist, on GKE 1.37 or later (Substrate's pod certificate
# APIs); the README has the gcloud command. The script creates the
# repository if the project lacks it and lets the nodes' service account
# pull from it, then installs Substrate like cluster/up.sh, with
# cluster/gke/substrate-values.yaml: snapshots in the chart's in-cluster
# RustFS, images pulled through the node's kubelet credential provider.
#
# Needs gcloud (with gke-gcloud-auth-plugin), kubectl, helm, jq and go.
# Safe to rerun. cluster/gke/down.sh removes it all.
set -euo pipefail
cd "$(dirname "$0")/../.."

PROJECT_ID="${PROJECT_ID:-$(gcloud config get-value project 2>/dev/null)}"
LOCATION="${LOCATION:-$(gcloud config get-value compute/zone 2>/dev/null)}"
CLUSTER="${CLUSTER:-amp-orbs}"
: "${PROJECT_ID:?set PROJECT_ID or gcloud config set project}" "${LOCATION:?set LOCATION or gcloud config set compute/zone}"
KUBE_CONTEXT="${KUBE_CONTEXT:-gke_${PROJECT_ID}_${LOCATION}_${CLUSTER}}"
REGISTRY="${REGISTRY:-amp-orbs}"
# A zone is <region>-<letter>.
REGION="$(sed -E 's/-[a-z]$//' <<<"$LOCATION")"
IMAGE_REGISTRY="${REGION}-docker.pkg.dev/${PROJECT_ID}/${REGISTRY}"

CONTEXT="$KUBE_CONTEXT"
VALUES=cluster/gke/substrate-values.yaml
WORKERPOOL=workerpool-gke.yaml
POSTGRES_ARGS=()
HELM_EXTRA=()
. cluster/lib.sh
gc() { gcloud --project "$PROJECT_ID" "$@"; }

step "cluster ${CLUSTER} in ${LOCATION} (context ${KUBE_CONTEXT})"
if ! kubectl config get-contexts "$KUBE_CONTEXT" -o name >/dev/null 2>&1; then
  gc container clusters get-credentials "$CLUSTER" --location "$LOCATION"
fi
check_substrate_version
# Substrate's pod certificates: served by default from GKE 1.37.
if ! "${K[@]}" api-resources --api-group=certificates.k8s.io -o name 2>/dev/null | grep -q '^podcertificaterequests'; then
  echo "cluster $CLUSTER does not serve certificates.k8s.io PodCertificateRequests: it needs GKE 1.37+ (or 1.36 created with --enable-kubernetes-unstable-apis=certificates.k8s.io/v1beta1/podcertificaterequests,certificates.k8s.io/v1beta1/clustertrustbundles)" >&2
  exit 1
fi
# The nodes' service account pulls the images (atelet uses the node's
# kubelet credential provider).
NODE_SA="$(gc container node-pools list --cluster "$CLUSTER" --location "$LOCATION" --format='value(config.serviceAccount)' | head -1)"
if [ -z "$NODE_SA" ] || [ "$NODE_SA" = default ]; then
  NODE_SA="$(gc projects describe "$PROJECT_ID" --format='value(projectNumber)')-compute@developer.gserviceaccount.com"
fi
echo "nodes run as $NODE_SA"

step "Artifact Registry repository ${IMAGE_REGISTRY}"
if ! gc artifacts repositories describe "$REGISTRY" --location "$REGION" >/dev/null 2>&1; then
  gc artifacts repositories create "$REGISTRY" --location "$REGION" --repository-format docker \
    --labels managed-by=amporbs --description "Amp orb and provider images"
fi
# Read access for the nodes: granted on the repository when you may, else
# a project role of theirs must cover it (editor, viewer, an Artifact
# Registry role).
grant=(artifacts repositories add-iam-policy-binding "$REGISTRY" --location "$REGION"
  --member "serviceAccount:${NODE_SA}" --role roles/artifactregistry.reader --condition=None)
if ! out="$(gc "${grant[@]}" 2>&1)"; then
  grep -q PERMISSION_DENIED <<<"$out" || { echo "$out" >&2; exit 1; }
  roles="$(gc projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' \
    --filter="bindings.members:serviceAccount:${NODE_SA}" --format='value(bindings.role)')"
  if ! grep -qE '^roles/(owner|editor|viewer|artifactregistry\.(reader|writer|repoAdmin|admin))$' <<<"$roles"; then
    echo "the nodes' service account ${NODE_SA} cannot read ${IMAGE_REGISTRY} and you may not grant it; ask a project admin to run" >&2
    echo "  gcloud --project $PROJECT_ID ${grant[*]}" >&2
    exit 1
  fi
  echo "${NODE_SA} reads Artifact Registry through its project role(s): $(tr '\n' ' ' <<<"$roles")"
fi

substrate_checkout
install_substrate
install_amp_orbs

cat <<MSG

Substrate ${SUBSTRATE_VERSION} is up on ${KUBE_CONTEXT}. Next:

  IMAGE_REGISTRY=${IMAGE_REGISTRY} KUBE_CONTEXT=${KUBE_CONTEXT} ./build.sh
  KUBE_CONTEXT=${KUBE_CONTEXT} ./deploy.sh
MSG
