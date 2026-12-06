# Provenance: copied 2026-11-14 from the older Minions app,
#   ../Minions/infrastructure/Toolchain.Dockerfile
# Changes (see NOTES.md D-023): NPM_VERSION 12.2.0 -> 12.2.2; NPM_BUNDLE_PATCHES gains
# glob@14.0.2 and minimatch@11.0.1 (major bumps, installed with their own dependencies
# nested under the replaced package). Alpine and base digests unchanged.
# Published as docker.io/fiditenemininet/mlx-minions-toolchain (D-026); rebuilt 2026-11-22 with
# --no-cache for OpenSSL 3.5.9-r1 (no change to this file's recipe).
# Package extraction is a build stage only. Every final image extends the user's base.
FROM public.ecr.aws/docker/library/alpine:3.24@sha256:28bd5fe8b56d1bd048e5babf5b10710ebe0bae67db86916198a6eec434943f8b AS packages
RUN mkdir -p /payload/etc && cp -a /etc/apk /payload/etc/apk && apk add --no-cache --initdb --root /payload --repository https://dl-cdn.alpinelinux.org/alpine/v3.24/main --repository https://dl-cdn.alpinelinux.org/alpine/v3.24/community python3 nodejs npm git ca-certificates libstdc++
# Alpine's npm lags upstream and bundles vulnerable dependencies (tar,
# brace-expansion, pacote, sigstore). Replace it with a pinned npm release
# (registry sha512 integrity-checked) inside the extraction stage only.
ARG NPM_VERSION=12.2.2
RUN apk add --no-cache nodejs npm && npm install --global --prefix /payload/usr --no-audit --no-fund --no-update-notifier "npm@${NPM_VERSION}" && /payload/usr/bin/npm --version
# Even the latest npm bundles a few dependencies with published fixes. Replace
# them with the fixed, semver-compatible releases (npm pack verifies each
# tarball against the registry's sha512 integrity) inside this stage only.
ARG NPM_BUNDLE_PATCHES="brace-expansion@5.0.12 undici@6.29.1 ip-address@10.7.4 postcss-selector-parser@7.1.6"
# Major bumps (npm 12.2.2 still bundles glob 13 / minimatch 10). Each is installed with its
# own dependency tree, which is nested under the replaced package so it resolves first.
ARG NPM_BUNDLE_MAJOR_PATCHES="glob@14.0.2 minimatch@11.0.1"
RUN set -eu; cd /tmp; for spec in $NPM_BUNDLE_PATCHES; do \
      name="${spec%@*}"; dir="/payload/usr/lib/node_modules/npm/node_modules/$name"; \
      test -d "$dir"; tgz=$(npm pack --silent "$spec"); \
      rm -rf "$dir"; mkdir -p "$dir"; tar -xzf "$tgz" -C "$dir" --strip-components=1; rm -f "$tgz"; \
    done; \
    mkdir -p /tmp/major && cd /tmp/major && npm install --prefix /tmp/major --no-audit --no-fund --no-update-notifier --ignore-scripts $NPM_BUNDLE_MAJOR_PATCHES; \
    for spec in $NPM_BUNDLE_MAJOR_PATCHES; do \
      name="${spec%@*}"; dir="/payload/usr/lib/node_modules/npm/node_modules/$name"; \
      test -d "$dir"; rm -rf "$dir"; cp -a "/tmp/major/node_modules/$name" "$dir"; mkdir -p "$dir/node_modules"; \
      for d in /tmp/major/node_modules/* /tmp/major/node_modules/@*/*; do \
        n="${d#/tmp/major/node_modules/}"; [ "$n" = "$name" ] && continue; [ -f "$d/package.json" ] || continue; \
        mkdir -p "$dir/node_modules/$(dirname "$n")"; cp -a "$d" "$dir/node_modules/$n"; \
      done; \
    done; cd /tmp; rm -rf /tmp/major; /payload/usr/bin/npm --version
FROM fiditenemininet/alpine-hardened-base@sha256:7b06d747fcb428a0699679955e903b13322c92c79d94ce94c108634f13a714f1
COPY --from=packages /payload/usr/ /usr/
COPY --from=packages /payload/lib/ /lib/
COPY --from=packages /payload/etc/ssl/ /etc/ssl/
USER 65532:65532
