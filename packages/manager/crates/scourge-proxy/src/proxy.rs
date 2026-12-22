// SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
// SPDX-License-Identifier: AGPL-3.0-only
//! Loopback HTTP CONNECT and SOCKS5 proxy with fail-closed upstream transport.

use crate::net::{
    connect_tcp, ensure_ready, interface_report, resolve, route_preference_order, InterfaceReport,
};
use crate::policy::{EgressError, EgressPolicy};
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

const MAX_HANDSHAKE_BYTES: usize = 16 * 1024;
const MAX_STATUS_REQUEST_BYTES: usize = 4 * 1024;

#[derive(Debug, Clone)]
pub struct ProxyConfig {
    pub policy: EgressPolicy,
    pub listen: SocketAddr,
    pub status_listen: SocketAddr,
    pub connect_timeout: Duration,
    pub idle_timeout: Duration,
    pub max_connections: usize,
}

struct ProxyState {
    config: ProxyConfig,
    proxy_addr: SocketAddr,
    status_addr: SocketAddr,
    active: AtomicUsize,
    total: AtomicU64,
    rejected: AtomicU64,
    last_error: Mutex<Option<EgressError>>,
    last_interface: Mutex<Option<String>>,
}

impl ProxyState {
    fn record_error(&self, error: &EgressError) {
        if let Ok(mut slot) = self.last_error.lock() {
            *slot = Some(error.clone());
        }
    }

    fn record_success(&self, interface: &str) {
        if let Ok(mut slot) = self.last_interface.lock() {
            *slot = Some(interface.to_string());
        }
    }

    fn status(&self) -> Value {
        let interfaces: Vec<InterfaceReport> = self
            .config
            .policy
            .interfaces
            .iter()
            .map(|name| interface_report(name))
            .collect();
        let first_ready = interfaces
            .iter()
            .find(|report| report.ready)
            .map(|report| report.name.clone());
        let route_preferred = interfaces
            .iter()
            .find(|report| report.ready && report.default_route)
            .map(|report| report.name.clone());
        let route_ready = route_preferred.is_some();
        let ready = first_ready.is_some();
        let last_error = self.last_error.lock().ok().and_then(|value| value.clone());
        let last_interface = self
            .last_interface
            .lock()
            .ok()
            .and_then(|value| value.clone());
        let selected = interfaces
            .iter()
            .find(|report| report.ready && last_interface.as_ref() == Some(&report.name))
            .map(|report| report.name.clone())
            .or_else(|| route_preferred.clone())
            .or_else(|| first_ready.clone());
        json!({
            "schema": 1,
            "service": "scourge-proxy",
            "validation": "WIP",
            "ready": ready,
            "route_ready": route_ready,
            "selected_interface": selected,
            "first_ready_interface": first_ready,
            "route_preferred_interface": route_preferred,
            "last_successful_interface": last_interface,
            "interfaces": interfaces,
            "proxy_listen": self.proxy_addr.to_string(),
            "status_listen": self.status_addr.to_string(),
            "connections": {
                "active": self.active.load(Ordering::Relaxed),
                "total": self.total.load(Ordering::Relaxed),
                "rejected": self.rejected.load(Ordering::Relaxed),
                "max": self.config.max_connections,
            },
            "last_error": last_error,
        })
    }
}

pub struct ProxyServer {
    listener: TcpListener,
    status_listener: TcpListener,
    state: Arc<ProxyState>,
}

impl ProxyServer {
    pub fn bind(config: ProxyConfig) -> Result<Self, EgressError> {
        config.policy.validate()?;
        if config.connect_timeout.is_zero() || config.idle_timeout.is_zero() {
            return Err(EgressError::new(
                "egress_config_invalid",
                "connect and idle timeouts must be greater than zero",
            ));
        }
        validate_loopback_listener(config.listen)?;
        validate_loopback_listener(config.status_listen)?;
        if config.max_connections == 0 {
            return Err(EgressError::new(
                "egress_listener_invalid",
                "max_connections must be greater than zero",
            ));
        }
        let listener = TcpListener::bind(config.listen).map_err(|error| {
            EgressError::new(
                "egress_listener_failed",
                format!("cannot bind proxy listener {}: {error}", config.listen),
            )
        })?;
        let status_listener = TcpListener::bind(config.status_listen).map_err(|error| {
            EgressError::new(
                "egress_listener_failed",
                format!("cannot bind status listener {}: {error}", config.status_listen),
            )
        })?;
        let proxy_addr = listener.local_addr().map_err(|error| {
            EgressError::new("egress_listener_failed", format!("cannot read proxy address: {error}"))
        })?;
        let status_addr = status_listener.local_addr().map_err(|error| {
            EgressError::new("egress_listener_failed", format!("cannot read status address: {error}"))
        })?;
        Ok(Self {
            listener,
            status_listener,
            state: Arc::new(ProxyState {
                config,
                proxy_addr,
                status_addr,
                active: AtomicUsize::new(0),
                total: AtomicU64::new(0),
                rejected: AtomicU64::new(0),
                last_error: Mutex::new(None),
                last_interface: Mutex::new(None),
            }),
        })
    }

    pub fn proxy_addr(&self) -> SocketAddr {
        self.state.proxy_addr
    }

    pub fn status_addr(&self) -> SocketAddr {
        self.state.status_addr
    }

    pub fn status(&self) -> Value {
        self.state.status()
    }

    pub fn run(self) -> Result<(), EgressError> {
        let status_listener = self.status_listener.try_clone().map_err(|error| {
            EgressError::new("egress_listener_failed", format!("cannot clone status listener: {error}"))
        })?;
        let status_state = Arc::clone(&self.state);
        thread::Builder::new()
            .name("scourge-proxy-status".to_string())
            .spawn(move || {
                for stream in status_listener.incoming() {
                    match stream {
                        Ok(mut stream) => {
                            if let Err(error) = handle_status(&mut stream, &status_state) {
                                status_state.record_error(&error);
                            }
                        }
                        Err(error) => {
                            status_state.record_error(&EgressError::new(
                                "egress_listener_failed",
                                format!("status accept failed: {error}"),
                            ));
                        }
                    }
                }
            })
            .map_err(|error| {
                EgressError::new(
                    "egress_listener_failed",
                    format!("cannot start status thread: {error}"),
                )
            })?;

        for stream in self.listener.incoming() {
            match stream {
                Ok(mut stream) => {
                    let active = self.state.active.load(Ordering::Relaxed);
                    if active >= self.state.config.max_connections {
                        self.state.rejected.fetch_add(1, Ordering::Relaxed);
                        let error = EgressError::new(
                            "egress_unavailable",
                            "proxy connection limit reached",
                        );
                        let _ = write_http_error(&mut stream, 503, &error);
                        continue;
                    }
                    self.state.active.fetch_add(1, Ordering::Relaxed);
                    self.state.total.fetch_add(1, Ordering::Relaxed);
                    let state = Arc::clone(&self.state);
                    if let Err(error) = thread::Builder::new()
                        .name("scourge-proxy-client".to_string())
                        .spawn(move || {
                            let _guard = ConnectionGuard(Arc::clone(&state));
                            if let Err(error) = handle_client(stream, &state) {
                                state.record_error(&error);
                            }
                        })
                    {
                        self.state.active.fetch_sub(1, Ordering::Relaxed);
                        self.state.record_error(&EgressError::new(
                            "egress_unavailable",
                            format!("cannot start client thread: {error}"),
                        ));
                    }
                }
                Err(error) => {
                    return Err(EgressError::new(
                        "egress_listener_failed",
                        format!("proxy accept failed: {error}"),
                    ))
                }
            }
        }
        Ok(())
    }
}

struct ConnectionGuard(Arc<ProxyState>);

impl Drop for ConnectionGuard {
    fn drop(&mut self) {
        self.0.active.fetch_sub(1, Ordering::Relaxed);
    }
}

pub fn validate_loopback_listener(address: SocketAddr) -> Result<(), EgressError> {
    if address.ip().is_loopback() {
        Ok(())
    } else {
        Err(EgressError::new(
            "egress_listener_invalid",
            format!("listener {address} is not loopback"),
        ))
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Target {
    pub host: String,
    pub port: u16,
}

pub fn parse_authority(authority: &str) -> Result<Target, EgressError> {
    if authority.is_empty()
        || authority.len() > 1024
        || authority
            .chars()
            .any(|c| c.is_whitespace() || matches!(c, '@' | '/' | '#' | '?'))
    {
        return Err(EgressError::new(
            "egress_proxy_protocol",
            "invalid CONNECT authority",
        ));
    }
    let (host, port) = if let Some(rest) = authority.strip_prefix('[') {
        let (host, tail) = rest.split_once(']').ok_or_else(|| {
            EgressError::new("egress_proxy_protocol", "unterminated IPv6 authority")
        })?;
        let port = tail
            .strip_prefix(':')
            .ok_or_else(|| EgressError::new("egress_proxy_protocol", "CONNECT port is required"))?;
        (host.to_string(), port)
    } else {
        let (host, port) = authority.rsplit_once(':').ok_or_else(|| {
            EgressError::new("egress_proxy_protocol", "CONNECT port is required")
        })?;
        (host.to_string(), port)
    };
    if host.is_empty() {
        return Err(EgressError::new("egress_proxy_protocol", "CONNECT host is empty"));
    }
    let port = port.parse::<u16>().ok().filter(|port| *port != 0).ok_or_else(|| {
        EgressError::new("egress_proxy_protocol", "CONNECT port is invalid")
    })?;
    Ok(Target { host, port })
}

fn read_http_connect<R: Read>(reader: &mut R) -> Result<Target, EgressError> {
    let mut bytes = Vec::with_capacity(1024);
    loop {
        if bytes.len() >= MAX_HANDSHAKE_BYTES {
            return Err(EgressError::new(
                "egress_proxy_protocol",
                "CONNECT headers are too large",
            ));
        }
        let mut byte = [0u8; 1];
        let count = reader.read(&mut byte).map_err(|error| {
            EgressError::new("egress_proxy_protocol", format!("cannot read CONNECT: {error}"))
        })?;
        if count == 0 {
            return Err(EgressError::new(
                "egress_proxy_protocol",
                "CONNECT ended before headers completed",
            ));
        }
        bytes.push(byte[0]);
        if bytes.ends_with(b"\r\n\r\n") {
            break;
        }
    }
    let text = std::str::from_utf8(&bytes).map_err(|_| {
        EgressError::new("egress_proxy_protocol", "CONNECT headers are not UTF-8")
    })?;
    let first_line = text.split("\r\n").next().unwrap_or("");
    let fields: Vec<&str> = first_line.split_whitespace().collect();
    if fields.len() != 3 || !matches!(fields[2], "HTTP/1.1" | "HTTP/1.0") {
        return Err(EgressError::new(
            "egress_proxy_protocol",
            "malformed CONNECT request line",
        ));
    }
    if fields[0] != "CONNECT" {
        return Err(EgressError::new(
            "egress_proxy_protocol",
            "only CONNECT is supported",
        ));
    }
    parse_authority(fields[1])
}

fn remaining(deadline: Instant) -> std::io::Result<Duration> {
    let remaining = deadline.saturating_duration_since(Instant::now());
    if remaining.is_zero() {
        Err(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "handshake deadline exceeded",
        ))
    } else {
        Ok(remaining)
    }
}

struct DeadlineReader<'a> {
    stream: &'a mut TcpStream,
    deadline: Instant,
}

impl<'a> DeadlineReader<'a> {
    fn new(stream: &'a mut TcpStream, deadline: Instant) -> Self {
        Self { stream, deadline }
    }
}

fn timed_out(error: std::io::Error, deadline: Instant) -> std::io::Error {
    if matches!(error.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut)
        && Instant::now() >= deadline
    {
        std::io::Error::new(std::io::ErrorKind::TimedOut, "handshake deadline exceeded")
    } else {
        error
    }
}

impl Read for DeadlineReader<'_> {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        self.stream.set_read_timeout(Some(remaining(self.deadline)?))?;
        self.stream.read(buffer).map_err(|error| timed_out(error, self.deadline))
    }
}

impl Write for DeadlineReader<'_> {
    fn write(&mut self, buffer: &[u8]) -> std::io::Result<usize> {
        self.stream.set_write_timeout(Some(remaining(self.deadline)?))?;
        self.stream.write(buffer).map_err(|error| timed_out(error, self.deadline))
    }

    fn flush(&mut self) -> std::io::Result<()> {
        self.stream.flush()
    }
}

fn read_exact<const N: usize>(reader: &mut impl Read) -> Result<[u8; N], EgressError> {
    let mut bytes = [0u8; N];
    reader.read_exact(&mut bytes).map_err(|error| {
        EgressError::new("egress_proxy_protocol", format!("truncated SOCKS5 request: {error}"))
    })?;
    Ok(bytes)
}

fn read_socks_target<R: Read + Write>(stream: &mut R) -> Result<Target, EgressError> {
    let greeting = read_exact::<2>(stream)?;
    if greeting[0] != 5 || greeting[1] == 0 {
        return Err(EgressError::new(
            "egress_proxy_protocol",
            "invalid SOCKS5 greeting",
        ));
    }
    let mut methods = vec![0u8; greeting[1] as usize];
    stream.read_exact(&mut methods).map_err(|error| {
        EgressError::new("egress_proxy_protocol", format!("truncated SOCKS5 methods: {error}"))
    })?;
    if !methods.contains(&0) {
        stream.write_all(&[5, 0xff]).ok();
        return Err(EgressError::new(
            "egress_proxy_protocol",
            "SOCKS5 client requires authentication",
        ));
    }
    stream.write_all(&[5, 0]).map_err(|error| {
        EgressError::new("egress_proxy_protocol", format!("SOCKS5 greeting failed: {error}"))
    })?;
    let header = read_exact::<4>(stream)?;
    if header[0] != 5 || header[1] != 1 || header[2] != 0 {
        return Err(EgressError::new(
            "egress_proxy_protocol",
            "only SOCKS5 CONNECT is supported",
        ));
    }
    let host = match header[3] {
        1 => {
            let raw = read_exact::<4>(stream)?;
            IpAddr::V4(Ipv4Addr::from(raw)).to_string()
        }
        4 => {
            let raw = read_exact::<16>(stream)?;
            IpAddr::V6(Ipv6Addr::from(raw)).to_string()
        }
        3 => {
            let length = read_exact::<1>(stream)?[0] as usize;
            if length == 0 {
                return Err(EgressError::new(
                    "egress_proxy_protocol",
                    "SOCKS5 domain is empty",
                ));
            }
            let mut domain = vec![0u8; length];
            stream.read_exact(&mut domain).map_err(|error| {
                EgressError::new("egress_proxy_protocol", format!("truncated SOCKS5 domain: {error}"))
            })?;
            String::from_utf8(domain).map_err(|_| {
                EgressError::new("egress_proxy_protocol", "SOCKS5 domain is not UTF-8")
            })?
        }
        _ => {
            return Err(EgressError::new(
                "egress_proxy_protocol",
                "unsupported SOCKS5 address type",
            ))
        }
    };
    let port = u16::from_be_bytes(read_exact::<2>(stream)?);
    if port == 0 {
        return Err(EgressError::new("egress_proxy_protocol", "SOCKS5 port is zero"));
    }
    Ok(Target { host, port })
}

fn ipv4_in_network(ip: Ipv4Addr, network: [u8; 4], prefix: u32) -> bool {
    let mask = if prefix == 0 { 0 } else { u32::MAX << (32 - prefix) };
    (u32::from(ip) & mask) == (u32::from(Ipv4Addr::from(network)) & mask)
}

pub fn destination_allowed(ip: IpAddr) -> bool {
    if let Some(ip) = crate::policy::mapped_ipv4(ip) {
        return destination_allowed(IpAddr::V4(ip));
    }
    match ip {
        IpAddr::V4(ip) => {
            !ip.is_unspecified()
                && !ip.is_loopback()
                && !ip.is_private()
                && !ip.is_link_local()
                && !ip.is_multicast()
                && !ip.is_broadcast()
                && ip.octets()[0] < 240
                && !ipv4_in_network(ip, [0, 0, 0, 0], 8)
                && !ipv4_in_network(ip, [100, 64, 0, 0], 10)
                && !ipv4_in_network(ip, [192, 0, 0, 0], 24)
                && !ipv4_in_network(ip, [192, 88, 99, 0], 24)
                && !ipv4_in_network(ip, [198, 18, 0, 0], 15)
        }
        IpAddr::V6(ip) => {
            !ip.is_unspecified()
                && !ip.is_loopback()
                && !ip.is_multicast()
                && (ip.segments()[0] & 0xfe00) != 0xfc00
                && (ip.segments()[0] & 0xffc0) != 0xfe80
                && (ip.segments()[0] & 0xffc0) != 0xfec0
        }
    }
}

fn connect_target(state: &ProxyState, target: &Target) -> Result<(TcpStream, String), EgressError> {
    let mut last_error = None;
    for interface in route_preference_order(&state.config.policy.interfaces) {
        if let Err(error) = ensure_ready(&interface) {
            last_error = Some(error);
            continue;
        }
        let addresses = match resolve(
            &state.config.policy,
            &interface,
            &target.host,
            state.config.connect_timeout,
        ) {
            Ok(addresses) => addresses,
            Err(error) => {
                last_error = Some(error);
                continue;
            }
        };
        for ip in addresses {
            if !destination_allowed(ip) {
                return Err(EgressError::for_interface(
                    "egress_destination_refused",
                    &interface,
                    format!("upstream address {ip} is local, private or otherwise restricted"),
                ));
            }
            match connect_tcp(
                &interface,
                SocketAddr::new(ip, target.port),
                state.config.connect_timeout,
            ) {
                Ok(stream) => return Ok((stream, interface.clone())),
                Err(error) => last_error = Some(error),
            }
        }
    }
    Err(last_error.unwrap_or_else(|| {
        EgressError::new("egress_unavailable", "no approved interface could complete the request")
    }))
}

fn handle_client(stream: TcpStream, state: &Arc<ProxyState>) -> Result<(), EgressError> {
    let deadline = Instant::now() + Duration::from_secs(10);
    let timeout = remaining(deadline).map_err(|error| {
        EgressError::new("egress_proxy_protocol", format!("socket setup failed: {error}"))
    })?;
    stream
        .set_read_timeout(Some(timeout))
        .and_then(|_| stream.set_write_timeout(Some(timeout)))
        .map_err(|error| EgressError::new("egress_proxy_protocol", format!("socket setup failed: {error}")))?;
    let mut first = [0u8; 1];
    let count = stream.peek(&mut first).map_err(|error| {
        EgressError::new("egress_proxy_protocol", format!("cannot inspect client protocol: {error}"))
    })?;
    if count == 0 {
        return Err(EgressError::new("egress_proxy_protocol", "client closed before handshake"));
    }
    if first[0] == 5 {
        handle_socks(stream, state, deadline)
    } else {
        handle_http(stream, state, deadline)
    }
}

fn handle_http(
    mut stream: TcpStream,
    state: &Arc<ProxyState>,
    deadline: Instant,
) -> Result<(), EgressError> {
    let target = {
        let mut reader = DeadlineReader::new(&mut stream, deadline);
        read_http_connect(&mut reader)
    };
    let target = match target {
        Ok(target) => target,
        Err(error) => {
            let _ = write_http_error(&mut stream, 400, &error);
            return Err(error);
        }
    };
    let _ = stream.set_write_timeout(Some(state.config.idle_timeout));
    match connect_target(state, &target) {
        Ok((upstream, interface)) => {
            stream.write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n").map_err(|error| {
                EgressError::new("egress_proxy_protocol", format!("CONNECT response failed: {error}"))
            })?;
            state.record_success(&interface);
            tunnel(stream, upstream, state.config.idle_timeout);
            Ok(())
        }
        Err(error) => {
            let status = if error.code == "egress_destination_refused" { 403 } else { 503 };
            let _ = write_http_error(&mut stream, status, &error);
            Err(error)
        }
    }
}

fn handle_socks(
    mut stream: TcpStream,
    state: &Arc<ProxyState>,
    deadline: Instant,
) -> Result<(), EgressError> {
    let target = {
        let mut reader = DeadlineReader::new(&mut stream, deadline);
        read_socks_target(&mut reader)
    }?;
    let _ = stream.set_write_timeout(Some(state.config.idle_timeout));
    match connect_target(state, &target) {
        Ok((upstream, interface)) => {
            stream.write_all(&[5, 0, 0, 1, 0, 0, 0, 0, 0, 0]).map_err(|error| {
                EgressError::new("egress_proxy_protocol", format!("SOCKS5 response failed: {error}"))
            })?;
            state.record_success(&interface);
            tunnel(stream, upstream, state.config.idle_timeout);
            Ok(())
        }
        Err(error) => {
            let _ = stream.write_all(&[5, 1, 0, 1, 0, 0, 0, 0, 0, 0]);
            Err(error)
        }
    }
}

fn tunnel(client: TcpStream, upstream: TcpStream, idle_timeout: Duration) {
    let _ = client.set_read_timeout(Some(idle_timeout));
    let _ = client.set_write_timeout(Some(idle_timeout));
    let _ = upstream.set_read_timeout(Some(idle_timeout));
    let _ = upstream.set_write_timeout(Some(idle_timeout));
    let Ok(mut client_read) = client.try_clone() else { return };
    let Ok(mut upstream_write) = upstream.try_clone() else { return };
    let mut client_write = client;
    let mut upstream_read = upstream;
    let worker = thread::Builder::new()
        .name("scourge-proxy-upload".to_string())
        .spawn(move || {
            let _ = std::io::copy(&mut client_read, &mut upstream_write);
            let _ = upstream_write.shutdown(Shutdown::Write);
        });
    let _ = std::io::copy(&mut upstream_read, &mut client_write);
    let _ = client_write.shutdown(Shutdown::Write);
    if let Ok(worker) = worker {
        let _ = worker.join();
    }
}

fn write_http_error(stream: &mut TcpStream, status: u16, error: &EgressError) -> std::io::Result<()> {
    let body = serde_json::to_vec(&json!({ "error": error }))?;
    let reason = match status {
        400 => "Bad Request",
        403 => "Forbidden",
        _ => "Service Unavailable",
    };
    write!(
        stream,
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n",
        body.len()
    )?;
    stream.write_all(&body)
}

fn handle_status(stream: &mut TcpStream, state: &ProxyState) -> Result<(), EgressError> {
    let deadline = Instant::now() + Duration::from_secs(5);
    let mut reader = DeadlineReader::new(stream, deadline);
    let mut request = Vec::new();
    while !request.ends_with(b"\r\n\r\n") {
        if request.len() >= MAX_STATUS_REQUEST_BYTES {
            return Err(EgressError::new("egress_proxy_protocol", "status request is too large"));
        }
        let mut byte = [0u8; 1];
        if reader.read(&mut byte).map_err(|error| {
            EgressError::new("egress_proxy_protocol", format!("status read failed: {error}"))
        })? == 0
        {
            return Ok(());
        }
        request.push(byte[0]);
    }
    let text = std::str::from_utf8(&request).map_err(|_| {
        EgressError::new("egress_proxy_protocol", "status request is not UTF-8")
    })?;
    let first_line = text.split("\r\n").next().unwrap_or("");
    let fields: Vec<&str> = first_line.split_whitespace().collect();
    let (status, body) = if fields.len() == 3 && fields[0] == "GET" && fields[1] == "/status" {
        (200, serde_json::to_vec(&state.status()).unwrap_or_else(|_| b"{}".to_vec()))
    } else {
        (404, b"{\"error\":\"not found\"}".to_vec())
    };
    write!(
        reader,
        "HTTP/1.1 {status} {}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n",
        if status == 200 { "OK" } else { "Not Found" },
        body.len()
    )
    .and_then(|_| reader.write_all(&body))
    .map_err(|error| EgressError::new("egress_proxy_protocol", format!("status write failed: {error}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{self, Cursor, Read, Write};

    #[derive(Default)]
    struct MockDuplex {
        read: Cursor<Vec<u8>>,
        written: Vec<u8>,
    }

    impl MockDuplex {
        fn new(read: Vec<u8>) -> Self {
            Self { read: Cursor::new(read), written: Vec::new() }
        }
    }

    impl Read for MockDuplex {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            self.read.read(buffer)
        }
    }

    impl Write for MockDuplex {
        fn write(&mut self, buffer: &[u8]) -> io::Result<usize> {
            self.written.write(buffer)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[test]
    fn connect_authority_accepts_dns_ipv4_and_bracketed_ipv6() {
        assert_eq!(
            parse_authority("example.test:443").unwrap(),
            Target { host: "example.test".to_string(), port: 443 }
        );
        assert_eq!(parse_authority("192.0.2.1:22").unwrap().port, 22);
        assert_eq!(
            parse_authority("[2001:db8::1]:443").unwrap(),
            Target { host: "2001:db8::1".to_string(), port: 443 }
        );
    }

    #[test]
    fn connect_authority_rejects_credentials_downgrade_and_bad_ports() {
        for authority in [
            "user@example.test:443",
            "example.test",
            "example.test:0",
            "example.test:no",
            "example.test:443/path",
            "[2001:db8::1]443",
            "",
        ] {
            assert!(parse_authority(authority).is_err(), "accepted {authority}");
        }
    }

    #[test]
    fn http_parser_reads_only_connect() {
        let request = b"CONNECT example.test:443 HTTP/1.1\r\nHost: example.test\r\n\r\n";
        assert_eq!(
            read_http_connect(&mut Cursor::new(request)).unwrap(),
            Target { host: "example.test".to_string(), port: 443 }
        );
        assert!(read_http_connect(&mut Cursor::new(b"GET / HTTP/1.1\r\n\r\n")).is_err());
        assert!(read_http_connect(&mut Cursor::new(b"CONNECT example.test:443 HTTP/1.1\r\n")).is_err());
    }

    #[test]
    fn upstream_destination_filter_blocks_local_networks() {
        for ip in [
            "127.0.0.1",
            "169.254.1.1",
            "0.0.0.0",
            "224.0.0.1",
            "::1",
            "::ffff:127.0.0.1",
            "fc00::1",
            "fe80::1",
            "fec0::1",
        ] {
            assert!(!destination_allowed(ip.parse().unwrap()), "accepted {ip}");
        }
        // Synthetic restricted fixtures, constructed rather than recorded as LAN literals.
        for octets in [
            [10, 0, 0, 1], [172, 16, 0, 1], [192, 168, 1, 1],
            [0, 1, 2, 3], [100, 64, 0, 1], [192, 0, 0, 1],
            [192, 88, 99, 1], [198, 18, 0, 1],
        ] {
            let ip = IpAddr::V4(Ipv4Addr::from(octets));
            assert!(!destination_allowed(ip), "accepted {ip}");
        }
        let mapped_private = IpAddr::V6(Ipv6Addr::from([0, 0, 0, 0, 0, 0xffff, 0x0a00, 0x0001]));
        assert!(!destination_allowed(mapped_private));
        for ip in ["192.0.2.1", "198.51.100.2", "2001:db8::1", "8.8.8.8"] {
            assert!(destination_allowed(ip.parse().unwrap()), "rejected {ip}");
        }
    }

    #[test]
    fn socks_parser_accepts_domain_ipv4_and_ipv6_targets() {
        let mut domain = vec![5, 1, 0, 5, 1, 0, 3, 12];
        domain.extend_from_slice(b"example.test");
        domain.extend_from_slice(&443u16.to_be_bytes());
        let mut io = MockDuplex::new(domain);
        assert_eq!(
            read_socks_target(&mut io).unwrap(),
            Target { host: "example.test".to_string(), port: 443 }
        );
        assert_eq!(io.written, vec![5, 0]);

        let mut ipv4 = vec![5, 1, 0, 5, 1, 0, 1, 192, 0, 2, 1];
        ipv4.extend_from_slice(&443u16.to_be_bytes());
        let mut io = MockDuplex::new(ipv4);
        assert_eq!(
            read_socks_target(&mut io).unwrap(),
            Target { host: "192.0.2.1".to_string(), port: 443 }
        );

        let mut ipv6 = vec![5, 1, 0, 5, 1, 0, 4];
        ipv6.extend_from_slice(&"2001:db8::1".parse::<Ipv6Addr>().unwrap().octets());
        ipv6.extend_from_slice(&443u16.to_be_bytes());
        let mut io = MockDuplex::new(ipv6);
        assert_eq!(
            read_socks_target(&mut io).unwrap(),
            Target { host: "2001:db8::1".to_string(), port: 443 }
        );
    }

    #[test]
    fn socks_parser_refuses_authentication_and_non_connect_commands() {
        let mut io = MockDuplex::new(vec![5, 1, 2]);
        assert!(read_socks_target(&mut io).is_err());
        assert_eq!(io.written, vec![5, 255]);

        let mut io = MockDuplex::new(vec![5, 1, 0, 5, 2, 0, 1, 192, 0, 2, 1, 0, 80]);
        assert!(read_socks_target(&mut io).is_err());
        assert_eq!(io.written, vec![5, 0]);
    }

    #[test]
    fn deadline_reader_does_not_reset_its_budget_for_trickling_clients() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
        let address = listener.local_addr().unwrap();
        let mut writer = TcpStream::connect(address).unwrap();
        let (mut stream, _) = listener.accept().unwrap();
        let trickle = thread::spawn(move || {
            for _ in 0..4 {
                if writer.write_all(&[1]).is_err() {
                    break;
                }
                thread::sleep(Duration::from_millis(50));
            }
        });

        let started = Instant::now();
        let mut reader = DeadlineReader::new(
            &mut stream,
            started + Duration::from_millis(100),
        );
        let mut bytes = [0; 4];
        let error = reader.read_exact(&mut bytes).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::TimedOut);
        assert!(started.elapsed() < Duration::from_secs(1));
        trickle.join().unwrap();
    }

    #[test]
    fn non_loopback_listeners_are_refused() {
        assert!(validate_loopback_listener("127.0.0.1:18080".parse().unwrap()).is_ok());
        assert!(validate_loopback_listener("0.0.0.0:18080".parse().unwrap()).is_err());
        assert!(validate_loopback_listener("192.0.2.1:18080".parse().unwrap()).is_err());
    }
}
