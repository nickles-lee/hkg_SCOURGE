// SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
// SPDX-License-Identifier: AGPL-3.0-only
//! Linux interface inspection, bound sockets and bound DNS resolution.

use crate::policy::{validate_dns_server, validate_interface_name, EgressError, EgressPolicy};
use serde::Serialize;
use std::ffi::{CStr, CString};
use std::fs::File;
use std::io::Read;
use std::mem;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpStream, UdpSocket};
use std::os::fd::{FromRawFd, RawFd};
use std::path::Path;
use std::sync::atomic::{AtomicU16, Ordering};
use std::time::Duration;

#[derive(Debug, Clone, Serialize)]
pub struct InterfaceReport {
    pub name: String,
    pub exists: bool,
    pub up: bool,
    pub lower_up: bool,
    pub bind_capable: bool,
    pub default_route: bool,
    pub ready: bool,
    pub addresses: Vec<IpAddr>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<EgressError>,
}

struct IfAddrs(*mut libc::ifaddrs);

impl Drop for IfAddrs {
    fn drop(&mut self) {
        unsafe { libc::freeifaddrs(self.0) }
    }
}

struct Fd(RawFd);

impl Fd {
    fn into_raw(self) -> RawFd {
        let fd = self.0;
        mem::forget(self);
        fd
    }
}

impl Drop for Fd {
    fn drop(&mut self) {
        unsafe { libc::close(self.0) };
    }
}

fn readiness_from_parts(
    name: &str,
    up: bool,
    usable: bool,
    bind_error: Option<EgressError>,
) -> (bool, bool, Option<EgressError>) {
    let bind_capable = up && usable && bind_error.is_none();
    let ready = up && usable && bind_capable;
    let error = if ready {
        None
    } else if !up {
        Some(EgressError::for_interface(
            "egress_unavailable",
            name,
            "interface is administratively down",
        ))
    } else if !usable {
        Some(EgressError::for_interface(
            "egress_unavailable",
            name,
            "interface has no usable non-loopback unicast address",
        ))
    } else {
        bind_error
    };
    (bind_capable, ready, error)
}

pub fn interface_report(name: &str) -> InterfaceReport {
    match interface_addresses(name) {
        Ok((up, lower_up, addresses)) => {
            let usable = addresses.iter().any(|ip| usable_interface_address(*ip));
            let bind_error = if up && usable {
                probe_interface_bind(name, &addresses).err()
            } else {
                None
            };
            let (bind_capable, ready, error) =
                readiness_from_parts(name, up, usable, bind_error);
            InterfaceReport {
                name: name.to_string(),
                exists: true,
                up,
                lower_up,
                bind_capable,
                default_route: active_default_route(name),
                ready,
                addresses,
                error,
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => InterfaceReport {
            name: name.to_string(),
            exists: false,
            up: false,
            lower_up: false,
            bind_capable: false,
            default_route: false,
            ready: false,
            addresses: Vec::new(),
            error: Some(EgressError::for_interface(
                "egress_unavailable",
                name,
                "interface does not exist",
            )),
        },
        Err(error) => InterfaceReport {
            name: name.to_string(),
            exists: false,
            up: false,
            lower_up: false,
            bind_capable: false,
            default_route: false,
            ready: false,
            addresses: Vec::new(),
            error: Some(EgressError::for_interface(
                "egress_unavailable",
                name,
                format!("cannot inspect interface: {error}"),
            )),
        },
    }
}

pub fn ensure_ready(name: &str) -> Result<InterfaceReport, EgressError> {
    validate_interface_name(name)?;
    let report = interface_report(name);
    if report.ready {
        Ok(report)
    } else {
        Err(report.error.unwrap_or_else(|| {
            EgressError::for_interface("egress_unavailable", name, "interface is not ready")
        }))
    }
}

fn route_flag_up(flags: &str) -> bool {
    u32::from_str_radix(flags, 16)
        .map(|value| value & 1 != 0)
        .unwrap_or(false)
}

pub fn ipv4_default_route_for(interface: &str, table: &str) -> bool {
    table.lines().any(|line| {
        let fields: Vec<&str> = line.split_whitespace().collect();
        fields.len() >= 8
            && fields[0] == interface
            && fields[1] == "00000000"
            && fields[7] == "00000000"
            && route_flag_up(fields[3])
    })
}

pub fn ipv6_default_route_for(interface: &str, table: &str) -> bool {
    table.lines().any(|line| {
        let fields: Vec<&str> = line.split_whitespace().collect();
        fields.len() >= 10
            && fields[9] == interface
            && fields[0] == "00000000000000000000000000000000"
            && fields[1] == "00"
            && route_flag_up(fields[8])
    })
}

pub fn active_default_route(interface: &str) -> bool {
    let ipv4 = std::fs::read_to_string("/proc/net/route")
        .map(|table| ipv4_default_route_for(interface, &table))
        .unwrap_or(false);
    if ipv4 {
        return true;
    }
    std::fs::read_to_string("/proc/net/ipv6_route")
        .map(|table| ipv6_default_route_for(interface, &table))
        .unwrap_or(false)
}

fn route_preference_order_by<F>(interfaces: &[String], mut has_route: F) -> Vec<String>
where
    F: FnMut(&str) -> bool,
{
    let mut preferred = Vec::new();
    let mut remaining = Vec::new();
    for interface in interfaces {
        if has_route(interface) {
            preferred.push(interface.clone());
        } else {
            remaining.push(interface.clone());
        }
    }
    preferred.extend(remaining);
    preferred
}

pub fn route_preference_order(interfaces: &[String]) -> Vec<String> {
    route_preference_order_by(interfaces, active_default_route)
}

fn interface_addresses(name: &str) -> std::io::Result<(bool, bool, Vec<IpAddr>)> {
    let mut head: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut head) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let _guard = IfAddrs(head);
    let mut current = head;
    let mut found = false;
    let mut up = false;
    let mut lower_up = false;
    let mut addresses = Vec::new();
    while !current.is_null() {
        let item = unsafe { &*current };
        let item_name = unsafe { CStr::from_ptr(item.ifa_name) };
        if item_name.to_bytes() == name.as_bytes() {
            found = true;
            up |= (item.ifa_flags & libc::IFF_UP as u32) != 0;
            lower_up |= (item.ifa_flags & (libc::IFF_LOWER_UP | libc::IFF_RUNNING) as u32) != 0;
            if !item.ifa_addr.is_null() {
                let family = unsafe { (*item.ifa_addr).sa_family } as i32;
                if family == libc::AF_INET {
                    let address = unsafe { &*(item.ifa_addr as *const libc::sockaddr_in) };
                    addresses.push(IpAddr::V4(Ipv4Addr::from(u32::from_be(
                        address.sin_addr.s_addr,
                    ))));
                } else if family == libc::AF_INET6 {
                    let address = unsafe { &*(item.ifa_addr as *const libc::sockaddr_in6) };
                    addresses.push(IpAddr::V6(Ipv6Addr::from(address.sin6_addr.s6_addr)));
                }
            }
        }
        current = item.ifa_next;
    }
    if !found {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "interface not found",
        ));
    }
    Ok((up, lower_up, addresses))
}

fn probe_interface_bind(name: &str, addresses: &[IpAddr]) -> Result<(), EgressError> {
    let domain = match addresses.iter().find(|ip| usable_interface_address(**ip)) {
        Some(IpAddr::V4(_)) => libc::AF_INET,
        _ => libc::AF_INET6,
    };
    let raw_fd = unsafe { libc::socket(domain, libc::SOCK_DGRAM | libc::SOCK_CLOEXEC, 0) };
    if raw_fd < 0 {
        return Err(EgressError::for_interface(
            "egress_bind_failed",
            name,
            format!("cannot create bind-probe socket: {}", std::io::Error::last_os_error()),
        ));
    }
    let fd = Fd(raw_fd);
    bind_socket_to_interface(fd.0, name)
}

pub fn usable_interface_address(ip: IpAddr) -> bool {
    if let Some(ip) = crate::policy::mapped_ipv4(ip) {
        return usable_interface_address(IpAddr::V4(ip));
    }
    match ip {
        IpAddr::V4(ip) => {
            !ip.is_unspecified()
                && !ip.is_loopback()
                && !ip.is_link_local()
                && !ip.is_multicast()
                && !ip.is_broadcast()
        }
        IpAddr::V6(ip) => {
            !ip.is_unspecified()
                && !ip.is_loopback()
                && !ip.is_multicast()
                && (ip.segments()[0] & 0xffc0) != 0xfe80
        }
    }
}

pub fn bind_socket_to_interface(fd: RawFd, name: &str) -> Result<(), EgressError> {
    let cname = CString::new(name).map_err(|_| {
        EgressError::for_interface("egress_interface_invalid", name, "invalid interface name")
    })?;
    let result = unsafe {
        libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_BINDTODEVICE,
            cname.as_ptr() as *const libc::c_void,
            (name.len() + 1) as libc::socklen_t,
        )
    };
    if result == 0 {
        Ok(())
    } else {
        Err(EgressError::for_interface(
            "egress_bind_failed",
            name,
            format!("SO_BINDTODEVICE failed: {}", std::io::Error::last_os_error()),
        ))
    }
}

fn new_socket(address: &SocketAddr, kind: i32, code: &'static str) -> Result<Fd, EgressError> {
    let domain = match address {
        SocketAddr::V4(_) => libc::AF_INET,
        SocketAddr::V6(_) => libc::AF_INET6,
    };
    let fd = unsafe { libc::socket(domain, kind | libc::SOCK_CLOEXEC, 0) };
    if fd < 0 {
        Err(EgressError::new(
            code,
            format!("socket failed: {}", std::io::Error::last_os_error()),
        ))
    } else {
        Ok(Fd(fd))
    }
}

fn raw_address(address: &SocketAddr) -> (libc::sockaddr_storage, libc::socklen_t) {
    unsafe {
        let mut storage: libc::sockaddr_storage = mem::zeroed();
        match address {
            SocketAddr::V4(address) => {
                let raw = &mut *(&mut storage as *mut _ as *mut libc::sockaddr_in);
                raw.sin_family = libc::AF_INET as libc::sa_family_t;
                raw.sin_port = address.port().to_be();
                raw.sin_addr.s_addr = u32::from_ne_bytes(address.ip().octets());
                (storage, mem::size_of::<libc::sockaddr_in>() as libc::socklen_t)
            }
            SocketAddr::V6(address) => {
                let raw = &mut *(&mut storage as *mut _ as *mut libc::sockaddr_in6);
                raw.sin6_family = libc::AF_INET6 as libc::sa_family_t;
                raw.sin6_port = address.port().to_be();
                raw.sin6_addr.s6_addr = address.ip().octets();
                raw.sin6_scope_id = address.scope_id();
                (storage, mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t)
            }
        }
    }
}

fn set_nonblocking(fd: RawFd, enabled: bool) -> std::io::Result<()> {
    let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
    if flags < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let updated = if enabled { flags | libc::O_NONBLOCK } else { flags & !libc::O_NONBLOCK };
    if unsafe { libc::fcntl(fd, libc::F_SETFL, updated) } < 0 {
        Err(std::io::Error::last_os_error())
    } else {
        Ok(())
    }
}

pub fn connect_tcp(
    interface: &str,
    address: SocketAddr,
    timeout: Duration,
) -> Result<TcpStream, EgressError> {
    ensure_ready(interface)?;
    let fd = new_socket(&address, libc::SOCK_STREAM, "egress_connect_failed")?;
    bind_socket_to_interface(fd.0, interface)?;
    set_nonblocking(fd.0, true).map_err(|error| {
        EgressError::for_interface(
            "egress_connect_failed",
            interface,
            format!("cannot configure socket: {error}"),
        )
    })?;
    let (raw, length) = raw_address(&address);
    let result = unsafe {
        libc::connect(
            fd.0,
            &raw as *const _ as *const libc::sockaddr,
            length,
        )
    };
    if result != 0 {
        let error = std::io::Error::last_os_error();
        let pending = match error.raw_os_error() {
            Some(code) => code == libc::EINPROGRESS || code == libc::EWOULDBLOCK,
            None => false,
        };
        if !pending {
            return Err(EgressError::for_interface(
                "egress_connect_failed",
                interface,
                format!("connect to {address} failed: {error}"),
            ));
        }
        let mut descriptor = libc::pollfd {
            fd: fd.0,
            events: libc::POLLOUT,
            revents: 0,
        };
        let milliseconds = timeout.as_millis().clamp(1, i32::MAX as u128) as i32;
        let ready = unsafe { libc::poll(&mut descriptor, 1, milliseconds) };
        if ready == 0 {
            return Err(EgressError::for_interface(
                "egress_connect_failed",
                interface,
                format!("connect to {address} timed out"),
            ));
        }
        if ready < 0 {
            return Err(EgressError::for_interface(
                "egress_connect_failed",
                interface,
                format!("connect poll failed: {}", std::io::Error::last_os_error()),
            ));
        }
        let mut socket_error: libc::c_int = 0;
        let mut size = mem::size_of::<libc::c_int>() as libc::socklen_t;
        if unsafe {
            libc::getsockopt(
                fd.0,
                libc::SOL_SOCKET,
                libc::SO_ERROR,
                &mut socket_error as *mut _ as *mut libc::c_void,
                &mut size,
            )
        } != 0
        {
            return Err(EgressError::for_interface(
                "egress_connect_failed",
                interface,
                format!("cannot read connect result: {}", std::io::Error::last_os_error()),
            ));
        }
        if socket_error != 0 {
            return Err(EgressError::for_interface(
                "egress_connect_failed",
                interface,
                format!(
                    "connect to {address} failed: {}",
                    std::io::Error::from_raw_os_error(socket_error)
                ),
            ));
        }
    }
    set_nonblocking(fd.0, false).map_err(|error| {
        EgressError::for_interface(
            "egress_connect_failed",
            interface,
            format!("cannot restore socket mode: {error}"),
        )
    })?;
    let raw_fd = fd.into_raw();
    Ok(unsafe { TcpStream::from_raw_fd(raw_fd) })
}

fn bound_udp_socket(
    interface: &str,
    server: IpAddr,
    timeout: Duration,
) -> Result<UdpSocket, EgressError> {
    ensure_ready(interface)?;
    let address = SocketAddr::new(server, 53);
    let fd = new_socket(&address, libc::SOCK_DGRAM, "egress_dns_failed")?;
    bind_socket_to_interface(fd.0, interface)?;
    let socket = unsafe { UdpSocket::from_raw_fd(fd.into_raw()) };
    socket
        .set_read_timeout(Some(timeout))
        .and_then(|_| socket.set_write_timeout(Some(timeout)))
        .and_then(|_| socket.connect(address))
        .map_err(|error| {
            EgressError::for_interface(
                "egress_dns_failed",
                interface,
                format!("cannot configure DNS socket for {server}: {error}"),
            )
        })?;
    Ok(socket)
}

pub fn read_resolv_conf(path: &Path) -> Result<Vec<IpAddr>, EgressError> {
    let text = std::fs::read_to_string(path).map_err(|error| {
        EgressError::new(
            "egress_dns_failed",
            format!("cannot read DNS configuration: {error}"),
        )
    })?;
    let mut servers = Vec::new();
    for line in text.lines() {
        let content = line.split(['#', ';']).next().unwrap_or("");
        let mut fields = content.split_whitespace();
        if fields.next() != Some("nameserver") {
            continue;
        }
        let value = fields.next().ok_or_else(|| {
            EgressError::new("egress_dns_failed", "nameserver entry has no address")
        })?;
        let server = value.parse::<IpAddr>().map_err(|_| {
            EgressError::new("egress_dns_failed", format!("invalid nameserver {value:?}"))
        })?;
        validate_dns_server(server)?;
        if !servers.contains(&server) {
            servers.push(server);
        }
    }
    if servers.is_empty() {
        return Err(EgressError::new(
            "egress_dns_failed",
            "no usable nameserver is configured",
        ));
    }
    Ok(servers)
}

fn validate_hostname(host: &str) -> Result<(), EgressError> {
    if host.len() > 253
        || host.is_empty()
        || host.ends_with('.')
        || host.split('.').any(|label| {
            label.is_empty()
                || label.len() > 63
                || !label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
        })
    {
        return Err(EgressError::new(
            "egress_dns_failed",
            format!("invalid DNS hostname {host:?}"),
        ));
    }
    Ok(())
}

static FALLBACK_DNS_ID: AtomicU16 = AtomicU16::new(0);

fn transaction_id() -> u16 {
    let mut bytes = [0u8; 2];
    if File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .is_ok()
    {
        u16::from_ne_bytes(bytes)
    } else {
        FALLBACK_DNS_ID.fetch_add(1, Ordering::Relaxed) ^ (std::process::id() as u16)
    }
}

fn build_dns_query(id: u16, host: &str, query_type: u16) -> Result<Vec<u8>, EgressError> {
    validate_hostname(host)?;
    let mut packet = Vec::with_capacity(512);
    packet.extend_from_slice(&id.to_be_bytes());
    packet.extend_from_slice(&0x0100u16.to_be_bytes());
    packet.extend_from_slice(&1u16.to_be_bytes());
    packet.extend_from_slice(&0u16.to_be_bytes());
    packet.extend_from_slice(&0u16.to_be_bytes());
    packet.extend_from_slice(&0u16.to_be_bytes());
    for label in host.split('.') {
        packet.push(label.len() as u8);
        packet.extend_from_slice(label.as_bytes());
    }
    packet.push(0);
    packet.extend_from_slice(&query_type.to_be_bytes());
    packet.extend_from_slice(&1u16.to_be_bytes());
    Ok(packet)
}

fn validate_dns_name(packet: &[u8], start: usize) -> Result<(), EgressError> {
    let mut offset = start;
    let mut pointers = 0;
    let mut labels = 0;
    loop {
        let length = *packet.get(offset).ok_or_else(|| {
            EgressError::new("egress_dns_failed", "truncated DNS name")
        })?;
        if length & 0xc0 == 0xc0 {
            let second = *packet.get(offset + 1).ok_or_else(|| {
                EgressError::new("egress_dns_failed", "truncated DNS pointer")
            })?;
            let target = (((length & 0x3f) as usize) << 8) | second as usize;
            if target >= packet.len() {
                return Err(EgressError::new("egress_dns_failed", "DNS pointer is out of bounds"));
            }
            pointers += 1;
            if pointers > 16 {
                return Err(EgressError::new("egress_dns_failed", "DNS pointer chain is too deep"));
            }
            offset = target;
            continue;
        }
        if length & 0xc0 != 0 {
            return Err(EgressError::new("egress_dns_failed", "invalid DNS label"));
        }
        offset += 1;
        if length == 0 {
            return Ok(());
        }
        labels += 1;
        if labels > 127 {
            return Err(EgressError::new("egress_dns_failed", "DNS name has too many labels"));
        }
        offset = offset.checked_add(length as usize).ok_or_else(|| {
            EgressError::new("egress_dns_failed", "DNS name offset overflow")
        })?;
        if offset > packet.len() {
            return Err(EgressError::new("egress_dns_failed", "truncated DNS label"));
        }
    }
}

fn skip_dns_name(packet: &[u8], offset: &mut usize) -> Result<(), EgressError> {
    validate_dns_name(packet, *offset)?;
    loop {
        let length = *packet.get(*offset).ok_or_else(|| {
            EgressError::new("egress_dns_failed", "truncated DNS name")
        })?;
        if length & 0xc0 == 0xc0 {
            *offset = offset.checked_add(2).ok_or_else(|| {
                EgressError::new("egress_dns_failed", "DNS name offset overflow")
            })?;
            return Ok(());
        }
        *offset += 1;
        if length == 0 {
            return Ok(());
        }
        *offset = offset.checked_add(length as usize).ok_or_else(|| {
            EgressError::new("egress_dns_failed", "DNS name offset overflow")
        })?;
    }
}

fn take_u16(packet: &[u8], offset: &mut usize) -> Result<u16, EgressError> {
    let bytes = packet.get(*offset..*offset + 2).ok_or_else(|| {
        EgressError::new("egress_dns_failed", "truncated DNS integer")
    })?;
    *offset += 2;
    Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
}

fn parse_dns_response(
    packet: &[u8],
    expected_id: u16,
    expected_host: &str,
    expected_type: u16,
) -> Result<Vec<IpAddr>, EgressError> {
    if packet.len() < 12 {
        return Err(EgressError::new("egress_dns_failed", "short DNS response"));
    }
    let id = u16::from_be_bytes([packet[0], packet[1]]);
    let flags = u16::from_be_bytes([packet[2], packet[3]]);
    if id != expected_id {
        return Err(EgressError::new("egress_dns_failed", "DNS transaction ID mismatch"));
    }
    if flags & 0x8000 == 0 {
        return Err(EgressError::new("egress_dns_failed", "DNS packet is not a response"));
    }
    if flags & 0x000f != 0 {
        return Err(EgressError::new(
            "egress_dns_failed",
            format!("DNS server returned rcode {}", flags & 0x000f),
        ));
    }
    if flags & 0x0200 != 0 {
        return Err(EgressError::new(
            "egress_dns_failed",
            "truncated DNS response; TCP DNS fallback is not available",
        ));
    }
    let questions = take_u16(packet, &mut 4)?;
    let answers = take_u16(packet, &mut 6)?;
    if questions != 1 {
        return Err(EgressError::new(
            "egress_dns_failed",
            "DNS response must contain exactly one question",
        ));
    }
    let expected_query = build_dns_query(expected_id, expected_host, expected_type)?;
    let mut offset = 12;
    skip_dns_name(packet, &mut offset)?;
    offset = offset.checked_add(4).ok_or_else(|| {
        EgressError::new("egress_dns_failed", "DNS question offset overflow")
    })?;
    if offset > packet.len() {
        return Err(EgressError::new("egress_dns_failed", "truncated DNS question"));
    }
    if &packet[12..offset] != &expected_query[12..] {
        return Err(EgressError::new(
            "egress_dns_failed",
            "DNS response question does not match the query",
        ));
    }
    let mut addresses = Vec::new();
    for _ in 0..answers {
        skip_dns_name(packet, &mut offset)?;
        let answer_type = take_u16(packet, &mut offset)?;
        let class = take_u16(packet, &mut offset)?;
        let _ttl = take_u16(packet, &mut offset)?;
        let _ttl_high = take_u16(packet, &mut offset)?;
        let length = take_u16(packet, &mut offset)? as usize;
        let data = packet.get(offset..offset + length).ok_or_else(|| {
            EgressError::new("egress_dns_failed", "truncated DNS answer")
        })?;
        if class == 1 && answer_type == expected_type {
            match (answer_type, data) {
                (1, [a, b, c, d]) => addresses.push(IpAddr::V4(Ipv4Addr::new(*a, *b, *c, *d))),
                (28, bytes) if bytes.len() == 16 => {
                    let mut octets = [0u8; 16];
                    octets.copy_from_slice(bytes);
                    addresses.push(IpAddr::V6(Ipv6Addr::from(octets)));
                }
                _ => {
                    return Err(EgressError::new(
                        "egress_dns_failed",
                        "DNS answer has an invalid address length",
                    ))
                }
            }
        }
        offset += length;
    }
    Ok(addresses)
}

fn dns_query(
    socket: &UdpSocket,
    host: &str,
    query_type: u16,
) -> Result<Vec<IpAddr>, EgressError> {
    let id = transaction_id();
    let packet = build_dns_query(id, host, query_type)?;
    socket.send(&packet).map_err(|error| {
        EgressError::new("egress_dns_failed", format!("DNS send failed: {error}"))
    })?;
    let mut response = [0u8; 4096];
    let length = socket.recv(&mut response).map_err(|error| {
        EgressError::new("egress_dns_failed", format!("DNS receive failed: {error}"))
    })?;
    parse_dns_response(&response[..length], id, host, query_type)
}

fn resolve_with_server(
    interface: &str,
    server: IpAddr,
    host: &str,
    timeout: Duration,
) -> Result<Vec<IpAddr>, EgressError> {
    let socket = bound_udp_socket(interface, server, timeout)?;
    let mut addresses = Vec::new();
    let mut last_error = None;
    for query_type in [1u16, 28u16] {
        match dns_query(&socket, host, query_type) {
            Ok(mut found) => addresses.append(&mut found),
            Err(error) => last_error = Some(error),
        }
    }
    if !addresses.is_empty() {
        addresses.dedup();
        Ok(addresses)
    } else {
        Err(last_error.unwrap_or_else(|| {
            EgressError::for_interface(
                "egress_dns_failed",
                interface,
                format!("DNS returned no addresses for {host}"),
            )
        }))
    }
}

pub fn resolve(
    policy: &EgressPolicy,
    interface: &str,
    host: &str,
    timeout: Duration,
) -> Result<Vec<IpAddr>, EgressError> {
    validate_interface_name(interface)?;
    if let Ok(address) = host.parse::<IpAddr>() {
        return Ok(vec![address]);
    }
    validate_hostname(host)?;
    let servers = if policy.dns_servers.is_empty() {
        read_resolv_conf(&policy.resolv_conf)?
    } else {
        policy.dns_servers.clone()
    };
    let mut last_error = None;
    for server in servers {
        match resolve_with_server(interface, server, host, timeout) {
            Ok(addresses) => return Ok(addresses),
            Err(error) => last_error = Some(error),
        }
    }
    Err(last_error.unwrap_or_else(|| {
        EgressError::for_interface("egress_dns_failed", interface, "no DNS server available")
    }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn interface_address_rules_reject_local_and_link_local() {
        for ip in ["127.0.0.1", "0.0.0.0", "169.254.1.1", "224.0.0.1", "::1", "fe80::1", "::ffff:127.0.0.1"] {
            assert!(!usable_interface_address(ip.parse().unwrap()), "accepted {ip}");
        }
        for ip in ["10.55.0.2", "192.0.2.2", "2001:db8::1"] {
            assert!(usable_interface_address(ip.parse().unwrap()), "rejected {ip}");
        }
    }

    #[test]
    fn route_tables_detect_only_up_default_routes_for_approved_interfaces() {
        let ipv4 = "\
Iface\tDestination\tGateway\tFlags\tRefCnt\tUse\tMetric\tMask\tMTU\tWindow\tIRTT
usb0\t00000000\t0101550A\t0003\t0\t0\t0\t00000000\t0\t0\t0
wlan0\t0000A8C0\t00000000\t0001\t0\t0\t100\t00FFFFFF\t0\t0\t0
";
        assert!(ipv4_default_route_for("usb0", ipv4));
        assert!(!ipv4_default_route_for("wlan0", ipv4));
        assert!(!ipv4_default_route_for(
            "wlan0",
            "wlan0\t00000000\t010100C0\t0002\t0\t0\t0\t00000000\t0\t0\t0\n"
        ));

        let ipv6 = "\
00000000000000000000000000000000 00 00000000000000000000000000000000 00 00000000000000000000000000000000 00000400 00000001 00000000 00000001 wlan0
00000000000000000000000000000000 00 00000000000000000000000000000000 00 00000000000000000000000000000000 ffffffff 00000001 00000000 00200200 lo
";
        assert!(ipv6_default_route_for("wlan0", ipv6));
        assert!(!ipv6_default_route_for("usb0", ipv6));
        assert!(!ipv6_default_route_for("lo", ipv6));
    }

    #[test]
    fn route_preference_preserves_configured_order_within_groups() {
        let interfaces = vec![
            "usb0".to_string(),
            "wlan0".to_string(),
            "wlan1".to_string(),
        ];
        let ordered = route_preference_order_by(&interfaces, |name| name == "wlan1");
        assert_eq!(ordered, vec!["wlan1", "usb0", "wlan0"]);
        let ordered = route_preference_order_by(&interfaces, |_| false);
        assert_eq!(ordered, interfaces);
    }

    #[test]
    fn direct_transport_helpers_validate_the_interface_allowlist() {
        assert_eq!(
            ensure_ready("rmnet_usb0").unwrap_err().code,
            "egress_interface_not_allowed"
        );
        let policy = EgressPolicy::new(&[], Vec::new(), std::path::PathBuf::from("/dev/null")).unwrap();
        assert_eq!(
            resolve(&policy, "lo", "example.test", Duration::from_secs(1))
                .unwrap_err()
                .code,
            "egress_interface_not_allowed"
        );
    }

    #[test]
    fn readiness_reports_bind_failure_instead_of_health() {
        let (bind_capable, ready, error) = readiness_from_parts(
            "usb0",
            true,
            true,
            Some(EgressError::for_interface("egress_bind_failed", "usb0", "denied")),
        );
        assert!(!bind_capable);
        assert!(!ready);
        assert_eq!(error.unwrap().code, "egress_bind_failed");

        let (bind_capable, ready, error) = readiness_from_parts("usb0", true, true, None);
        assert!(bind_capable && ready && error.is_none());
        let (_, ready, error) = readiness_from_parts("usb0", false, true, None);
        assert!(!ready);
        assert_eq!(error.unwrap().code, "egress_unavailable");
    }

    #[test]
    fn dns_query_and_response_parse_compressed_answers() {
        let query = build_dns_query(0x1234, "example.test", 1).unwrap();
        let mut expected = vec![0x12, 0x34, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0, 7];
        expected.extend_from_slice(b"example");
        expected.push(4);
        expected.extend_from_slice(b"test");
        expected.extend_from_slice(&[0, 0, 1, 0, 1]);
        assert_eq!(query, expected);

        let mut response = vec![
            0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0,
        ];
        response.extend_from_slice(&query[12..]);
        response.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1, 0, 0, 0, 30, 0, 4]);
        response.extend_from_slice(&[198, 51, 100, 2]);
        let addresses = parse_dns_response(&response, 0x1234, "example.test", 1).unwrap();
        assert_eq!(addresses, vec!["198.51.100.2".parse::<IpAddr>().unwrap()]);
    }

    #[test]
    fn dns_response_rejects_mismatch_truncation_and_bad_lengths() {
        let mut response = vec![0x12, 0x34, 0x81, 0x80, 0, 0, 0, 0, 0, 0, 0, 0];
        assert!(parse_dns_response(&response, 0x9999, "example.test", 1).is_err());
        response[2] |= 0x02;
        assert!(parse_dns_response(&response, 0x1234, "example.test", 1).is_err());
        assert!(parse_dns_response(&[0; 11], 0x1234, "example.test", 1).is_err());
    }

    #[test]
    fn dns_aaaa_answers_are_parsed() {
        let query = build_dns_query(0x1234, "example.test", 28).unwrap();
        let mut response = vec![0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0];
        response.extend_from_slice(&query[12..]);
        response.extend_from_slice(&[0xc0, 0x0c, 0, 28, 0, 1, 0, 0, 0, 30, 0, 16]);
        let expected = "2001:db8::1".parse::<Ipv6Addr>().unwrap();
        response.extend_from_slice(&expected.octets());
        let addresses = parse_dns_response(&response, 0x1234, "example.test", 28).unwrap();
        assert_eq!(addresses, vec![IpAddr::V6(expected)]);
    }

    #[test]
    fn dns_response_rejects_bad_pointers_cycles_and_question_mismatch() {
        let query = build_dns_query(0x1234, "example.test", 1).unwrap();
        let mut out_of_bounds = vec![0x12, 0x34, 0x81, 0x80, 0, 1, 0, 1, 0, 0, 0, 0];
        out_of_bounds.extend_from_slice(&query[12..]);
        out_of_bounds.extend_from_slice(&[0xc0, 0xff, 0, 1, 0, 1, 0, 0, 0, 30, 0, 4]);
        out_of_bounds.extend_from_slice(&[198, 51, 100, 2]);
        assert!(parse_dns_response(&out_of_bounds, 0x1234, "example.test", 1).is_err());
        assert!(parse_dns_response(&out_of_bounds, 0x1234, "other.test", 1).is_err());

        let mut cycle = vec![0x12, 0x34, 0x81, 0x80, 0, 1, 0, 0, 0, 0, 0, 0];
        cycle.extend_from_slice(&[0xc0, 0x0c, 0, 1, 0, 1]);
        assert!(parse_dns_response(&cycle, 0x1234, "example.test", 1).is_err());
    }

    #[test]
    fn resolv_conf_parser_validates_servers() {
        let path = std::env::temp_dir().join(format!(
            "scourge-proxy-resolv-{}.conf",
            std::process::id()
        ));
        std::fs::write(
            &path,
            "# fixture\nnameserver 198.51.100.2\nnameserver 192.0.2.2 ; comment\n",
        )
        .unwrap();
        let servers = read_resolv_conf(&path).unwrap();
        assert_eq!(
            servers,
            vec![
                "198.51.100.2".parse::<IpAddr>().unwrap(),
                "192.0.2.2".parse::<IpAddr>().unwrap(),
            ]
        );
        std::fs::write(&path, "nameserver 127.0.0.1\n").unwrap();
        assert!(read_resolv_conf(&path).is_err());
        std::fs::write(&path, "options edns0\n").unwrap();
        assert!(read_resolv_conf(&path).is_err());
        let _ = std::fs::remove_file(path);
    }

    #[test]
    fn hostname_validation_rejects_ambiguous_names() {
        for host in ["", ".", "example..test", "bad host", "example.test.", "-"] {
            let result = validate_hostname(host);
            if host == "-" {
                assert!(result.is_ok());
            } else {
                assert!(result.is_err(), "accepted {host:?}");
            }
        }
    }
}
