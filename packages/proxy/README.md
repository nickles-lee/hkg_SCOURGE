# SCOURGE Egress Proxy package (`proxy`) — schema 2

**Status: WIP — host unit tests, isolated-netns tests, package-contract tests, and disposable manager plan/apply checks pass; vendor-kernel and car validation remain pending.**

Package id `proxy` (lineage `scourge.proxy`, version `0.1.0`) installs the static
`scourge-proxy` binary and its systemd unit:

- binary: `/app/share/scourge/packages/proxy/bin/scourge-proxy`
- unit: `/etc/systemd/system/scourge-proxy.service`
- listeners: `127.0.0.1:18080` (HTTP CONNECT / SOCKS5) and `127.0.0.1:18081` (`GET /status`)
- capability: `scourge.proxy@1`
- default policy: ordered `usb0,wlan0`, preferring an approved interface with an active default route
- requires root or `CAP_NET_RAW` for `SO_BINDTODEVICE`

The package installs no owner data and does not modify vendor files. The unit
starts the proxy with the default interface policy; explicit `--interface` flags
can be added in a local unit override if an owner needs a different approved
interface or order.

## Clients

Other packages should declare a dependency on `scourge.proxy@1` and use the
loopback proxy explicitly:

```sh
curl --proxy http://127.0.0.1:18080 --noproxy "" https://example.com/
curl --socks5-hostname 127.0.0.1:18080 https://example.com/
curl http://127.0.0.1:18081/status
```

The proxy refuses loopback/private destinations and fails closed when the
approved interface is unavailable. It is not yet a transparent firewall; an
unmodified application that ignores the proxy can still use ambient networking.

## Build, test, bundle

```sh
make -C packages/proxy manifest       # build binary and regenerate manifest.json
make -C packages/proxy test           # verify manifest + package contract
sh packages/proxy/scripts/build_bundle.sh
```

The build uses the pinned toolchain and vendored manager crates under
`third_party/rust/` (builder-only). The bundle is written to
`packages/proxy/out/bundle/proxy/`.

See `docs/38-scourge-proxy.md` for the protocol, policy, and validation contract.
