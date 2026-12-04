FROM ghcr.io/ci-router/runner@sha256:bb6f3629961f68a834c52cb1c25faac72da87d2e016b0dd60740d844fdb61809 AS old-gh
RUN set -eu; \
    d=$(mktemp -d); \
    curl -fsSL --max-time 60 -o "$d/gh.tar.gz" https://github.com/cli/cli/releases/download/v2.105.0/gh_2.105.0_linux_amd64.tar.gz; \
    echo "79e7ab5db738c48777b696e374f8b428f0647debfb424f44d2f426370407fe2f  $d/gh.tar.gz" | sha256sum -c -; \
    tar -xOzf "$d/gh.tar.gz" gh_2.105.0_linux_amd64/bin/gh > "$d/gh"; \
    install -m 0755 "$d/gh" /usr/local/bin/gh; \
    rm -rf "$d"; \
    gh --version

FROM old-gh AS old-cli
RUN set -eu; \
    apt-get update -qq; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends git-lfs zstd groff-base less; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*; \
    d=$(mktemp -d); \
    curl -fsSL --max-time 60 -o "$d/yq.tar.gz" https://github.com/mikefarah/yq/releases/download/v4.54.3/yq_linux_amd64.tar.gz; \
    echo "09a25baa0e136b8633949e03117fc82cb9e50d10910f988ef17a1305539ebce4  $d/yq.tar.gz" | sha256sum -c -; \
    tar -xOzf "$d/yq.tar.gz" ./yq_linux_amd64 > "$d/yq"; \
    install -m 0755 "$d/yq" /usr/local/bin/yq; \
    curl -fsSL --max-time 120 -o "$d/awscliv2.zip" https://awscli.amazonaws.com/awscli-exe-linux-x86_64-2.43.2.zip; \
    echo "2202f3325020120d15bb607616addab35844abc415ed948a325aa8d6b634b705  $d/awscliv2.zip" | sha256sum -c -; \
    unzip -q "$d/awscliv2.zip" -d "$d"; \
    "$d/aws/install" --install-dir /usr/local/aws-cli --bin-dir /usr/local/bin; \
    rm -rf "$d"; \
    aws --version

FROM old-cli AS old-full
RUN set -eu; \
    apt-get update -qq; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      libasound2t64 libatk-bridge2.0-0t64 libatk1.0-0t64 libatspi2.0-0t64 libcairo2 libcups2t64 \
      libdbus-1-3 libdrm2 libgbm1 libglib2.0-0t64 libnspr4 libnss3 libpango-1.0-0 libx11-6 \
      libxcb1 libxcomposite1 libxdamage1 libxext6 libxfixes3 libxkbcommon0 libxrandr2 \
      xvfb fonts-noto-color-emoji fonts-unifont libfontconfig1 libfreetype6 xfonts-cyrillic xfonts-scalable \
      fonts-liberation fonts-ipafont-gothic fonts-wqy-zenhei fonts-tlwg-loma-otf fonts-freefont-ttf; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/*

FROM ghcr.io/ci-router/runner@sha256:a570e44c390ec5f8496ca2ca94c07ba114e37b3c753a2d1667d904ee2bb24bb3 AS failed
FROM scratch AS failed-flat
COPY --from=failed / /
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    RUNNER_ALLOW_RUNASROOT=1 ImageOS=ubuntu24 RUNNER_TOOL_CACHE=/opt/hostedtoolcache AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache
CMD ["/bin/bash"]

FROM old-full AS trimmed
RUN set -eu; \
    rm -rf /var/lib/apt/lists/* /var/cache/apt/archives/*.deb /usr/share/man/* /usr/share/info/*; \
    find /usr/share/doc -type f ! -iname '*copyright*' ! -iname '*license*' ! -iname '*copying*' -delete; \
    find /usr/share/locale -mindepth 1 -maxdepth 1 -type d ! -name 'en*' ! -name C ! -name C.UTF-8 -exec rm -rf -- {} +

FROM scratch AS full-lean
COPY --from=trimmed / /
ENV PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
    RUNNER_ALLOW_RUNASROOT=1 ImageOS=ubuntu24 RUNNER_TOOL_CACHE=/opt/hostedtoolcache AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache
CMD ["/bin/bash"]
