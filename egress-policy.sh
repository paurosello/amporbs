#!/usr/bin/env bash
# Replaces the egress policy of a running orb actor. It takes effect within
# seconds, DNS included; the orb is not restarted.
#
#   KUBE_CONTEXT=<context> ./egress-policy.sh <actor> deploy/egress-policy-locked.yaml
#   KUBE_CONTEXT=<context> ./egress-policy.sh <actor> deploy/egress-policy.yaml
#
# The update must carry the stored policy's metadata (uid and version are
# preconditions), so this reads it back and swaps in the file's rules.
set -euo pipefail
cd "$(dirname "$0")"

ACTOR="${1:?usage: $0 <actor> <policy.yaml>}"
POLICY="${2:?usage: $0 <actor> <policy.yaml>}"
KUBE_CONTEXT="${KUBE_CONTEXT:-kind-amp-orbs}"
ATESPACE="${ATESPACE:-amp-orbs}"
# The client has to match the server: use the build for the installed version.
SUBSTRATE_VERSION="v$(helm --kube-context "$KUBE_CONTEXT" -n ate-system get metadata substrate -o json | jq -r .version)"
ATE="${KUBECTL_ATE:-.cache/bin/kubectl-ate-$SUBSTRATE_VERSION}"
[ -x "$ATE" ] || { echo "no $ATE: cluster/up.sh or cluster/gke/up.sh builds it" >&2; exit 1; }
ate() { "$ATE" --context "$KUBE_CONTEXT" "$@" 2> >(grep -v '^Warning: no --token-file' >&2); }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
ate get egress-policy "$ACTOR" -a "$ATESPACE" -o yaml | sed '/^rules:/,$d' > "$WORK/policy.yaml"
grep -v '^#' "$POLICY" >> "$WORK/policy.yaml"
ate update egress-policy "$ACTOR" -a "$ATESPACE" -f "$WORK/policy.yaml" -o yaml >/dev/null
ate get egress-policy "$ACTOR" -a "$ATESPACE" -o yaml
