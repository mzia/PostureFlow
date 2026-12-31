use super::schema::ProfileConfig;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationReport {
    pub is_valid: bool,
    pub warnings: Vec<String>,
    pub sanitized_config: ProfileConfig,
}

/// Validates and normalizes a profile ID against a strict allowlist (prevents CWE-22 path traversal).
pub fn validate_profile_id(id: &str) -> Result<String, String> {
    let normalized = id.trim().to_lowercase();
    if normalized.is_empty() {
        return Err("Profile ID cannot be empty".to_string());
    }
    if normalized.len() > 32 {
        return Err("Profile ID cannot exceed 32 characters".to_string());
    }
    if !normalized
        .chars()
        .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-' || c == '_')
    {
        return Err(format!(
            "Invalid profile ID '{}'. Only lowercase letters, digits, '-', and '_' are allowed.",
            normalized
        ));
    }
    Ok(normalized)
}

/// Validates a single sysctl key/value pair against injection and dangerous execution keys.
pub fn validate_sysctl_entry(key: &str, val: &str) -> Result<String, String> {
    let k = key.trim();
    let v = val.trim();

    if k.is_empty() || k.len() > 128 {
        return Err(format!("Invalid sysctl key '{}'", key));
    }
    if k.contains("..")
        || !k
            .chars()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, '.' | '_' | '-'))
    {
        return Err(format!(
            "Sysctl key '{}' contains disallowed characters.",
            key
        ));
    }

    let allowed_prefixes = ["kernel.", "fs.", "vm.", "net.ipv4.", "net.ipv6."];
    if !allowed_prefixes.iter().any(|pref| k.starts_with(pref)) {
        return Err(format!(
            "Sysctl key '{}' is not permitted. Only kernel.*, fs.*, vm.*, net.ipv4.*, and net.ipv6.* are allowed.",
            key
        ));
    }

    if v.is_empty() || v.len() > 128 || v.chars().any(|c| matches!(c, '\n' | '\r' | '\0')) {
        return Err(format!(
            "Invalid sysctl value for '{}': empty, too long, or contains control characters.",
            k
        ));
    }

    // Disallow kernel command-execution sysctls outright
    const FORBIDDEN_KEYS: &[&str] = &[
        "kernel.modprobe",
        "kernel.hotplug",
        "kernel.poweroff_cmd",
    ];
    if FORBIDDEN_KEYS.contains(&k) {
        return Err(format!(
            "Sysctl key '{}' is disallowed for security reasons.",
            k
        ));
    }

    if k == "kernel.core_pattern" && v.starts_with('|') {
        return Err(
            "Piping kernel.core_pattern to arbitrary programs is disallowed for security."
                .to_string(),
        );
    }

    Ok(v.to_string())
}

/// Validates a CPU Energy Performance Preference (EPP) hint.
pub fn validate_cpu_epp(epp: &str) -> Result<String, String> {
    let epp_lower = epp.trim().to_lowercase();
    if ![
        "default",
        "performance",
        "balance_performance",
        "balance_power",
        "power",
    ]
    .contains(&epp_lower.as_str())
    {
        return Err(format!(
            "Invalid cpu_epp '{}'. Expected 'default', 'performance', 'balance_performance', 'balance_power', or 'power'.",
            epp
        ));
    }
    Ok(epp_lower)
}

/// Validates a network interface name (optionally ending in `+` for UFW wildcard matching).
pub fn validate_interface_name(iface: &str) -> Result<String, String> {
    let trimmed = iface.trim();
    if trimmed.is_empty() || trimmed.len() > 16 || trimmed.starts_with('-') || trimmed.contains("..") {
        return Err(format!("Invalid network interface name '{}'", iface));
    }
    let body = trimmed.strip_suffix('+').unwrap_or(trimmed);
    if body.is_empty()
        || !body
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
    {
        return Err(format!(
            "Invalid network interface name '{}': contains disallowed characters.",
            iface
        ));
    }
    Ok(trimmed.to_string())
}

/// Validates a systemd unit name against flag/argument injection.
pub fn validate_systemd_unit_name(unit: &str) -> Result<String, String> {
    let trimmed = unit.trim();
    if trimmed.is_empty() || trimmed.len() > 128 || trimmed.starts_with('-') || trimmed.contains("..") {
        return Err(format!("Invalid systemd unit name '{}'", unit));
    }
    if !trimmed
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '@' | '.' | '_' | '-' | ':'))
    {
        return Err(format!(
            "Invalid systemd unit name '{}': contains disallowed characters.",
            unit
        ));
    }
    Ok(trimmed.to_string())
}

pub fn validate_and_sanitize(mut config: ProfileConfig) -> Result<ValidationReport, String> {
    let mut warnings = Vec::new();

    // 1. Validate ID
    config.profile.id = validate_profile_id(&config.profile.id)?;

    // 2. Validate Name
    config.profile.name = config.profile.name.trim().to_string();
    if config.profile.name.is_empty() {
        return Err("Profile name cannot be empty".to_string());
    }
    if config.profile.name.len() > 64 {
        return Err("Profile name cannot exceed 64 characters".to_string());
    }

    // 3. Safety Invariant: Loopback must never be disabled
    if !config.firewall.allow_loopback {
        warnings.push("Firewall 'allow_loopback' was false; enforced to true to protect system IPC.".to_string());
        config.firewall.allow_loopback = true;
    }

    // 4. Validate Firewall Policies
    let inc = config.firewall.default_incoming.trim().to_lowercase();
    if inc != "deny" && inc != "allow" && inc != "reject" {
        return Err(format!(
            "Invalid default_incoming '{}'. Expected 'deny', 'allow', or 'reject'.",
            inc
        ));
    }
    config.firewall.default_incoming = inc;

    let out = config.firewall.default_outgoing.trim().to_lowercase();
    if out != "allow" && out != "deny" {
        return Err(format!(
            "Invalid default_outgoing '{}'. Expected 'allow' or 'deny'.",
            out
        ));
    }
    config.firewall.default_outgoing = out;

    // 4b. Validate Allowed Interfaces
    for iface in &mut config.firewall.allow_interfaces {
        *iface = validate_interface_name(iface)?;
    }

    // 5. Validate Port Rules (and persist normalized form)
    for port_rule in &mut config.firewall.allow_ports {
        let p = port_rule.port.trim().to_lowercase();
        if p.is_empty() {
            return Err("Port rule cannot be empty".to_string());
        }

        let parts: Vec<&str> = p.split('/').collect();
        let port_part = parts[0];
        if parts.len() > 2 {
            return Err(format!("Invalid port format '{}'. Expected '<port>/<protocol>'.", p));
        }
        if parts.len() == 2 {
            let proto = parts[1];
            if proto != "tcp" && proto != "udp" {
                return Err(format!("Invalid protocol '{}' in port '{}'. Expected 'tcp' or 'udp'.", proto, p));
            }
        }

        // Check single port or range
        if port_part.contains(':') {
            let range: Vec<&str> = port_part.split(':').collect();
            if range.len() != 2 {
                return Err(format!("Invalid port range '{}'. Expected '<start>:<end>'.", port_part));
            }
            let start: u16 = range[0].parse().map_err(|_| format!("Invalid start port '{}'", range[0]))?;
            let end: u16 = range[1].parse().map_err(|_| format!("Invalid end port '{}'", range[1]))?;
            if start == 0 || end == 0 || start > end {
                return Err(format!("Invalid port range '{}:{}'. Start must be <= end.", start, end));
            }
        } else {
            let port_num: u16 = port_part.parse().map_err(|_| format!("Invalid port number '{}'", port_part))?;
            if port_num == 0 {
                return Err("Port number cannot be 0".to_string());
            }
        }

        port_rule.port = p;
        let comment = port_rule.comment.trim().to_string();
        if comment.chars().any(|c| matches!(c, '\n' | '\r' | '\0')) || comment.starts_with('-') {
            return Err(format!("Invalid firewall comment '{}'", port_rule.comment));
        }
        port_rule.comment = comment;
    }

    // 6. Whitelist & Validate Sysctl Keys & Values
    let mut sanitized_kernel = std::collections::HashMap::with_capacity(config.kernel.len());
    for (key, val) in &config.kernel {
        let mut clean_val = validate_sysctl_entry(key, val)?;
        let clean_key = key.trim().to_string();

        if clean_key == "kernel.unprivileged_bpf_disabled" && clean_val == "1" {
            warnings.push("kernel.unprivileged_bpf_disabled=1 irreversibly locks eBPF until reboot. Adjusted to 2 (admin-managed).".to_string());
            clean_val = "2".to_string();
        }
        sanitized_kernel.insert(clean_key, clean_val);
    }
    config.kernel = sanitized_kernel;

    // 6b. Validate Security Limits (prevents limits.conf injection)
    if let Some(ref core) = config.limits.core_dump {
        let c = core.trim().to_lowercase();
        let is_valid = c == "0" || c == "unlimited" || c.parse::<u64>().is_ok();
        if !is_valid {
            return Err(format!(
                "Invalid limits.core_dump '{}'. Expected '0', 'unlimited', or a non-negative integer.",
                core
            ));
        }
        config.limits.core_dump = Some(c);
    }

    // 7. Validate Framework battery charge limit if present
    if let Some(limit) = config.power.battery_charge_limit {
        if !(20..=100).contains(&limit) {
            return Err(format!(
                "Invalid battery_charge_limit '{}%'. Expected a value between 20 and 100.",
                limit
            ));
        }
    }

    // 8. Validate power profile if present (normalize legacy 'battery' alias to Ubuntu 'power-saver')
    if let Some(ref prof) = config.power.power_profile {
        let prof_lower = prof.trim().to_lowercase();
        let normalized = match prof_lower.as_str() {
            "power-saver" | "power_saver" | "battery" => "power-saver".to_string(),
            "balanced" => "balanced".to_string(),
            "performance" => "performance".to_string(),
            _ => {
                return Err(format!(
                    "Invalid power_profile '{}'. Expected 'power-saver', 'balanced', or 'performance'.",
                    prof
                ));
            }
        };
        config.power.power_profile = Some(normalized);
    }

    // 9. Validate CPU EPP if present
    if let Some(ref epp) = config.power.cpu_epp {
        config.power.cpu_epp = Some(validate_cpu_epp(epp)?);
    }

    // 10. Validate DNS configuration if present
    if let Some(ref dot) = config.dns.dns_over_tls {
        let dot_lower = dot.trim().to_lowercase();
        if !["yes", "opportunistic", "no"].contains(&dot_lower.as_str()) {
            return Err(format!(
                "Invalid dns_over_tls '{}'. Expected 'yes', 'opportunistic', or 'no'.",
                dot
            ));
        }
        config.dns.dns_over_tls = Some(dot_lower);
    }

    if let Some(ref sec) = config.dns.dnssec {
        let sec_lower = sec.trim().to_lowercase();
        if !["yes", "allow-downgrade", "no"].contains(&sec_lower.as_str()) {
            return Err(format!(
                "Invalid dnssec '{}'. Expected 'yes', 'allow-downgrade', or 'no'.",
                sec
            ));
        }
        config.dns.dnssec = Some(sec_lower);
    }

    for srv in config
        .dns
        .servers
        .iter_mut()
        .chain(config.dns.fallback_servers.iter_mut())
        .chain(config.dns.domains.iter_mut())
    {
        let trimmed = srv.trim().to_string();
        if trimmed.is_empty()
            || trimmed.chars().any(|c| c.is_control() || c.is_whitespace())
        {
            return Err(format!(
                "Invalid DNS entry '{}': empty or contains whitespace/control characters",
                srv
            ));
        }
        *srv = trimmed;
    }

    // 11. Validate Lifecycle Hooks (prevent arbitrary root shell execution via custom profiles)
    if let Some(ref cmd) = config.hooks.on_enter {
        if !cmd.trim().is_empty() {
            return Err(
                "Custom shell hooks (hooks.on_enter) are disallowed in profiles for security."
                    .to_string(),
            );
        }
        config.hooks.on_enter = None;
    }
    if let Some(ref cmd) = config.hooks.on_exit {
        if !cmd.trim().is_empty() {
            return Err(
                "Custom shell hooks (hooks.on_exit) are disallowed in profiles for security."
                    .to_string(),
            );
        }
        config.hooks.on_exit = None;
    }
    for unit in &mut config.hooks.manage_systemd_services {
        *unit = validate_systemd_unit_name(unit)?;
    }

    Ok(ValidationReport {
        is_valid: true,
        warnings,
        sanitized_config: config,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::schema::*;
    use std::collections::HashMap;

    fn sample_config() -> ProfileConfig {
        ProfileConfig {
            profile: ProfileMetadata {
                id: "ai-dev".to_string(),
                name: "AI Development".to_string(),
                description: "Test description".to_string(),
                icon: "utilities-terminal-symbolic".to_string(),
                version: "1.0.0".to_string(),
                author: "Test".to_string(),
                is_builtin: false,
            },
            kernel: HashMap::new(),
            limits: SecurityLimitsConfig::default(),
            firewall: FirewallConfig::default(),
            power: FrameworkPowerConfig::default(),
            peripherals: PeripheralsConfig::default(),
            desktop: DesktopConfig::default(),
            hooks: HooksConfig::default(),
            dns: DnsConfig::default(),
        }
    }

    #[test]
    fn test_valid_profile() {
        let mut cfg = sample_config();
        cfg.firewall.allow_ports.push(PortRule {
            port: "8080/tcp".to_string(),
            comment: "Web".to_string(),
        });
        cfg.kernel.insert("vm.max_map_count".to_string(), "2147483642".to_string());

        let res = validate_and_sanitize(cfg);
        assert!(res.is_ok());
        let report = res.unwrap();
        assert!(report.is_valid);
        assert_eq!(report.sanitized_config.profile.id, "ai-dev");
    }

    #[test]
    fn test_loopback_safety_enforced() {
        let mut cfg = sample_config();
        cfg.firewall.allow_loopback = false;

        let res = validate_and_sanitize(cfg).unwrap();
        assert!(res.sanitized_config.firewall.allow_loopback, "Loopback must be enforced to true");
        assert!(!res.warnings.is_empty());
    }

    #[test]
    fn test_bpf_lock_prevented() {
        let mut cfg = sample_config();
        cfg.kernel.insert("kernel.unprivileged_bpf_disabled".to_string(), "1".to_string());

        let res = validate_and_sanitize(cfg).unwrap();
        assert_eq!(
            res.sanitized_config.kernel.get("kernel.unprivileged_bpf_disabled").unwrap(),
            "2",
            "eBPF lock value 1 must be sanitized to 2"
        );
    }

    #[test]
    fn test_disallow_core_pattern_pipe() {
        let mut cfg = sample_config();
        cfg.kernel.insert("kernel.core_pattern".to_string(), " |/tmp/malicious.sh".to_string());

        let res = validate_and_sanitize(cfg);
        assert!(res.is_err());
    }

    #[test]
    fn test_disallow_dangerous_sysctl_and_newline_injection() {
        let mut cfg = sample_config();
        cfg.kernel.insert("kernel.modprobe".to_string(), "/tmp/evil".to_string());
        assert!(validate_and_sanitize(cfg).is_err());

        let mut cfg2 = sample_config();
        cfg2.kernel.insert("vm.swappiness".to_string(), "10\nkernel.modprobe=/tmp/evil".to_string());
        assert!(validate_and_sanitize(cfg2).is_err());
    }

    #[test]
    fn test_disallow_shell_hooks() {
        let mut cfg = sample_config();
        cfg.hooks.on_enter = Some("id > /tmp/pwned".to_string());
        assert!(validate_and_sanitize(cfg).is_err());
    }

    #[test]
    fn test_disallow_limits_and_dns_domain_injection() {
        let mut cfg = sample_config();
        cfg.limits.core_dump = Some("0\n* hard memlock unlimited".to_string());
        assert!(validate_and_sanitize(cfg).is_err());

        let mut cfg2 = sample_config();
        cfg2.dns.domains = vec!["~.\nDNS=1.2.3.4".to_string()];
        assert!(validate_and_sanitize(cfg2).is_err());
    }

    #[test]
    fn test_disallow_unwhitelisted_sysctl() {
        let mut cfg = sample_config();
        cfg.kernel.insert("user.max_user_namespaces".to_string(), "0".to_string());

        let res = validate_and_sanitize(cfg);
        assert!(res.is_err());
    }

    #[test]
    fn test_invalid_port_format() {
        let mut cfg = sample_config();
        cfg.firewall.allow_ports.push(PortRule {
            port: "invalid_port".to_string(),
            comment: "".to_string(),
        });
        assert!(validate_and_sanitize(cfg).is_err());
    }

    #[test]
    fn test_cpu_epp_validation() {
        let mut cfg = sample_config();
        cfg.power.cpu_epp = Some("performance".to_string());
        let res = validate_and_sanitize(cfg.clone());
        assert!(res.is_ok());

        cfg.power.cpu_epp = Some("invalid_mode".to_string());
        let res_err = validate_and_sanitize(cfg);
        assert!(res_err.is_err());
    }

    #[test]
    fn test_dns_validation() {
        let mut cfg = sample_config();
        cfg.dns.dns_over_tls = Some("yes".to_string());
        cfg.dns.dnssec = Some("yes".to_string());
        cfg.dns.servers = vec!["9.9.9.9#dns.quad9.net".to_string()];
        cfg.dns.domains = vec!["~.".to_string()];

        let res = validate_and_sanitize(cfg.clone());
        assert!(res.is_ok());

        cfg.dns.dns_over_tls = Some("bogus".to_string());
        assert!(validate_and_sanitize(cfg).is_err());
    }

    #[test]
    fn test_power_profile_validation_ubuntu_and_legacy() {
        let mut cfg = sample_config();
        cfg.power.power_profile = Some("power-saver".to_string());
        let res = validate_and_sanitize(cfg.clone()).unwrap();
        assert_eq!(res.sanitized_config.power.power_profile.as_deref(), Some("power-saver"));

        cfg.power.power_profile = Some("battery".to_string());
        let res_legacy = validate_and_sanitize(cfg.clone()).unwrap();
        assert_eq!(res_legacy.sanitized_config.power.power_profile.as_deref(), Some("power-saver"));

        cfg.power.power_profile = Some("turbo-boost".to_string());
        assert!(validate_and_sanitize(cfg).is_err());
    }
}
