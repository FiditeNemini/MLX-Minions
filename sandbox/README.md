# Sandbox toolchain image

Hardened toolchain image for the agent sandbox (ST-003). Published (D-026) as
`docker.io/fiditenemininet/mlx-minions-toolchain`; the app names it by digest and pulls that
digest on a Mac that lacks it (D-028). Provenance and changes: `NOTES.md` D-023.

Build (from the repo root):

    container builder start
    container build -t mlx-minions-toolchain:local -f sandbox/Toolchain.Dockerfile sandbox

Scan (Trivy needs the image exported as an OCI layout):

    container image save -o /tmp/toolchain.tar mlx-minions-toolchain:local
    mkdir /tmp/toolchain-oci && tar -xf /tmp/toolchain.tar -C /tmp/toolchain-oci
    trivy image --input /tmp/toolchain-oci --scanners vuln

Smoke test (no network, read-only, no capabilities, user 65532):

    container run --name mlx-minions-probe-toolchain --network none --read-only --tmpfs /tmp \
      --cap-drop ALL --user 65532:65532 -e HOME=/tmp --entrypoint /bin/sh \
      mlx-minions-toolchain:local -c 'python3 --version; node --version; npm --version; git --version'
    container rm -f mlx-minions-probe-toolchain

The app uses `defaultRepository@defaultImageDigest` (`AppleContainerConfiguration`): if that
digest is not on this Mac the container service pulls it, by digest only, and the pulled
image's digest is checked before use. After a rebuild: scan it, push it under a new date tag,
then put the new digest in `toolchain-image.txt` (`default:` and `digest:`) and
`defaultImageDigest` (a unit test keeps them the same). A local `name:tag` with
`imageDigest` set still works for development; a local tag is never pulled.

Known: `npm ls --global` fails with ENOENT (`/usr/local/lib`). npm's global prefix is
`/usr/local`, which has no `lib` folder in this image; npm itself lives in
`/usr/lib/node_modules`. Local `npm ls`, `npm pack` and running scripts work. Nothing can be
installed globally in the read-only, offline sandbox, so it is left as it is (NOTES D-024).

Result, 2026-11-22: rebuilt with `--no-cache` to take Alpine's OpenSSL 3.5.9-r1 (the 14 Nov
build had 3.5.9-r0, which the 22 Nov vulnerability DB flags: 6 medium, 4 low); Trivy 0.76.2
reports 0 vulnerabilities; pushed as `:2026-11-22` (digest in `toolchain-image.txt`).
Rebuild with `--no-cache` whenever a scan finds fixed Alpine packages: the packages stage
fetches the newest Alpine 3.24 packages at build time.
Versions: python 3.14.10, node 24.22.3, npm 12.2.2 (glob 14.0.2, minimatch 11.0.1 bundled),
git 2.54.1.

## Exit image (D-053)

`Scripts/build-exit-image.sh` builds `mlx-minions-exit:local` (Tor + wireproxy, see
`exit/`); the current build, scan and status are in `exit-image.txt`. Scan with Trivy before
pinning, like the toolchain image. Try it:
`container run -d --name mlx-minions-exit-test --read-only --tmpfs /tmp --cap-drop ALL --user 65532:65532 -e MINIONS_EXIT_MODE=tor mlx-minions-exit:local`,
then `curl --socks5-hostname <its IP>:9050 https://check.torproject.org/api/ip`.
