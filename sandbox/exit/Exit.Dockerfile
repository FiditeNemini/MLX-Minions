# MLX-Minions exit image (D-053): Tor (Alpine package) and userspace WireGuard (wireproxy, built
# from a pinned commit by Scripts/build-exit-image.sh) on the hardened base, run by
# `minions-exit`. The base's OpenSSL is upgraded explicitly (apk add leaves installed packages
# as they are; 3.5.9-r1 fixes five CVEs, as in D-045). No TUN device or NET_ADMIN. Provenance: Minions' Tor.Dockerfile and
# Wireproxy.Dockerfile (2026-10-06), combined.
FROM fiditenemininet/alpine-hardened-base@sha256:7b06d747fcb428a0699679955e903b13322c92c79d94ce94c108634f13a714f1 AS base
FROM public.ecr.aws/docker/library/alpine:3.24@sha256:28bd5fe8b56d1bd048e5babf5b10710ebe0bae67db86916198a6eec434943f8b AS packages
COPY --from=base / /payload/
RUN apk add --no-cache --root /payload \
      --repository https://dl-cdn.alpinelinux.org/alpine/v3.24/main \
      --repository https://dl-cdn.alpinelinux.org/alpine/v3.24/community busybox-binsh tor \
 && apk add --no-cache --upgrade --root /payload \
      --repository https://dl-cdn.alpinelinux.org/alpine/v3.24/main libssl3 libcrypto3 \
 && rm -rf /payload/var/cache/apk /payload/etc/tor/torrc.sample /payload/var/lib/tor \
 && chroot /payload /usr/bin/tor --version
FROM base
COPY --from=packages /payload/ /
COPY --chmod=0444 torrc /etc/tor/torrc
COPY --chmod=0555 wireproxy minions-wireproxy-entry minions-pia-wg minions-exit /usr/local/bin/
COPY --chmod=0444 LICENSE-wireproxy LICENSE-pia-manual-connections /usr/share/licenses/mlx-minions-exit/
USER 65532:65532
ENTRYPOINT ["/usr/local/bin/minions-exit"]
