// SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
// SPDX-License-Identifier: AGPL-3.0-only
//! Explicit egress interface policy. The route table may order approved
//! interfaces but can never add an interface outside the allowlist.

use serde::Serialize;
use std::fmt;
use std::net::IpAddr;
use std::path::PathBuf;

pub const DEFAULT_INTERFACES: &[&str] = &["usb0", "wlan0"];
pub const DEFAULT_RESOLV_CONF: &str = "/etc/resolv.conf";
pub const MAX_INTERFACES: usize = 8;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct EgressError {
    pub code: &'static str,
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub interface: Option<String>,
}

impl EgressError {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), interface: None }
    }

    pub fn for_interface(code: &'static str, interface: &str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            interface: Some(interface.to_string()),
        }
    }
}

impl fmt::Display for EgressError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.code, self.message)
    }
}

impl std::error::Error for EgressError {}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct EgressPolicy {
    pub interfaces: Vec<String>,
    pub dns_servers: Vec<IpAddr>,
    pub resolv_conf: PathBuf,
}

impl EgressPolicy {
    pub fn new(
        interface_values: &[String],
        dns_servers: Vec<IpAddr>,
        resolv_conf: PathBuf,
    ) -> Result<Self, EgressError> {
        let policy = Self {
            interfaces: parse_interfaces(interface_values)?,
            dns_servers,
            resolv_conf,
        };
        policy.validate()?;
        Ok(policy)
    }

    pub fn validate(&self) -> Result<(), EgressError> {
        let canonical = parse_interfaces(&self.interfaces)?;
        if canonical != self.interfaces {
            return Err(EgressError::new(
                "egress_interface_ambiguous",
                "policy interface list is empty or non-canonical",
            ));
        }
        for server in &self.dns_servers {
            validate_dns_server(*server)?;
        }
        if self.resolv_conf.as_os_str().is_empty() {
            return Err(EgressError::new(
                "egress_config_invalid",
                "resolv_conf must not be empty",
            ));
        }
        Ok(())
    }
}

pub fn parse_interfaces(values: &[String]) -> Result<Vec<String>, EgressError> {
    let mut interfaces = Vec::new();
    for value in values {
        for part in value.split(',') {
            let name = part.trim();
            if name.is_empty() {
                return Err(EgressError::new(
                    "egress_interface_invalid",
                    "interface names must not be empty",
                ));
            }
            validate_interface_name(name)?;
            if interfaces.iter().any(|existing| existing == name) {
                return Err(EgressError::new(
                    "egress_interface_ambiguous",
                    format!("interface {name} is configured more than once"),
                ));
            }
            interfaces.push(name.to_string());
            if interfaces.len() > MAX_INTERFACES {
                return Err(EgressError::new(
                    "egress_interface_invalid",
                    format!("at most {MAX_INTERFACES} interfaces may be configured"),
                ));
            }
        }
    }
    if interfaces.is_empty() {
        interfaces.extend(DEFAULT_INTERFACES.iter().map(|name| (*name).to_string()));
    }
    Ok(interfaces)
}

pub fn validate_interface_name(name: &str) -> Result<(), EgressError> {
    if name.len() > 15
        || !name.is_ascii()
        || name.chars().any(|c| c.is_whitespace() || matches!(c, '/' | ','))
    {
        return Err(EgressError::new(
            "egress_interface_invalid",
            format!("invalid interface name {name:?}"),
        ));
    }
    let approved = matches!(name, "usb0" | "wlan0" | "wlan1")
        || name
            .strip_prefix("bnep")
            .map(|suffix| !suffix.is_empty() && suffix.bytes().all(|b| b.is_ascii_digit()))
            .unwrap_or(false);
    if !approved {
        return Err(EgressError::for_interface(
            "egress_interface_not_allowed",
            name,
            "approved interfaces are usb0, wlan0, wlan1 and bnep<number>",
        ));
    }
    Ok(())
}

pub fn mapped_ipv4(ip: IpAddr) -> Option<std::net::Ipv4Addr> {
    match ip {
        IpAddr::V6(ip) => ip.to_ipv4_mapped(),
        IpAddr::V4(_) => None,
    }
}

pub fn validate_dns_server(server: IpAddr) -> Result<(), EgressError> {
    if let Some(ip) = mapped_ipv4(server) {
        return validate_dns_server(IpAddr::V4(ip));
    }
    let invalid = server.is_unspecified()
        || server.is_loopback()
        || server.is_multicast()
        || match server {
            IpAddr::V4(ip) => ip.is_link_local() || ip.is_broadcast(),
            IpAddr::V6(ip) => (ip.segments()[0] & 0xffc0) == 0xfe80,
        };
    if invalid {
        return Err(EgressError::new(
            "egress_dns_invalid",
            format!("DNS server {server} is not usable through a restricted interface"),
        ));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn values(items: &[&str]) -> Vec<String> {
        items.iter().map(|item| item.to_string()).collect()
    }

    #[test]
    fn defaults_to_usb0_then_wlan0() {
        assert_eq!(parse_interfaces(&[]).unwrap(), vec!["usb0", "wlan0"]);
    }

    #[test]
    fn accepts_exact_allowlist_and_ordered_failover() {
        assert_eq!(
            parse_interfaces(&values(&["wlan0,usb0", "wlan1", "bnep0", "bnep12"])).unwrap(),
            values(&["wlan0", "usb0", "wlan1", "bnep0", "bnep12"])
        );
    }

    #[test]
    fn rejects_cellular_loopback_unknown_and_malformed_names() {
        for name in [
            "lo", "rmnet_usb0", "rmnet0", "wwan0", "ppp0", "eth0", "br0", "USB0",
            "Wlan0", "BNEP0", "bnep", "bnepX", "bad name", "wlan0/usb0",
            "interface-name-too-long",
        ] {
            assert!(parse_interfaces(&values(&[name])).is_err(), "accepted {name}");
        }
    }

    #[test]
    fn rejects_empty_and_duplicate_configuration() {
        assert!(parse_interfaces(&values(&[""])).is_err());
        assert!(parse_interfaces(&values(&["wlan0,"])).is_err());
        assert_eq!(
            parse_interfaces(&values(&["usb0,wlan0", "usb0"])).unwrap_err().code,
            "egress_interface_ambiguous"
        );
    }

    #[test]
    fn oversized_interface_list_is_invalid_configuration() {
        let names: Vec<String> = (0..=MAX_INTERFACES)
            .map(|index| format!("bnep{index}"))
            .collect();
        assert_eq!(
            parse_interfaces(&names).unwrap_err().code,
            "egress_interface_invalid"
        );
    }

    #[test]
    fn policy_validation_rejects_noncanonical_public_fields() {
        let mut policy = EgressPolicy::new(&[], Vec::new(), PathBuf::from(DEFAULT_RESOLV_CONF))
            .unwrap();
        policy.interfaces = vec!["rmnet_usb0".to_string()];
        assert_eq!(
            policy.validate().unwrap_err().code,
            "egress_interface_not_allowed"
        );
        policy.interfaces.clear();
        assert!(policy.validate().is_err());
    }

    #[test]
    fn dns_servers_cannot_use_local_or_ambiguous_transports() {
        for server in ["127.0.0.1", "0.0.0.0", "224.0.0.1", "169.254.1.1", "::1", "fe80::1", "::ffff:127.0.0.1", "::ffff:169.254.1.1"] {
            assert!(validate_dns_server(server.parse().unwrap()).is_err(), "accepted {server}");
        }
        assert!(validate_dns_server("10.55.0.1".parse().unwrap()).is_ok());
        assert!(validate_dns_server("2001:4860:4860::8888".parse().unwrap()).is_ok());
    }
}
