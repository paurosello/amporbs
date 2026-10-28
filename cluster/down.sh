#!/usr/bin/env bash
# Deletes the kind cluster. The registry container stays (its images too);
# `docker rm -f kind-registry` removes it.
set -euo pipefail
kind delete cluster --name "${CLUSTER:-amp-orbs}"
