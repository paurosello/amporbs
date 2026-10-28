#!/usr/bin/env bash
# Compares the versions pinned in versions.env (and the Amp CLI in the last
# build's .images) with the latest upstream releases. Exits 1 when
# something is behind. See "Bumping versions" in the README.
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=../versions.env
. ./versions.env

latest_substrate="$(curl -fsSL https://api.github.com/repos/kagent-dev/substrate/releases/latest | jq -r .tag_name)"
latest_go="$(curl -fsSL 'https://go.dev/VERSION?m=text' | head -1 | sed 's/^go//')"
latest_amp="$(curl -fsSL https://static.ampcode.com/cli/cli-version.txt)"
built_amp="$(sed -n 's/^amp //p' .images 2>/dev/null || true)"

behind=0
row() {
  local name="$1" pinned="$2" latest="$3" state=ok
  if [ "$pinned" != "$latest" ]; then state=behind; behind=1; fi
  printf '%-10s %-24s %-24s %s\n' "$name" "$pinned" "$latest" "$state"
}
printf '%-10s %-24s %-24s %s\n' COMPONENT PINNED LATEST STATE
row substrate "$SUBSTRATE_VERSION" "$latest_substrate"
row go "$GO_VERSION" "$latest_go"
row amp "${built_amp:-not built}" "$latest_amp"
printf '%-10s %-24s %-24s %s\n' ubuntu "$UBUNTU_VERSION" "(LTS, check manually)" -
exit "$behind"
