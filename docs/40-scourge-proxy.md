# 40 — scourge-proxy egress transport

TARGET: Ioniq 5 Gen5W_L (Linux), firmware 260128 (EU).

**Status: packaged WIP. The `proxy` schema-2 runtime package, service unit, netpolicy loopback inventory entries, and `scourge.proxy@1` capability are present; `abrp` 0.2.0 requires that capability and routes its API posts through the proxy. Twenty-six proxy Rust unit tests, five proxy Python integration tests, and ABRP's proxy forward/fail-closed host tests pass. No Network app integration, direct-egress firewall, or car validation is claimed.**

## 1. Purpose

`scourge-proxy` gives applications one standard way to reach TCP internet services without implementing Linux interface binding in each language. It listens only on loopback and accepts:

- HTTP CONNECT, including the CONNECT form used by HTTPS clients;
- SOCKS5 CONNECT with IPv4, IPv6, or a domain name. Domain names are resolved by the proxy, not by the client.

The proxy listener defaults to `127.0.0.1:18080`. `GET /status` defaults to `127.0.0.1:18081`. Non-loopback listeners are configuration errors.

This is a transport boundary, not a transparent firewall. A client that ignores the proxy can still use ambient networking; direct-egress denial is a separate, unimplemented gate.

## 2. Interface and DNS policy

The default configured order is `usb0`, then `wlan0`. The exact allowlist is `usb0`, `wlan0`, `wlan1`, and `bnep<number>`. Cellular, loopback, unknown, malformed, duplicate, and case-variant names are rejected. The route table is consulted only to prefer an approved interface that has an active default route; it never widens the allowlist.

Repeat `--interface` or use a comma-separated list for explicit ordered failover:

```sh
scourge-proxy --interface wlan0
scourge-proxy --interface usb0,wlan0
```

At request time, ready configured interfaces with an active default route from `/proc/net/route` or `/proc/net/ipv6_route` are attempted first while preserving their configured order; if none has a default route, the remaining ready interfaces are still attempted in configured order. Failover happens only while establishing DNS and the upstream TCP connection. Once a tunnel is established, the proxy never moves it to another interface. Readiness requires an administratively up interface, a usable non-loopback unicast address, and a successful throwaway `SO_BINDTODEVICE` probe. Carrier/`lower_up` state and default-route presence are reported as separate fields, not as proof of internet reachability; the authoritative enforcement and reachability check is the bound DNS/TCP attempt on each new socket.

Use `--dns-server IP` one or more times to pin DNS servers. Otherwise the proxy reads `--resolv-conf` (default `/etc/resolv.conf`) when resolution is needed. In both cases, DNS UDP sockets are bound to the same selected interface as the subsequent TCP connection. Loopback, unspecified, multicast, link-local, and otherwise ambiguous DNS servers are refused. A truncated DNS response fails closed; TCP DNS fallback is not implemented in this WIP.

Root or `CAP_NET_RAW` is required for `SO_BINDTODEVICE`. A missing/down interface, bind failure, DNS failure, or connect failure produces a structured error and never triggers default-route fallback.

## 3. Client configuration

HTTPS through HTTP CONNECT:

```sh
curl --proxy http://127.0.0.1:18080 --noproxy "" https://example.com/
```

HTTPS with proxy-side DNS through SOCKS5:

```sh
curl --socks5-hostname 127.0.0.1:18080 https://example.com/
```

Status:

```sh
curl http://127.0.0.1:18081/status
scourge-proxy --check-config --interface usb0
```

Clients must use the loopback proxy explicitly and must not inherit arbitrary `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, or `NO_PROXY` settings. Local paths, caches, media, and offline modes should bypass the proxy entirely.

The proxy does not follow redirects and does not terminate TLS. Clients remain responsible for certificate verification and for refusing unapproved HTTPS scheme, host, port, userinfo, and redirect changes. Private, loopback, link-local, multicast, and otherwise restricted upstream destinations are refused by the proxy.

SSH needs a `ProxyCommand` helper that speaks CONNECT or SOCKS5; that helper and manager SSH adoption are not shipped in this slice. UDP application traffic is not proxied.

## 4. Status and errors

`/status` reports configured interface readiness, the selected and last successful interfaces, listener addresses, connection counts, and the last structured error. Per-interface `up`, `lower_up`, `bind_capable`, `default_route`, and `ready` are distinct: `ready` covers administrative state, address usability, and the bind probe; `default_route` reports a live default route for that interface; `lower_up` is informational. Top-level `route_ready` indicates a ready interface has a default route, and `selected_interface` prefers the last successful interface, then a ready route-active interface, then the first ready interface. None of these fields guarantees that a remote service is reachable. Error codes include:

- `egress_interface_invalid`, `egress_interface_not_allowed`, and `egress_interface_ambiguous`;
- `egress_unavailable` and `egress_bind_failed`;
- `egress_dns_invalid` and `egress_dns_failed`;
- `egress_connect_failed` and `egress_destination_refused`;
- `egress_proxy_protocol` and `egress_listener_invalid`.

`--check-config` exits 0 when at least one configured interface is ready, 3 when none is ready, and 2 for invalid configuration. HTTP CONNECT failures return JSON with 403 for a refused destination, 400 for a malformed request, and 503 for unavailable egress.

## 5. Verification

From `packages/manager` with the pinned toolchain:

```sh
cargo test -p scourge-proxy --locked --offline
cargo build -p scourge-proxy --locked --offline
SCOURGE_PROXY_BIN="$CARGO_TARGET_DIR/debug/scourge-proxy" \
  python3 tests/test_scourge_proxy.py -v
```

Covered offline and in isolated user/network namespaces:

- exact interface allowlist, default `usb0,wlan0` order, route-table preference for configured interfaces, invalid/duplicate names, listener validation, and rejection of noncanonical public policy fields;
- IPv4 and IPv6 route-table parsing for active default routes, plus isolated-netns status selection when only `wlan0` has a default route;
- DNS wire encoding, compressed and AAAA answers, transaction mismatch, truncation, pointer bounds/cycles, question mismatch, and `resolv.conf` validation;
- HTTP authority and SOCKS5 domain/IPv4/IPv6 parsing, authentication/command refusal, and destination refusal including loopback, private, link-local, multicast, carrier-grade NAT, benchmarking, and other restricted ranges;
- missing-interface `/status`, `--check-config` exit codes, connection-limit rejection, and handshake deadline behavior;
- readiness reporting that separates administrative/carrier state, address usability, and a live `SO_BINDTODEVICE` probe;
- real curl HTTPS requests through both CONNECT and SOCKS5 on virtual `usb0` and `wlan0`, with a ready decoy interface first to exercise runtime ordered failover;
- remote DNS and HTTPS source addresses on the approved interface;
- a modem-only HTTPS control that succeeds directly over `rmnet_usb0` but is refused through the proxy, with unchanged `rmnet_usb0` packet/byte counters while the modem holds the default route;
- filtered private destination 403, interface-down 503, and not-ready status after link loss.

The netns test uses generated throwaway certificates and virtual addresses. It is not evidence about the vendor kernel, physical USB/WLAN hardware, or the car's modem. The crate also builds for `x86_64-unknown-linux-musl` as a static executable with the pinned builder toolchain.

## 6. Package and adoption

- `packages/proxy` installs `/app/share/scourge/packages/proxy/bin/scourge-proxy`,
  enables `scourge-proxy.service`, listens only on `127.0.0.1:18080` and
  `127.0.0.1:18081`, and provides `scourge.proxy@1`.
- Both ports are registered as loopback-only in `docs/28` and the manager's
  `netpolicy::INVENTORY`.
- `packages/abrp` 0.2.0 declares `scourge.proxy@1` and orders its service
  after/wants `scourge-proxy.service`; all ABRP API POSTs use loopback
  CONNECT, and a closed/missing proxy fails the POST without direct fallback.
- Build/bundle with `make -C packages/proxy manifest`,
  `make -C packages/proxy test`, and
  `sh packages/proxy/scripts/build_bundle.sh`. A disposable manager fixture
  installed synthetic `power-telemetry`, then the real `proxy` bundle, then
  the real `abrp` bundle; removing `proxy` was refused because installed
  `abrp` requires `scourge.proxy@1`.

## 7. Remaining gates

1. Choose and validate direct-egress denial on the vendor kernel; do not represent proxy configuration alone as enforcement for arbitrary apps.
2. Add Network app selection and a root-owned configuration handoff.
3. Add SSH/ProxyCommand and adopt manager fetch, Weather, and Traffic without weakening their existing origin, redirect, TLS, offline, and digest checks.
4. Run privileged vendor-kernel/VM tests and the owner-approved parked-car procedure, including physical interface evidence and unchanged modem counters after Pi/approved-path loss.
