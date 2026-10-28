# An Amp orb image for Agent Substrate, for linux/amd64 and linux/arm64
# (Amp's own image is amd64 only, and gVisor on an arm64 node cannot run
# it). It meets the requirements in https://ampcode.com/docs/orbs/self-hosted
# ("Custom images"), plus orbd, the actor entrypoint that starts
# `amp orb bootstrap` when handed a token.
#
# Works with BuildKit (`docker buildx build --platform ...`) and with the
# legacy builder, which builds for the host's architecture.
# BuildKit sets BUILDPLATFORM; build.sh passes it to the legacy builder.
# build.sh and CI pass the versions from versions.env.
ARG BUILDPLATFORM
ARG GO_VERSION
ARG UBUNTU_VERSION
FROM --platform=$BUILDPLATFORM golang:${GO_VERSION} AS orbd
ARG TARGETARCH
WORKDIR /src
COPY orbd/ .
RUN CGO_ENABLED=0 GOARCH="${TARGETARCH:-$(go env GOARCH)}" go build -trimpath -o /orbd .

FROM ubuntu:${UBUNTU_VERSION}
ARG AMP_VERSION
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bash coreutils util-linux ca-certificates git sudo curl tmux ripgrep gh \
      openssh-client nodejs npm less procps unzip xz-utils \
    && rm -rf /var/lib/apt/lists/*
# The default user Amp expects: `user`, a writable /home/user, passwordless
# sudo. (On Substrate the bootstrap runs as root anyway, see README.)
RUN userdel -r ubuntu 2>/dev/null; \
    groupadd -g 1000 user && useradd -m -u 1000 -g user -s /bin/bash user \
    && echo 'user ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/user && chmod 0440 /etc/sudoers.d/user
RUN set -eu; \
    case "$(dpkg --print-architecture)" in amd64) p=linux-x64 ;; arm64) p=linux-arm64 ;; *) exit 1 ;; esac; \
    v="${AMP_VERSION:-$(curl -fsSL https://static.ampcode.com/cli/cli-version.txt)}"; \
    curl -fsSL "https://static.ampcode.com/cli/$v/amp-$p.gz" | gunzip > /usr/local/bin/amp; \
    chmod 0755 /usr/local/bin/amp; /usr/local/bin/amp --version
COPY --from=orbd /orbd /usr/local/bin/orbd
# orbd stays root to bind :80.
ENTRYPOINT ["/usr/local/bin/orbd"]
