# Phase 8 — egress exits (ST-005, D-050)

Behavioural spec: Minions' `docs/EGRESS_EXITS.md` (Tor for `.onion` only; clearnet Direct or VPN;
fail closed; onion content guard). This file records what MLX-Minions built and what waits for
the user.

## Built (slice A, 23 Nov): the VPN exit in the Swift egress proxy

- `EgressExit` (`direct` | `vpn(SocksEndpoint)`), app-wide: Settings ▸ Web ▸ Exit, CLI
  `--exit-socks <ip:port>` on `task run` / `task continue`.
- With a VPN exit the proxy (`EgressProxy`, `SocksExit.swift`):
  - resolves names through the exit: DNS over TCP to 8.8.8.8 (`SocksDNSResolver`), A and AAAA;
  - applies the unchanged `EgressPolicy` to every answer (public unicast, ports 80/443);
  - asks the exit to CONNECT to the checked IP literal (never a name), so rebinding can't swap
    the target;
  - has no direct path: a failed lookup is 403 `no_address`, a failed tunnel 502;
  - drops open connections when the exit changes; `checkExit()` resolves dns.google through it.
- SearXNG (managed or the user's) makes its own requests outside the proxy, so with a VPN exit
  search uses DuckDuckGo through the exit (`WebSettings.effectiveSearch`).
- SOCKS5 user/password (RFC 1929) is in the codec; no credential storage or UI yet.
- Tests: `Socks5Tests` (codec, framing), `SocksExitTests` (in-process SOCKS5 server playing DNS
  and the site: through-exit only, policy on exit answers, fail closed, health check),
  `WebExitSettingsTests`.
- Live: a web task through a local SOCKS5 relay sent only DNS-over-TCP CONNECTs to the relay;
  the relay's own outbound connections were blocked by the Mac's network filter, and the fetch
  was refused (no direct fallback). A full round trip through a real VPN client is on uat.md.

## Slice B (23 Nov): the combined exit image (D-053)

User decisions (23 Nov): one image with both clients; MLX-Minions manages it (the address field
becomes app-configured); Tor may go over the VPN or straight to Tor (a setting); measure the
difference.

- `sandbox/exit/Exit.Dockerfile`, `torrc`, `minions-exit` (supervisor), `entry/` (Minions'
  WireGuard entry program, copied with provenance); `Scripts/build-exit-image.sh` builds
  wireproxy at a pinned commit with Go 1.27.4 and Tor from Alpine on the hardened base.
- Modes (`MINIONS_EXIT_MODE`): `tor`, `vpn`, `vpn,tor` (Tor direct), `vpn+tor` (Tor over VPN:
  `Socks5Proxy 127.0.0.1:1080`). Tor never sees the WireGuard settings. If either client stops,
  the supervisor stops the container (checked live).
- Scan: 0 vulnerabilities after three fixes (`sandbox/exit-image.txt`).
- Live 23 Nov, `tor` mode on Apple Container (non-root, read-only root, /tmp tmpfs, no caps):
  bootstrap ~14 s; HTTPS via Tor 2.6–3.9 s vs 0.87 s direct; the Tor Project's onion site
  4.9 s first request, ~1.55 s after. The first few host connections to the container's port
  were refused instantly, then all worked (probably the Mac's network filter).

**Not yet:** `vpn`/`vpn+tor` need a WireGuard config to test (and to compare Tor over VPN with
Tor direct); the app side (Keychain-stored config, mode picker, container lifecycle that feeds
the proxy's exit addresses, health check); the onion content guard; pushing the image.

## Slice C (23 Nov): the app manages the exit (D-054)

- `ExitService` (MinionsContainer): start (replaces a running one) → wait until each client
  carries traffic → loopback endpoints; `check`, `stop`, launch-recovery `removeLeftovers`.
  Image `mlx-minions-exit:local` pinned by digest (`ExitConfiguration.defaultDigest`; a rebuild
  needs both updated), never pulled.
- `WireGuardConfig` (engine): import-time check, ≤ 16 KiB, summary without keys; host-only keys
  (PostUp…) listed as ignored. Keychain item `exit.wireguard`.
- `WebSettings.exitKind` (direct | managed | ownSocks), `managedMode`, `wireGuardSummary`;
  older settings decode as before. `EgressExit.closed` → `exit_down` refusals.
- App: `AppModel.applyExit` (serialised), `watchExit` (60 s), `ExitSettingsSection`.
- CLI: `minions-mlx check-exit --mode tor|vpn|vpnAndTor|torOverVPN [--wireguard f.conf]`.
- Live 23 Nov: `check-exit --mode tor` ready in 18.4 s, Tor probes 0.61–0.79 s, container gone
  after stop. `--env NAME` copies the CLI's value (checked with a throwaway variable).

## Slice C2 (23 Nov): PIA accounts (D-055)

- Image: `minions-pia-wg` added (Minions b0afa9d, MIT), digest `23e789da…`, Trivy 0.
- `VPNSource` (wireGuardFile | pia), `PIARegion.parseList`, `PIACredentialError.check`,
  `VPNCredentials` (engine); `ExitService.start(mode:vpn:)`, `piaRegions()`, fail-fast on a
  stopped container with the log's reason (MinionsContainer).
- Live: `check-exit --pia-regions` → 215 regions; the app's Load Regions filled the picker.
- Live with the user's PIA account (entered by the user in the app, region "Belarus", which
  ipinfo places in NL): the exit's public address differs from the direct one; HTTPS via the
  VPN 1.18–1.25 s vs 0.03–0.16 s direct.
- **Bug found and fixed:** `vpn+tor` (Tor over VPN) stopped at once: the supervisor `cp`-ed the
  0444 torrc (0400 under umask 077), so appending `Socks5Proxy` failed and `set -e` ended the
  container. Now `cat > /tmp/torrc`. Image `d2962c4d…`, Trivy 0. `ExitService` now writes the
  last 15 log lines to the Mac's log when the exit stops while starting.
- **Tor over VPN vs Tor direct** (23 Nov, app relaunched per mode; 5 onion GETs to the Tor
  Project's onion, 3 HTTPS GETs to example.com via Tor; one circuit each, so indicative only):

  | Mode | Tor usable after launch | Onion | HTTPS via Tor |
  |---|---|---|---|
  | `torOverVPN` | 21 s | 1.16–1.20 s | 1.08–1.15 s |
  | `vpnAndTor` (Tor direct) | 22–23 s | 1.05–1.44 s | 2.0–5.1 s |

  Bootstrap and onion latency are the same within noise; clearnet-via-Tor varies with the exit
  relay. Tor over VPN hides Tor use from the local network at no measurable onion cost.

## Slice D (23 Nov): onion sites (D-056)

- Engine: `Capability.webOnion`, `OnionAddress`, `OnionGuard` (request, response, dechunk,
  redirect, textOnly html/plain), `Socks5.connectRequest(OnionAddress)`; WebTools grant check,
  search filter, notice, audit `via`. Composer: **Onion** chip (needs Web and Tor ready).
- MinionsWeb: `OnionFetcher`, `WebKitFetcher.setOnionExit`; app passes the exit's Tor endpoint.
- Tests: OnionGuardTests 7, WebToolsTests onion case, TaskDraft onion chip, import mapping.
- Live: `check-exit --mode tor --onion-url <Tor Project onion>` → Tor ready 15.1 s, page in 6.3 s,
  4,679 characters of text, status 200.
- HTTPS onion (D-058, 23 Nov): `OnionTLSRelay`; live `check-exit --onion-url
  https://duckduckgogg42…onion/` → page in 6.5 s, 1,806 characters, status 200.
- Not yet: subdomains (`www.<v3>.onion`), delegation of the grant.

## Open questions for the user

1. ~~**Where the VPN client comes from.**~~ Decided 23 Nov: the combined image, managed by the app.
   Was: Options: (a) the user runs any SOCKS5-capable client
   (built now: just enter its address); (b) MLX-Minions runs wireproxy for an imported WireGuard
   config, as Minions did, in an Apple Container image we build, scan and push (needs approval to
   push); (c) both. PIA's region flow and Keychain storage of configs follow from (b).
2. ~~**Tor for `.onion`.**~~ Decided: Tor in the same image, over the VPN or direct (setting).
   Was: Minions ran Tor in a container and applied a content guard (v3 checksum
   names, plain HTTP GET/HEAD, text types only, 5 MiB, header stripping, `data:` URIs stripped
   before the model). Here: a Tor image we build, scan and push, or the user's own `tor`
   (`brew install tor`, SOCKS at 127.0.0.1:9050)? Onion stays refused until the guard is built.
3. ~~**Should the exit be per task**~~ Decided 23 Nov: app-wide, as Minions.
