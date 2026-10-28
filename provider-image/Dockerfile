# `amp orb provider` with the Agent Substrate dispatch program, for
# linux/amd64 and linux/arm64. kubectl-ate is built from kagent-dev/substrate
# at the version the lab runs (SUBSTRATE_VERSION).
# BuildKit sets BUILDPLATFORM; build.sh passes it to the legacy builder.
# build.sh and CI pass the versions from versions.env.
ARG BUILDPLATFORM
ARG GO_VERSION
ARG UBUNTU_VERSION
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION} AS kubectl-ate
ARG TARGETARCH
ARG SUBSTRATE_VERSION
RUN git clone -q --depth 1 --branch "$SUBSTRATE_VERSION" https://github.com/kagent-dev/substrate /src
WORKDIR /src
RUN CGO_ENABLED=0 GOARCH="${TARGETARCH:-$(go env GOARCH)}" \
    go build -mod=vendor -trimpath -o /kubectl-ate ./cmd/kubectl-ate

FROM ubuntu:${UBUNTU_VERSION}
ARG AMP_VERSION
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash ca-certificates curl jq coreutils sed grep \
    && rm -rf /var/lib/apt/lists/*
RUN set -eu; \
    case "$(dpkg --print-architecture)" in amd64) p=linux-x64 ;; arm64) p=linux-arm64 ;; *) exit 1 ;; esac; \
    v="${AMP_VERSION:-$(curl -fsSL https://static.ampcode.com/cli/cli-version.txt)}"; \
    curl -fsSL "https://static.ampcode.com/cli/$v/amp-$p.gz" | gunzip > /usr/local/bin/amp; \
    chmod 0755 /usr/local/bin/amp; /usr/local/bin/amp --version
COPY --from=kubectl-ate /kubectl-ate /usr/local/bin/kubectl-ate
COPY dispatch.sh setup.sh /opt/amporbs/
RUN userdel -r ubuntu && useradd -m -u 1000 provider
USER provider
WORKDIR /home/provider
ENTRYPOINT ["amp", "orb", "provider", "/opt/amporbs/dispatch.sh"]
