// SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
// SPDX-License-Identifier: AGPL-3.0-only

use scourge_proxy::net::interface_report;
use scourge_proxy::policy::{EgressError, EgressPolicy, DEFAULT_RESOLV_CONF};
use scourge_proxy::proxy::{validate_loopback_listener, ProxyConfig, ProxyServer};
use serde_json::json;
use std::io::Write;
use std::net::{IpAddr, SocketAddr};
use std::path::PathBuf;
use std::time::Duration;

struct Options {
    interfaces: Vec<String>,
    dns_servers: Vec<IpAddr>,
    resolv_conf: PathBuf,
    listen: SocketAddr,
    status_listen: SocketAddr,
    connect_timeout: Duration,
    idle_timeout: Duration,
    max_connections: usize,
    check_config: bool,
}

impl Default for Options {
    fn default() -> Self {
        Self {
            interfaces: Vec::new(),
            dns_servers: Vec::new(),
            resolv_conf: PathBuf::from(DEFAULT_RESOLV_CONF),
            listen: "127.0.0.1:18080".parse().unwrap(),
            status_listen: "127.0.0.1:18081".parse().unwrap(),
            connect_timeout: Duration::from_secs(10),
            idle_timeout: Duration::from_secs(300),
            max_connections: 16,
            check_config: false,
        }
    }
}

fn value(
    option: &str,
    args: &mut impl Iterator<Item = String>,
) -> Result<String, EgressError> {
    args.next().ok_or_else(|| {
        EgressError::new("egress_config_invalid", format!("{option} requires a value"))
    })
}

fn number<T: std::str::FromStr>(option: &str, raw: &str) -> Result<T, EgressError> {
    raw.parse::<T>().map_err(|_| {
        EgressError::new("egress_config_invalid", format!("{option} has an invalid number"))
    })
}

fn address(option: &str, raw: &str) -> Result<SocketAddr, EgressError> {
    raw.parse::<SocketAddr>().map_err(|_| {
        EgressError::new(
            "egress_config_invalid",
            format!("{option} requires an IP:port socket address"),
        )
    })
}

fn parse_args() -> Result<Option<Options>, EgressError> {
    let mut options = Options::default();
    let mut args = std::env::args().skip(1);
    while let Some(argument) = args.next() {
        match argument.as_str() {
            "-h" | "--help" => {
                print_help();
                return Ok(None);
            }
            "--interface" => options.interfaces.push(value(&argument, &mut args)?),
            "--dns-server" => {
                let raw = value(&argument, &mut args)?;
                options.dns_servers.push(raw.parse().map_err(|_| {
                    EgressError::new("egress_config_invalid", "--dns-server requires an IP address")
                })?);
            }
            "--resolv-conf" => {
                options.resolv_conf = PathBuf::from(value(&argument, &mut args)?)
            }
            "--listen" => {
                let raw = value(&argument, &mut args)?;
                options.listen = address(&argument, &raw)?;
            }
            "--status-listen" => {
                let raw = value(&argument, &mut args)?;
                options.status_listen = address(&argument, &raw)?;
            }
            "--connect-timeout-ms" => {
                let raw = value(&argument, &mut args)?;
                let milliseconds: u64 = number(&argument, &raw)?;
                if milliseconds == 0 {
                    return Err(EgressError::new(
                        "egress_config_invalid",
                        "--connect-timeout-ms must be greater than zero",
                    ));
                }
                options.connect_timeout = Duration::from_millis(milliseconds);
            }
            "--idle-timeout-secs" => {
                let raw = value(&argument, &mut args)?;
                let seconds: u64 = number(&argument, &raw)?;
                if seconds == 0 {
                    return Err(EgressError::new(
                        "egress_config_invalid",
                        "--idle-timeout-secs must be greater than zero",
                    ));
                }
                options.idle_timeout = Duration::from_secs(seconds);
            }
            "--max-connections" => {
                let raw = value(&argument, &mut args)?;
                options.max_connections = number(&argument, &raw)?;
                if options.max_connections == 0 {
                    return Err(EgressError::new(
                        "egress_config_invalid",
                        "--max-connections must be greater than zero",
                    ));
                }
            }
            "--check-config" => options.check_config = true,
            _ => {
                return Err(EgressError::new(
                    "egress_config_invalid",
                    format!("unknown argument {argument:?}"),
                ))
            }
        }
    }
    Ok(Some(options))
}

fn print_help() {
    println!(
        "scourge-proxy — fail-closed loopback HTTP CONNECT and SOCKS5 proxy

         --interface NAME       Approved interface; repeat or comma-separate for ordered failover
         --dns-server IP        DNS server used through the selected interface; repeatable
         --resolv-conf PATH     DNS configuration when no --dns-server is supplied
         --listen IP:PORT       Proxy listener (default 127.0.0.1:18080)
         --status-listen IP:PORT
         --connect-timeout-ms N Upstream connect/DNS timeout (default 10000)
         --idle-timeout-secs N  Idle tunnel timeout (default 300)
         --max-connections N    Concurrent client limit (default 16)
         --check-config         Print policy/interface status without opening listeners

         Interface names are limited to usb0, wlan0, wlan1 and bnep<number>.
         The default order is usb0,wlan0; interfaces with an active default route
         are preferred, then failed attempts fall back in configured order.
         No environment proxy is used."
    );
}

fn run() -> Result<i32, (EgressError, i32)> {
    let Some(options) = parse_args().map_err(|error| (error, 2))? else {
        return Ok(0);
    };
    validate_loopback_listener(options.listen).map_err(|error| (error, 2))?;
    validate_loopback_listener(options.status_listen).map_err(|error| (error, 2))?;
    let policy = EgressPolicy::new(
        &options.interfaces,
        options.dns_servers.clone(),
        options.resolv_conf.clone(),
    )
    .map_err(|error| (error, 2))?;

    if options.check_config {
        let interfaces: Vec<_> = policy
            .interfaces
            .iter()
            .map(|name| interface_report(name))
            .collect();
        let ready = interfaces.iter().any(|report| report.ready);
        let route_ready = interfaces
            .iter()
            .any(|report| report.ready && report.default_route);
        let document = json!({
            "schema": 1,
            "service": "scourge-proxy",
            "validation": "WIP",
            "ready": ready,
            "route_ready": route_ready,
            "configured_interfaces": policy.interfaces,
            "dns_servers": policy.dns_servers,
            "resolv_conf": policy.resolv_conf,
            "listen": options.listen.to_string(),
            "status_listen": options.status_listen.to_string(),
            "interfaces": interfaces,
        });
        println!(
            "{}",
            serde_json::to_string_pretty(&document).map_err(|error| {
                (EgressError::new("egress_config_invalid", error.to_string()), 2)
            })?
        );
        return Ok(if ready { 0 } else { 3 });
    }

    let config = ProxyConfig {
        policy,
        listen: options.listen,
        status_listen: options.status_listen,
        connect_timeout: options.connect_timeout,
        idle_timeout: options.idle_timeout,
        max_connections: options.max_connections,
    };
    let server = ProxyServer::bind(config).map_err(|error| (error, 1))?;
    let listening = json!({
        "event": "listening",
        "proxy_addr": server.proxy_addr().to_string(),
        "status_addr": server.status_addr().to_string(),
    });
    println!("{listening}");
    std::io::stdout().flush().ok();
    server.run().map_err(|error| (error, 1))?;
    Ok(0)
}

fn main() {
    match run() {
        Ok(code) => std::process::exit(code),
        Err((error, code)) => {
            eprintln!("{}", json!({ "error": error }));
            std::process::exit(code);
        }
    }
}
