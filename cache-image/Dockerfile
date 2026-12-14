# The briq cache image (CI_ROUTER_BRIQ_CACHE_IMAGE, D19, docs/architecture.md "Which providers").
# The pinned runner image (infra/Dockerfile.runner) plus exactly the cache pieces: the cache worker, its patch and
# firewall step, and the wrapper rendered with the cache pipeline. Layered on the runner digest, so the tools, the
# user and everything else are that image's by construction. Only a job that carries a cache token boots it; its
# token arrives as a boot secret that the briq adapter's command moves into the wrapper's root-only file.
# Built and pushed by infra/scripts/build-briq-cache-image.sh; public like the runner image, no secret in it.
ARG RUNNER_IMAGE
FROM ${RUNNER_IMAGE}
LABEL org.opencontainers.image.source="https://github.com/ci-router/runner"
LABEL com.ci-router.cache-capability="1"
COPY --chmod=0755 wrapper.sh /opt/actions-runner/wrapper.sh
COPY --chmod=0755 cache-files/ci-router-cache-worker cache-files/ci-router-cache-patch cache-files/ci-router-cache-firewall /opt/actions-runner/
COPY --chmod=0644 cache-files/.ci-router-cache-worker.mjs cache-files/.ci-router-cache-patch.mjs /opt/actions-runner/
RUN cd /opt/actions-runner \
  && sha256sum wrapper.sh .ci-router-cache-worker.mjs .ci-router-cache-patch.mjs ci-router-cache-firewall > /opt/ci-router/cache-capable
