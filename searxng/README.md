# MLX-Minions SearXNG image

The search service `web_search` can use (D-031, D-033). Built on the upstream
`docker.io/searxng/searxng` image pinned by digest, with `settings.yml` (JSON API on, rate
limiter, image proxy and metrics off, no secret baked in: the app passes `SEARXNG_SECRET`
fresh on each start). An agreed exception to "images extend the pinned hardened base" (D-033).
To be published as `docker.io/fiditenemininet/mlx-minions-searxng` (name confirmed by the user,
19 Nov). **Pushed 19 Nov** with the scan gap below accepted by the user.

Build (from the repo root):

    container builder start
    container build -t mlx-minions-searxng:local -f searxng/SearXNG.Dockerfile searxng

Smoke test (port on loopback only; a fresh secret):

    container run -d --name mlx-minions-searxng-probe -p 127.0.0.1:18890:8080 \
      -e SEARXNG_SECRET="$(openssl rand -hex 32)" mlx-minions-searxng:local
    curl -s http://127.0.0.1:18890/healthz
    curl -s 'http://127.0.0.1:18890/search?q=rust&format=json' | head -c 300
    container delete --force mlx-minions-searxng-probe

Scan (as the toolchain image):

    container image save -o /tmp/searxng.tar mlx-minions-searxng:local
    mkdir /tmp/searxng-oci && tar -xf /tmp/searxng.tar -C /tmp/searxng-oci
    trivy image --input /tmp/searxng-oci --scanners vuln

Update: pull `searxng/searxng:latest`, put its index digest in the Dockerfile, build, smoke
test, scan, push under the upstream version as the tag, record the new digest below.

## Scan coverage (19 Nov 2026)

Upstream is **Void Linux with its package database removed** (`/etc/os-release` says Void;
no `/var/db/xbps`, no apk or dpkg database). Trivy 0.76.2 does not support Void and finds no
package list, so it reports **no OS** and scans only the Python packages in
`/usr/local/searxng/.venv` (37 `dist-info`): **0 findings there**. The system layer (busybox,
musl, the Python runtime, shared libraries) is **not scanned** by Trivy, and very likely not by
Docker Scout either (same missing package database). "0 vulnerabilities" therefore covers the
Python packages only.

## Record

- upstream: docker.io/searxng/searxng:latest = 2026.11.18-b867c56a5,
  index sha256:6012a064924a032969a2e7989d66971803f126a237a2fb6c62f10ae3d82093e1
- local: mlx-minions-searxng:local, sha256:1077e9cf6a70901fdf9bf15399ffaaf61a5fb7d5ea95b9fd6422aaa80e34ffd2, built 2026-11-19 with container build 1.7.1
- smoke test 19 Nov: healthy in ~1 s; JSON search "rust programming language official site"
  gave 45 results (engines brave, duckduckgo, google cse), rust-lang.org first; the published
  port listened on 127.0.0.1 only (lsof)
- scan: trivy 0.76.2, 2026-11-19, Python packages 0 vulnerabilities; OS layer not scanned
- published: docker.io/fiditenemininet/mlx-minions-searxng:2026.11.18-b867c56a5 (public,
  pushed 2026-11-19), same digest sha256:1077e9cf6a70901fdf9bf15399ffaaf61a5fb7d5ea95b9fd6422aaa80e34ffd2
  (checked by an anonymous request for the manifest)
- default for the app (`SearXNGConfiguration.defaultImage`, `--searxng managed`, 20 Nov):
  docker.io/fiditenemininet/mlx-minions-searxng@sha256:1077e9cf6a70901fdf9bf15399ffaaf61a5fb7d5ea95b9fd6422aaa80e34ffd2
