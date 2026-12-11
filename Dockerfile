# The baked runner image of the briq route (RUNNER_IMAGE in packages/runner, D3). Public on purpose:
# briq pulls public images only, so nothing secret goes in here; the boot secret arrives as env.
# Published from the public repo ci-router/runner, which holds a rendered copy of this file:
# infra/scripts/publish-runner-image.sh.
FROM ubuntu:24.04
LABEL org.opencontainers.image.source="https://github.com/ci-router/runner"
# A briq's process runs as root, and the VM is destroyed after one job.
ENV RUNNER_ALLOW_RUNASROOT=1
# GitHub-hosted parity (D20, docs/runners.md): actions/setup-* read the tool cache and the image from
# these. Same values as the bootstrap of the other providers (renderBootstrapCommand).
ENV ImageOS=ubuntu24 RUNNER_TOOL_CACHE=/opt/hostedtoolcache AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo
# The shared container bake (packages/runner, docs/prebaked-images.md)
# is the only install step for what the runner and the jobs need: the pinned runner with its
# dependencies, Node 22, Rust and build-essential, the /opt/ci-router/baked marker. The extra tools
# below go in the same layer and the bake removes the apt lists at its end, so no layer keeps them.
# The same script bakes the VM images of the other providers. The pinned version and sha256 are in it.
# The image bakes Buildx and, in its own layer below, the Docker packages (SYL-811): a briq booted for an ordinary job
# is rebound by GitHub to a `container:` job of the same run, so docker must be on it, not installed by the Docker
# job's prelude only (BAKED_DOCKER_START, docs/prebaked-images.md), which then skips its apt install.
# fscryptctl (briq named volumes, D28, docs/briq-volumes.md) is not packaged on Ubuntu 24.04: it is built here from
# its pinned release tarball with the bake's build-essential.
COPY --chmod=0755 bake.sh /tmp/bake.sh
RUN apt-get update -qq \
  && apt-get install -y -qq --no-install-recommends \
       e2fsprogs git gzip iptables openssh-client python3 sudo tar \
       >/dev/null \
  && /tmp/bake.sh \
  && rm -f /tmp/bake.sh \
  && gh_dist=gh_2.106.1_linux_amd64 \
  && curl -qfsSL --proto '=https' --proto-redir '=https' --max-time 120 \
       -o /tmp/gh.tar.gz "https://github.com/cli/cli/releases/download/v2.106.1/$gh_dist.tar.gz" \
  && echo "1bbab1a7006c882dcfb729ea48dd592958b0a681b38da26692018f941955266d  /tmp/gh.tar.gz" | sha256sum -c - \
  && tar -xOzf /tmp/gh.tar.gz "$gh_dist/bin/gh" > /usr/local/bin/gh \
  && chmod 0755 /usr/local/bin/gh \
  && rm -f /tmp/gh.tar.gz \
  && test "$(command -v gh)" = /usr/local/bin/gh \
  && gh --version | grep -q '^gh version 2\.106\.1 ' \
  && curl -fsSL -o /tmp/fscryptctl.tar.gz https://github.com/google/fscryptctl/archive/refs/tags/v1.3.0.tar.gz \
  && echo "d9e2497866da4d0d8eb2dc126a9c18261b6de5aeb73dbccd18d51a6a6fd89b7b  /tmp/fscryptctl.tar.gz" | sha256sum -c - \
  && tar xzf /tmp/fscryptctl.tar.gz -C /tmp \
  && make -C /tmp/fscryptctl-1.3.0 VERSION=v1.3.0 fscryptctl >/dev/null \
  && install -m 0755 /tmp/fscryptctl-1.3.0/fscryptctl /usr/local/bin/fscryptctl \
  && rm -rf /tmp/fscryptctl.tar.gz /tmp/fscryptctl-1.3.0 \
  && mkdir -p /opt/hostedtoolcache
# The packages the Docker prelude would apt-install on every Docker boot (BAKED_DOCKER_START): the daemon, Compose v2 and
# iptables (already above). Same packages, same distro; Buildx stays the bake's pinned plugin.
RUN apt-get update -qq \
  && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
       docker.io docker-compose-v2 iptables \
       >/dev/null \
  && rm -rf /var/lib/apt/lists/* \
  && dockerd --version \
  && docker compose version \
  && docker buildx version
COPY --chmod=0755 wrapper.sh /opt/actions-runner/wrapper.sh
COPY --chmod=0755 entrypoint.sh /opt/ci-router/entrypoint.sh
