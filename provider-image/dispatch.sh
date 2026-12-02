#!/usr/bin/env bash
# Dispatch program for `amp orb provider`: runs each Amp orb as an Agent
# Substrate actor. Amp sets ORB_OPERATION (spawn | pause | delete), ORB_ID,
# ORB_IMAGE, ORB_SNAPSHOT_ID, and on spawn ORB_TOKEN and AMP_URL. Every
# operation is idempotent and finishes well within Amp's five minutes.
#
#   spawn  create the actor if missing (from the ORB_SNAPSHOT_ID tag when
#          there is one, else from the template's golden snapshot), give
#          it its egress policy, then POST the token to orbd through
#          atenet-router, which resumes a suspended actor on the way.
#   pause  suspend the actor (a full snapshot: disk and processes) and,
#          with ORB_SNAPSHOT_ID, tag that snapshot for later spawns.
#   delete delete the actor in any state.
#
# ORB_IMAGE is ignored: Amp's image is amd64 only, and the template pins
# our arm64 image by digest.
set -euo pipefail

ATESPACE="${ORB_ATESPACE:-amp-orbs}"
TEMPLATE="${ORB_TEMPLATE:?ORB_TEMPLATE is not set}"
ROUTER="${ORB_ROUTER:-https://atenet-router.ate-system.svc}"
# The router takes only mTLS: the pod's certificate (its ServiceAccount's
# SPIFFE ID, which the router must allow) and the CA of the router's own.
ROUTER_CLIENT="${ORB_ROUTER_CLIENT:-/var/run/secrets/router-client}"
EGRESS_POLICY="${ORB_EGRESS_POLICY:-/etc/amporbs/egress-policy.yaml}"

log() { echo "[dispatch ${ORB_OPERATION:-?} ${ORB_ID:-?}] $*" >&2; }
ate() { kubectl-ate --endpoint "${ATE_ENDPOINT}" --token-file "${ATE_TOKEN_FILE}" "$@"; }

# dns_label maps an Amp ID (e.g. amp-T-0199...) to a DNS-1123 label.
dns_label() {
  local prefix="$1" id="$2" s
  s="$(printf '%s' "$id" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -e 's/^-*//' -e 's/-*$//')"
  s="${prefix}${s}"
  if [ "${#s}" -gt 63 ]; then
    s="${s:0:50}-$(printf '%s' "$id" | sha256sum | cut -c1-12)"
  fi
  printf '%s' "$s"
}

# actor_state prints the actor's state, or NOTFOUND.
actor_state() {
  local out
  if out="$(ate get actor "$ACTOR" -a "$ATESPACE" -o json 2>&1)"; then
    jq -r '.status.state' <<<"$out"
  elif grep -q 'NotFound' <<<"$out"; then
    echo NOTFOUND
  else
    log "get actor failed: $out"
    return 1
  fi
}

tag_exists() {
  ate get tag "$1" -a "$ATESPACE" >/dev/null 2>&1
}

# ignore_exists runs a create and treats AlreadyExists as success.
ignore_exists() {
  local out
  if ! out="$("$@" 2>&1)"; then
    grep -q 'AlreadyExists' <<<"$out" || { log "$out"; return 1; }
  fi
}

wait_state() {
  local want="$1" state
  for _ in $(seq 1 120); do
    state="$(actor_state)"
    [ "$state" = "$want" ] && return 0
    sleep 1
  done
  log "actor still $state, wanted $want"
  return 1
}

spawn() {
  local state
  state="$(actor_state)"
  if [ "$state" = NOTFOUND ]; then
    if [ -n "${SNAPSHOT_TAG}" ] && tag_exists "$SNAPSHOT_TAG"; then
      log "creating actor $ACTOR from snapshot tag $SNAPSHOT_TAG"
      ignore_exists ate create actor "$ACTOR" -a "$ATESPACE" --template "$TEMPLATE" --tag "$SNAPSHOT_TAG"
    else
      log "creating actor $ACTOR from template $TEMPLATE"
      ignore_exists ate create actor "$ACTOR" -a "$ATESPACE" --template "$TEMPLATE"
    fi
  else
    log "actor $ACTOR is $state"
  fi
  # Without a policy an actor has no egress at all. (`get egress-policy`
  # exits 0 when there is none, so just create and accept AlreadyExists.)
  ignore_exists ate create egress-policy "$ACTOR" -a "$ATESPACE" -f "$EGRESS_POLICY"

  # The router resumes the actor and holds the request until its wakeup
  # probe passes. orbd answers 202 when it starts bootstrap, 200 when this
  # token's bootstrap already runs.
  local body code
  body="$(jq -nc --arg t "$ORB_TOKEN" --arg u "${AMP_URL:-}" '{token: $t, ampUrl: $u}')"
  # With every worker busy the router holds the request for 60s and then
  # answers 503 "no worker has room for the actor": wait longer than that.
  for attempt in $(seq 1 10); do
    rm -f /tmp/bootstrap.out
    code="$(curl -s -o /tmp/bootstrap.out -w '%{http_code}' -m 75 \
      --cacert "$ROUTER_CLIENT/router-ca.pem" \
      --cert "$ROUTER_CLIENT/credential-bundle.pem" --key "$ROUTER_CLIENT/credential-bundle.pem" \
      -H "ate-target-actor: ${ATESPACE}/${ACTOR}" -H 'content-type: application/json' \
      -X POST --data "$body" "${ROUTER}/bootstrap" || true)"
    if [ "$code" = 200 ] || [ "$code" = 202 ]; then
      log "orbd: $(cat /tmp/bootstrap.out)"
      return 0
    fi
    log "bootstrap attempt $attempt: HTTP $code $(cat /tmp/bootstrap.out 2>/dev/null)"
    sleep 3
  done
  return 1
}

pause() {
  local state
  state="$(actor_state)"
  case "$state" in
    NOTFOUND) log "no actor $ACTOR"; return 0 ;;
    ACTOR_STATE_SUSPENDED) ;;
    ACTOR_STATE_CRASHED)
      # Keep what the last snapshot had.
      ate revert actor "$ACTOR" -a "$ATESPACE" >/dev/null ;;
    *)
      log "suspending $ACTOR ($state)"
      # Substrate suspends asynchronously by default and may keep the
      # snapshot only on the node; sync returns once it is in the bucket,
      # where it survives the node and can be tagged.
      ate suspend actor "$ACTOR" -a "$ATESPACE" --mode sync >/dev/null
      wait_state ACTOR_STATE_SUSPENDED ;;
  esac
  if [ -n "${SNAPSHOT_TAG}" ]; then
    # A tag holds its own copy of the snapshot; replace it with this one.
    if tag_exists "$SNAPSHOT_TAG"; then
      ate delete tag "$SNAPSHOT_TAG" -a "$ATESPACE" >/dev/null
    fi
    log "tagging snapshot as $SNAPSHOT_TAG"
    # Substrate refuses to tag a snapshot until its upload to the bucket has
    # finished; the sync suspend above waits for it, this covers a retry.
    local out
    for _ in $(seq 1 90); do
      if out="$(ate create tag "$SNAPSHOT_TAG" -a "$ATESPACE" --actor "$ACTOR" 2>&1)" \
          || grep -q 'AlreadyExists' <<<"$out"; then
        return 0
      fi
      grep -q 'not uploaded yet' <<<"$out" || { log "$out"; return 1; }
      sleep 2
    done
    log "snapshot of $ACTOR still not uploaded: $out"
    return 1
  fi
}

delete() {
  local out
  if ! out="$(ate delete actor "$ACTOR" -a "$ATESPACE" 2>&1)"; then
    grep -q 'NotFound' <<<"$out" || { log "$out"; return 1; }
  fi
  log "deleted $ACTOR"
}

: "${ORB_ID:?ORB_ID is not set}"
ACTOR="$(dns_label "" "$ORB_ID")"
SNAPSHOT_TAG=""
if [ -n "${ORB_SNAPSHOT_ID:-}" ]; then
  # Amp's snapshot IDs already start with snap-.
  case "$ORB_SNAPSHOT_ID" in
    snap-*) SNAPSHOT_TAG="$(dns_label "" "$ORB_SNAPSHOT_ID")" ;;
    *) SNAPSHOT_TAG="$(dns_label snap- "$ORB_SNAPSHOT_ID")" ;;
  esac
fi

case "${ORB_OPERATION:-}" in
  spawn) spawn ;;
  pause) pause ;;
  delete) delete ;;
  *) log "unknown operation"; exit 2 ;;
esac
