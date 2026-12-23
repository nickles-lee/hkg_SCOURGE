# scourge-proxy

**Status: source-only WIP. Host unit tests and isolated-netns HTTPS/DNS tests pass; managed-package integration and car validation are pending.**

`scourge-proxy` is a loopback-only HTTP CONNECT and SOCKS5 proxy. It binds every upstream TCP and DNS socket to an explicitly approved interface with Linux `SO_BINDTODEVICE`. It defaults to `usb0` then `wlan0`, prefers an approved interface with an active default route at request time, and fails over within that allowlist. It never discovers an unapproved interface or falls back to the system default route.

## Build and test

From `packages/manager`, with the repo's pinned Rust toolchain:

```sh
cargo build -p scourge-proxy --locked --offline
cargo test -p scourge-proxy --locked --offline
SCOURGE_PROXY_BIN="$CARGO_TARGET_DIR/debug/scourge-proxy" \
  python3 tests/test_scourge_proxy.py -v
```

The Python test uses unprivileged user/network namespaces for real HTTPS/DNS requests, default route-active selection, ordered failover, and a modem-only negative control that must not be reachable through the proxy. It skips only the netns cases when the host cannot create those namespaces; CLI, missing-interface, and connection-limit tests still run.

## Use

```sh
scourge-proxy                          # default usb0,wlan0 fallback
scourge-proxy --interface usb0         # pin to one interface
scourge-proxy --interface wlan0
scourge-proxy --interface usb0,wlan1   # explicit ordered allowlist
```

Defaults are proxy `127.0.0.1:18080`, status `127.0.0.1:18081`, and the ordered pair `usb0,wlan0`. Interfaces with an active default route are preferred, then bound DNS/connect attempts fall back in configured order. Approved names are exactly `usb0`, `wlan0`, `wlan1`, and `bnep<number>`.

```sh
curl --proxy http://127.0.0.1:18080 --noproxy "" https://example.com/
curl --socks5-hostname 127.0.0.1:18080 https://example.com/
curl http://127.0.0.1:18081/status
```

Use `--dns-server IP` to pin DNS servers explicitly. Without it, nameservers are read from `--resolv-conf` (default `/etc/resolv.conf`) and every DNS socket is still bound to the selected interface. Loopback and otherwise ambiguous DNS servers are refused. Truncated DNS responses currently fail closed because TCP DNS fallback is not implemented.

The proxy requires root or `CAP_NET_RAW` for `SO_BINDTODEVICE`. It deliberately refuses non-loopback listeners and private, loopback, link-local, multicast, carrier-grade NAT, benchmarking, and otherwise restricted upstream destinations. It does not follow redirects; clients remain responsible for HTTPS scheme, host, and redirect policy.

## Boundary

This is not yet a transparent firewall. An application that ignores the proxy can still use ambient networking. Network app selection, managed service/package integration, SSH `ProxyCommand` support, manager/ABRP/Weather/Traffic adoption, direct-egress denial, and on-car modem-counter validation are separate follow-up gates.

See `docs/40-scourge-proxy.md` for the protocol and validation contract.
