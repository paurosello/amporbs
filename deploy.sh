#!/usr/bin/env bash
# Deploys `amp orb provider` into the cluster from cluster/up.sh or
# cluster/gke/up.sh, with the images build.sh recorded in .images.
#
#   AMP_ORB_PROVIDER_TOKEN=aop_live_... ./deploy.sh
#   KUBE_CONTEXT=gke_<project>_<zone>_<cluster> ./deploy.sh
#
# The token can also live in .env (AMP_ORB_PROVIDER_TOKEN=...), which git
# ignores. KUBE_CONTEXT (default kind-amp-orbs) is the cluster. EGRESS_POLICY
# (default deploy/egress-policy.yaml, open) is the policy each new orb gets;
# deploy/egress-policy-locked.yaml allows only Amp, GitHub and npm.
set -euo pipefail
cd "$(dirname "$0")"

CLUSTER="${CLUSTER:-amp-orbs}"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-${CLUSTER}}"
K=(kubectl --context "$KUBE_CONTEXT")
# root: Substrate starts every actor process as uid 0 and a process that
# switches to uid 1000 cannot exec anything, so Amp's `user` cannot work
# there (see README).
ORBD_RUN_AS="${ORBD_RUN_AS:-root}"

if [ -z "${AMP_ORB_PROVIDER_TOKEN:-}" ] && [ -f .env ]; then
  AMP_ORB_PROVIDER_TOKEN="$(sed -n 's/^AMP_ORB_PROVIDER_TOKEN=//p' .env)"
fi
: "${AMP_ORB_PROVIDER_TOKEN:?set AMP_ORB_PROVIDER_TOKEN or put it in .env}"
[ -f .images ] || { echo "no .images: run ./build.sh first" >&2; exit 1; }
SUBSTRATE_VERSION="v$(helm --kube-context "$KUBE_CONTEXT" -n ate-system get metadata substrate -o json | jq -r .version)"
SERIES="$(echo "$SUBSTRATE_VERSION" | cut -d. -f1-2)"
grep -qx "substrate $SUBSTRATE_VERSION" .images \
  || { echo "the images in .images are not for substrate $SUBSTRATE_VERSION: rerun ./build.sh" >&2; exit 1; }
ORB_IMAGE="$(grep '/orb@' .images)"
PROVIDER_IMAGE="$(grep '/provider@' .images)"

# Templates are immutable: a new image or setting gets a new template.
TEMPLATE="amp-orb-$(printf '%s %s %s' "$ORB_IMAGE" "$ORBD_RUN_AS" "$SUBSTRATE_VERSION" | shasum -a 256 | cut -c1-10)"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
sed -e "s#__ORB_IMAGE__#${ORB_IMAGE}#" -e "s#__ORBD_RUN_AS__#${ORBD_RUN_AS}#" \
  -e 's/^/    /' "deploy/substrate/$SERIES/orb-template.yaml" > "$WORK/orb-template.yaml"
sed 's/^/    /' "${EGRESS_POLICY:-deploy/egress-policy.yaml}" > "$WORK/egress-policy.yaml"
awk -v tmpl="$WORK/orb-template.yaml" -v egress="$WORK/egress-policy.yaml" '
  function cat(f,  l) { while ((getline l < f) > 0) print l; close(f) }
  /^__ORB_TEMPLATE__$/ {cat(tmpl); next} /^__EGRESS_POLICY__$/ {cat(egress); next} {print}' \
  deploy/amp-orb-provider.yaml.tmpl \
  | sed -e "s#__PROVIDER_IMAGE__#${PROVIDER_IMAGE}#" -e "s#__TEMPLATE__#${TEMPLATE}#" \
  > "$WORK/amp-orb-provider.yaml"

"${K[@]}" apply -f deploy/00-namespace.yaml
"${K[@]}" -n amp-orbs create secret generic amp-orb-provider \
  --from-literal=AMP_ORB_PROVIDER_TOKEN="$AMP_ORB_PROVIDER_TOKEN" --dry-run=client -o yaml \
  | "${K[@]}" apply -f -
"${K[@]}" apply -f "$WORK/amp-orb-provider.yaml"
# A new token in the Secret needs a restart; a new image or template rolls by itself.
"${K[@]}" -n amp-orbs rollout restart deploy/amp-orb-provider
"${K[@]}" -n amp-orbs rollout status deploy/amp-orb-provider --timeout=5m
echo "provider running on substrate ${SUBSTRATE_VERSION} with template ${TEMPLATE}"
