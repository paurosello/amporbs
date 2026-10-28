#!/usr/bin/env bash
# Puts the orb and provider images into a registry the cluster's nodes can
# pull from, and records their digests for deploy.sh.
#
#   ./build.sh                                  build both images into the kind registry
#   IMAGE_REGISTRY=europe-west1-docker.pkg.dev/<project>/amp-orbs \
#     KUBE_CONTEXT=gke_<project>_<zone>_<cluster> ./build.sh
#                                               ... into Artifact Registry, with Cloud Build
#                                               (cluster/gke/up.sh prints this line)
#   IMAGE_SOURCE=ghcr ./build.sh                use the images CI published
#   IMAGE_SOURCE=ghcr IMAGE_TAG=sha-1a2b3c4 ./build.sh
#
# IMAGE_REGISTRY (default localhost:5001/amporbs, cluster/up.sh's registry)
# is the prefix of both image names. A local registry gets images docker
# builds for this machine's architecture. An Artifact Registry repository
# (*-docker.pkg.dev/<project>/<repo>) gets images Cloud Build builds in
# that project from cloudbuild.yaml, for amd64 nodes, with no docker here;
# GHCR images are copied to it with docker, logged in through
# `gcloud auth configure-docker`. KUBE_CONTEXT (default kind-amp-orbs) is
# the cluster.
#
# The provider's kubectl-ate must match the Substrate the cluster runs; its
# version is read from the cluster (SUBSTRATE_VERSION overrides). The Go
# and Ubuntu base images come from versions.env; the Amp CLI is the latest
# release (AMP_VERSION overrides).
#
# GHCR packages of a private repository are private and Substrate cannot
# pull with credentials, so GHCR images are pulled here (with your
# `docker login ghcr.io`) and pushed to the registry.
set -euo pipefail
cd "$(dirname "$0")"

IMAGE_SOURCE="${IMAGE_SOURCE:-local}"
GHCR_REPO="${GHCR_REPO:-ghcr.io/paurosello/amporbs}"
IMAGE_TAG="${IMAGE_TAG:-main}"
CLUSTER="${CLUSTER:-amp-orbs}"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-${CLUSTER}}"
IMAGE_REGISTRY="${IMAGE_REGISTRY:-localhost:${REGISTRY_PORT:-5001}/amporbs}"
if [ -z "${SUBSTRATE_VERSION:-}" ]; then
  SUBSTRATE_VERSION="v$(helm --kube-context "$KUBE_CONTEXT" -n ate-system get metadata substrate -o json | jq -r .version)"
fi

GO_VERSION="$(sed -n 's/^GO_VERSION=//p' versions.env)"
UBUNTU_VERSION="$(sed -n 's/^UBUNTU_VERSION=//p' versions.env)"
AMP_VERSION="${AMP_VERSION:-$(curl -fsSL https://static.ampcode.com/cli/cli-version.txt)}"

case "$(uname -m)" in arm64|aarch64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
case "$IMAGE_REGISTRY" in
  *-docker.pkg.dev/*)
    # Artifact Registry: Cloud Build builds (amd64), docker copies GHCR images.
    PROJECT="$(cut -d/ -f2 <<<"$IMAGE_REGISTRY")"
    BUILDER=cloudbuild; ARCH=amd64
    gcloud auth configure-docker "${IMAGE_REGISTRY%%/*}" --quiet 2>/dev/null ;;
  *) BUILDER=docker ;;
esac

for img in orb provider; do
  case "$IMAGE_SOURCE:$BUILDER" in
    local:docker)
      # The legacy builder builds for the host; BuildKit sets BUILDPLATFORM itself.
      docker build -q --build-arg BUILDPLATFORM="linux/$ARCH" --build-arg SUBSTRATE_VERSION="$SUBSTRATE_VERSION" \
        --build-arg GO_VERSION="$GO_VERSION" --build-arg UBUNTU_VERSION="$UBUNTU_VERSION" \
        --build-arg AMP_VERSION="$AMP_VERSION" \
        -t "$IMAGE_REGISTRY/$img:dev" "$img-image" >/dev/null
      docker push -q "$IMAGE_REGISTRY/$img:dev" >/dev/null
      ;;
    local:cloudbuild)
      # Builds from the image's directory; the digest comes back with the result.
      digest="$(gcloud builds submit "$img-image" --project "$PROJECT" --config cloudbuild.yaml --quiet \
        --substitutions "_IMAGE=$IMAGE_REGISTRY/$img:dev,_SUBSTRATE_VERSION=$SUBSTRATE_VERSION,_GO_VERSION=$GO_VERSION,_UBUNTU_VERSION=$UBUNTU_VERSION,_AMP_VERSION=$AMP_VERSION" \
        --format='value(results.images[0].digest)' 2>/dev/null)"
      [ -n "$digest" ] || { echo "cloud build of $img failed (gcloud builds list --project $PROJECT)" >&2; exit 1; }
      echo "$IMAGE_REGISTRY/$img@$digest"
      continue
      ;;
    ghcr:*)
      # CI tags provider images with the Substrate their kubectl-ate is for.
      tag="$IMAGE_TAG"; [ "$img" = provider ] && tag="$IMAGE_TAG-substrate-$SUBSTRATE_VERSION"
      docker pull -q --platform "linux/$ARCH" "$GHCR_REPO/$img:$tag" >/dev/null
      docker tag "$GHCR_REPO/$img:$tag" "$IMAGE_REGISTRY/$img:dev"
      docker push -q "$IMAGE_REGISTRY/$img:dev" >/dev/null
      ;;
    *) echo "IMAGE_SOURCE must be local or ghcr" >&2; exit 1 ;;
  esac
  # The digest in this registry (the same image may have been pushed elsewhere).
  digest="$(docker inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE_REGISTRY/$img:dev" \
    | grep "^$IMAGE_REGISTRY/$img@" | head -1 | cut -d@ -f2)"
  echo "$IMAGE_REGISTRY/$img@$digest"
done > .images
echo "substrate $SUBSTRATE_VERSION" >> .images
# The Amp CLI baked into the images (for a GHCR build, the one CI recorded).
if [ "$IMAGE_SOURCE" = ghcr ]; then
  AMP_VERSION="$(docker inspect --format '{{index .Config.Labels "io.ampcode.cli.version"}}' "$IMAGE_REGISTRY/orb:dev")"
fi
echo "amp $AMP_VERSION" >> .images

cat .images
