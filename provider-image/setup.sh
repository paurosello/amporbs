#!/usr/bin/env bash
# Init step of the provider pod: make sure the atespace and the orb actor
# template exist, and wait until the template's golden snapshot is built so
# the first spawn restores from it. Templates are immutable, so a new orb
# image comes with a new template name (build.sh derives it from the
# image digest) rather than an update.
set -euo pipefail
ATESPACE="${ORB_ATESPACE:-amp-orbs}"
TEMPLATE="${ORB_TEMPLATE:?ORB_TEMPLATE is not set}"
ate() { kubectl-ate --endpoint "${ATE_ENDPOINT}" --token-file "${ATE_TOKEN_FILE}" "$@"; }

# cluster/up.sh creates the atespace and grants this ServiceAccount editor
# on it; the create below only works where ate-api lets the provider.
for i in $(seq 1 60); do
  ate get atespace "$ATESPACE" >/dev/null 2>&1 && break
  ate create atespace "$ATESPACE" >/dev/null 2>&1 && break
  echo "waiting for ate-api and the atespace $ATESPACE ($i)"; sleep 5
done
if ! ate get actor-template "$TEMPLATE" -a "$ATESPACE" >/dev/null 2>&1; then
  sed "s/__TEMPLATE__/${TEMPLATE}/; s/__ATESPACE__/${ATESPACE}/" /etc/amporbs/orb-template.yaml \
    | ate create actor-template -f -
fi
for i in $(seq 1 120); do
  t="$(ate get actor-template "$TEMPLATE" -a "$ATESPACE" -o json)"
  if [ -n "$(jq -r '.status.goldenSnapshotStatus.goldenTag.name // empty' <<<"$t")" ]; then
    echo "template $TEMPLATE ready"; exit 0
  fi
  if [ -n "$(jq -r '.status.goldenSnapshotStatus.errorMessage // empty' <<<"$t")" ]; then
    # A failed golden build stays failed; delete the template so the next
    # attempt (the init container restarts) builds it again.
    echo "template $TEMPLATE failed: $(jq -r .status.goldenSnapshotStatus.errorMessage <<<"$t")"
    ate delete actor-template "$TEMPLATE" -a "$ATESPACE" || true
    exit 1
  fi
  echo "waiting for the golden snapshot of $TEMPLATE ($i)"; sleep 5
done
exit 1
