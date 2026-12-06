# MLX-Minions SearXNG (D-033, user 19 Nov): the upstream image, pinned by digest, with our
# settings. An agreed exception to "images extend the pinned hardened base": the upstream
# build scanned clean (Docker Scout, the user; Trivy before each push, searxng/README.md).
# Upstream: docker.io/searxng/searxng:latest = 2026.11.18-b867c56a5, index digest below.
FROM docker.io/searxng/searxng@sha256:6012a064924a032969a2e7989d66971803f126a237a2fb6c62f10ae3d82093e1

# No secret is baked in: the app passes SEARXNG_SECRET, fresh on every start.
COPY settings.yml /etc/searxng/settings.yml
