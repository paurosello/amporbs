# Shared by cluster/up.sh (kind) and cluster/gke/up.sh: the Agent Substrate
# install from its published Helm charts and substrate's own ate-setup,
# then the amp-orbs namespace, WorkerPool, atespace and access policy. The
# caller sets, before sourcing:
#
#   CONTEXT         the kubeconfig context to install into (required)
#   VALUES          values file for the substrate chart (required)
#   WORKERPOOL      WorkerPool manifest under deploy/substrate/<series>/ (required)
#   POSTGRES_ARGS   extra arguments for hack/install-postgres.sh (array; --kind on kind)
#   HELM_EXTRA      extra arguments for the substrate chart (array; --set ...)
#
# and runs from the repository root. SUBSTRATE_VERSION (default from
# versions.env) is a kagent-dev/substrate release; deploy/substrate/<series>/
# holds the manifests for its vX.Y. Upgrading an existing cluster to a new
# release is not supported (see "Bumping versions" in the README).
: "${CONTEXT:?}" "${VALUES:?}" "${WORKERPOOL:?}"

PINNED_SUBSTRATE_VERSION="$(sed -n 's/^SUBSTRATE_VERSION=//p' versions.env)"
SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-$PINNED_SUBSTRATE_VERSION}"
SERIES="$(echo "$SUBSTRATE_VERSION" | cut -d. -f1-2)"
CHART_VERSION="${SUBSTRATE_VERSION#v}"
CHARTS=oci://ghcr.io/kagent-dev/substrate/helm
SRC=.cache/substrate-${SUBSTRATE_VERSION}
K=(kubectl --context "$CONTEXT")

step() { printf '\n== %s\n' "$*"; }

# ate-setup and kubectl-ate from the release's checkout. As the release's
# shared ate-client, kubectl-ate is a bootstrap global owner.
ate_setup() { (cd "$SRC" && go run -mod=vendor ./cmd/ate-setup --context "$CONTEXT" --no-dev-env "$@"); }
ate() { ".cache/bin/kubectl-ate-$SUBSTRATE_VERSION" --context "$CONTEXT" "$@"; }
ignore_exists() { local out; out="$("$@" 2>&1)" || grep -q AlreadyExists <<<"$out" || { echo "$out" >&2; return 1; }; }

# check_substrate_version refuses a cluster on another release and the
# absence of manifests for this one.
check_substrate_version() {
  local installed
  [ -d "deploy/substrate/$SERIES" ] || { echo "no manifests for substrate $SERIES in deploy/substrate/" >&2; exit 1; }
  [ -f "deploy/substrate/$SERIES/$WORKERPOOL" ] || { echo "no deploy/substrate/$SERIES/$WORKERPOOL" >&2; exit 1; }
  installed="$(helm --kube-context "$CONTEXT" -n ate-system get metadata substrate -o json 2>/dev/null | jq -r '"v" + .version' || true)"
  if [ -n "$installed" ] && [ "$installed" != "$SUBSTRATE_VERSION" ]; then
    echo "$CONTEXT runs substrate $installed, not $SUBSTRATE_VERSION: remove it first (cluster/down.sh or cluster/gke/down.sh)" >&2
    exit 1
  fi
}

# substrate_checkout clones the release (ate-setup, the PostgreSQL
# bootstrap) and builds its kubectl-ate.
substrate_checkout() {
  step "substrate ${SUBSTRATE_VERSION} checkout (ate-setup, PostgreSQL bootstrap)"
  if [ ! -d "$SRC" ]; then
    git clone -q --depth 1 --branch "$SUBSTRATE_VERSION" https://github.com/kagent-dev/substrate "$SRC"
  fi
  mkdir -p .cache/bin
  if [ ! -x ".cache/bin/kubectl-ate-$SUBSTRATE_VERSION" ]; then
    (cd "$SRC" && go build -mod=vendor -o "../bin/kubectl-ate-$SUBSTRATE_VERSION" ./cmd/kubectl-ate)
  fi
}

# install_substrate installs the CRDs, the pod certificate controller, the
# CA and JWT pools, API authentication, PostgreSQL and the substrate chart.
install_substrate() {
  step "substrate CRDs"
  helm upgrade --install substrate-crds "$CHARTS/substrate-crds" --version "$CHART_VERSION" \
    --kube-context "$CONTEXT" --wait

  step "pod certificate controller"
  "${K[@]}" create namespace ate-system --dry-run=client -o yaml | "${K[@]}" apply -f - >/dev/null
  if ! "${K[@]}" get namespace podcertificate-controller-system >/dev/null 2>&1; then
    ate_setup create podcertificate-controller-cas
  fi
  helm upgrade --install substrate-podcert "$CHARTS/substrate-podcert" --version "$CHART_VERSION" \
    --kube-context "$CONTEXT" --namespace podcertificate-controller-system --create-namespace --wait

  step "substrate CA and JWT pools, API authentication"
  local s name kind
  for s in actor-id-ca-pool:secret actor-id-ca-certs:secret actor-id-jwt-pool:secret \
           egress-mitm-ca-pool:secret ate-api-authentication:configmap; do
    name="${s%%:*}" kind="${s##*:}"
    if ! "${K[@]}" -n ate-system get "$kind" "$name" >/dev/null 2>&1; then
      case "$name" in
        actor-id-jwt-pool) ate_setup create jwt-authority-pool ;;
        ate-api-authentication) ate_setup create api-authentication-config ;;
        *) ate_setup create "$name" ;;
      esac
    fi
  done

  step "PostgreSQL"
  if ! "${K[@]}" -n ate-system get secret substrate-postgres-owner >/dev/null 2>&1; then
    # ${arr[@]+"${arr[@]}"}: an empty array is "unbound" to bash 3.2 (macOS).
    KUBECTL_CONTEXT="$CONTEXT" "$SRC/hack/install-postgres.sh" ${POSTGRES_ARGS[@]+"${POSTGRES_ARGS[@]}"}
  fi

  step "substrate"
  helm upgrade --install substrate "$CHARTS/substrate" --version "$CHART_VERSION" \
    --kube-context "$CONTEXT" --namespace ate-system -f "$VALUES" ${HELM_EXTRA[@]+"${HELM_EXTRA[@]}"} --wait --timeout 10m
}

# install_amp_orbs creates the amp-orbs namespace and WorkerPool, waits for
# the workers, and creates the atespace and the provider's access policy.
install_amp_orbs() {
  step "amp-orbs namespace, WorkerPool and atespace"
  "${K[@]}" apply -f deploy/00-namespace.yaml
  sed "s#__SUBSTRATE_VERSION__#${SUBSTRATE_VERSION}#" "deploy/substrate/$SERIES/$WORKERPOOL" | "${K[@]}" apply -f -
  "${K[@]}" -n amp-orbs rollout status deploy/amp-orbs --timeout=5m
  ignore_exists ate create atespace amp-orbs
  if [ -f "deploy/substrate/$SERIES/access-policy.yaml" ]; then
    ignore_exists ate create access-policy -a amp-orbs -f "deploy/substrate/$SERIES/access-policy.yaml"
  fi
}
