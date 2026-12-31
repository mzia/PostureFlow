use std::fs;
use std::path::PathBuf;
use std::process::Command;
use serde::{Deserialize, Serialize};
use crate::profile::Profile;

#[cfg(unix)]
pub const STATE_FILE: &str = "/etc/postureflow-state";
#[cfg(windows)]
pub const STATE_FILE: &str = r"C:\ProgramData\PostureFlow\state";

pub const SYSCTL_CONF: &str = "/etc/sysctl.d/99-postureflow.conf";
pub const LIMITS_CONF: &str = "/etc/security/limits.d/99-postureflow.conf";
pub const RESOLVED_CONF: &str = "/etc/systemd/resolved.conf.d/99-postureflow.conf";

#[cfg(unix)]
pub fn is_privileged() -> bool {
    unsafe { libc::geteuid() == 0 }
}

#[cfg(windows)]
pub fn is_privileged() -> bool {
    // In Windows, elevated administrator/SYSTEM processes succeed on `net session`
    std::process::Command::new("net")
        .arg("session")
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

pub fn state_file_path() -> String {
    if let Ok(path) = std::env::var("POSTUREFLOW_STATE_FILE") {
        return path;
    }
    #[cfg(windows)]
    {
        if is_privileged() {
            if let Ok(pd) = std::env::var("ProgramData") {
                let dir = format!(r"{}\PostureFlow", pd);
                let _ = fs::create_dir_all(&dir);
                return format!(r"{}\state", dir);
            }
            STATE_FILE.to_string()
        } else {
            if let Ok(la) = std::env::var("LOCALAPPDATA") {
                let dir = format!(r"{}\PostureFlow", la);
                let _ = fs::create_dir_all(&dir);
                return format!(r"{}\state", dir);
            }
            r"C:\Temp\postureflow-state".to_string()
        }
    }
    #[cfg(unix)]
    {
        if is_privileged() {
            STATE_FILE.to_string()
        } else {
            if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR") {
                if std::path::Path::new(&dir).is_dir() {
                    return format!("{}/postureflow-state", dir);
                }
            }
            "/tmp/postureflow-state".to_string()
        }
    }
}

pub fn get_active_profile() -> String {
    // 0. Explicit environment override (used by integration tests and custom deployments)
    if let Ok(env_path) = std::env::var("POSTUREFLOW_STATE_FILE") {
        if !env_path.trim().is_empty() {
            return fs::read_to_string(&env_path)
                .map(|s| {
                    let trimmed = s.trim().to_string();
                    if trimmed.is_empty() { "default".to_string() } else { trimmed }
                })
                .unwrap_or_else(|_| "default".to_string());
        }
    }

    // 1. Primary source of truth: /etc/postureflow-state (system-wide, world-readable)
    if let Ok(s) = fs::read_to_string(STATE_FILE) {
        let trimmed = s.trim().to_string();
        if !trimmed.is_empty() {
            return trimmed;
        }
    }

    // 2. Fallback to state_file_path()
    let path = state_file_path();
    fs::read_to_string(&path)
        .map(|s| {
            let trimmed = s.trim().to_string();
            if trimmed.is_empty() {
                "default".to_string()
            } else {
                trimmed
            }
        })
        .unwrap_or_else(|_| "default".to_string())
}

pub fn save_active_profile_str(name: &str) -> Result<(), String> {
    if is_privileged() {
        let _ = fs::write(STATE_FILE, name);
    }
    let path = state_file_path();
    if path != STATE_FILE {
        let _ = fs::write(&path, name);
    }
    Ok(())
}

pub fn save_active_profile(profile: Profile) -> Result<(), String> {
    save_active_profile_str(profile.as_str())
}


pub fn execute(cmd: &str, args: &[&str]) -> Result<String, String> {
    let output = Command::new(cmd)
        .args(args)
        .output()
        .map_err(|e| format!("Failed to execute '{} {}': {}", cmd, args.join(" "), e))?;

    if output.status.success() {
        Ok(String::from_utf8_lossy(&output.stdout).trim().to_string())
    } else {
        let stderr = String::from_utf8_lossy(&output.stderr).trim().to_string();
        Err(format!("'{} {}' failed (code {:?}): {}", cmd, args.join(" "), output.status.code(), stderr))
    }
}

pub fn ensure_ssh_safety() {
    let ssh_active = std::env::var("SSH_CLIENT").is_ok()
        || std::env::var("SSH_CONNECTION").is_ok()
        || std::env::var("SSH_TTY").is_ok();

    let sshd_listening = execute("ss", &["-tulpn"])
        .map(|out| out.contains(":22 ") || out.contains("sshd"))
        .unwrap_or(false);

    if ssh_active || sshd_listening {
        let _ = execute("ufw", &["allow", "22/tcp", "comment", "SSH Anti-Lockout"]);
    }
}

/// Fast sysctl read via `/proc/sys/<key>` on Linux, avoiding `sysctl -n` subprocess spawns.
/// Falls back to `sysctl -n` on non-Linux Unix systems.
pub fn read_sysctl_fast(key: &str) -> Option<String> {
    let trimmed = key.trim();
    if trimmed.is_empty() || trimmed.contains("..") || trimmed.contains('/') {
        return None;
    }

    #[cfg(target_os = "linux")]
    {
        let proc_path = format!("/proc/sys/{}", trimmed.replace('.', "/"));
        if let Ok(val) = fs::read_to_string(&proc_path) {
            return Some(val.trim().to_string());
        }
    }

    #[cfg(unix)]
    {
        if let Ok(out) = Command::new("sysctl").args(["-n", trimmed]).output() {
            if out.status.success() {
                return Some(String::from_utf8_lossy(&out.stdout).trim().to_string());
            }
        }
    }

    None
}

/// Parses `ufw status numbered` output and returns rule indices (sorted descending)
/// for rules managed by PostureFlow so only existing managed rules are deleted.
pub fn parse_managed_ufw_rule_numbers(ufw_numbered_output: &str) -> Vec<u32> {
    let managed_markers = [
        "PostureFlow",
        "Profile Interface",
        "Anti-DNS-Leak",
        "GSConnect",
        "LocalSend",
        "Steam Remote Play",
        "mDNS",
        "UPnP",
        "CUPS",
        "Dev Server",
        "Dev Port",
    ];
    let mut nums = Vec::new();
    for line in ufw_numbered_output.lines() {
        let trimmed = line.trim();
        if !trimmed.starts_with('[') {
            continue;
        }
        let Some(end_bracket) = trimmed.find(']') else {
            continue;
        };
        let num_str = trimmed[1..end_bracket].trim();
        let Ok(rule_num) = num_str.parse::<u32>() else {
            continue;
        };
        // Never remove SSH anti-lockout or loopback rules
        if trimmed.contains("SSH Anti-Lockout") || trimmed.contains(" on lo") {
            continue;
        }
        if managed_markers.iter().any(|m| trimmed.contains(m)) {
            nums.push(rule_num);
        }
    }
    // Delete from highest rule number downward so lower indices do not shift
    nums.sort_unstable_by(|a, b| b.cmp(a));
    nums.dedup();
    nums
}

pub fn clean_ufw_custom_rules() {
    // Fast path: query `ufw status numbered` once and delete only existing PostureFlow-managed rules
    if let Ok(numbered) = execute("ufw", &["status", "numbered"]) {
        let rule_nums = parse_managed_ufw_rule_numbers(&numbered);
        for num in rule_nums {
            let num_str = num.to_string();
            let _ = execute("ufw", &["--force", "delete", &num_str]);
        }
        return;
    }

    // Fallback if `ufw status numbered` fails
    let ports = ["3000", "5000", "5173", "8000", "8080", "8888", "9000"];
    for p in ports {
        let _ = execute("ufw", &["delete", "allow", &format!("{}/tcp", p)]);
    }
    let _ = execute("ufw", &["delete", "allow", "3000:3005/tcp"]);
    let _ = execute("ufw", &["delete", "deny", "out", "53/tcp"]);
    let _ = execute("ufw", &["delete", "deny", "out", "53/udp"]);
}

pub fn set_desktop_idle_delay(seconds: u32) {
    if let Ok(user) = std::env::var("SUDO_USER") {
        if let Ok(id_out) = execute("id", &["-u", &user]) {
            let uid = id_out.trim();
            let bus = format!("unix:path=/run/user/{}/bus", uid);
            let _ = Command::new("sudo")
                .args([
                    "-u",
                    &user,
                    &format!("DBUS_SESSION_BUS_ADDRESS={}", bus),
                    "gsettings",
                    "set",
                    "org.gnome.desktop.session",
                    "idle-delay",
                    &seconds.to_string(),
                ])
                .output();
            return;
        }
    }
    let _ = execute("gsettings", &["set", "org.gnome.desktop.session", "idle-delay", &seconds.to_string()]);
}

/// Normalizes a PostureFlow power profile string for Ubuntu's `power-profiles-daemon` (`powerprofilesctl`).
/// Accepts `"power-saver"` as well as legacy `"battery"` alias.
pub fn normalize_power_profile_for_ppd(prof: &str) -> &'static str {
    match prof.trim().to_lowercase().as_str() {
        "battery" | "power-saver" | "power_saver" => "power-saver",
        "performance" => "performance",
        _ => "balanced",
    }
}

/// Normalizes a PostureFlow power profile string for legacy `system76-power` fallback.
pub fn normalize_power_profile_for_system76(prof: &str) -> &'static str {
    match prof.trim().to_lowercase().as_str() {
        "battery" | "power-saver" | "power_saver" => "battery",
        "performance" => "performance",
        _ => "balanced",
    }
}

/// Applies the requested power profile, preferring Ubuntu's standard `powerprofilesctl`
/// (`power-profiles-daemon`) and falling back to `system76-power` only if unavailable.
pub fn apply_power_profile(prof: &str) -> Result<String, String> {
    let ppd_prof = normalize_power_profile_for_ppd(prof);
    let s76_prof = normalize_power_profile_for_system76(prof);
    execute("powerprofilesctl", &["set", ppd_prof])
        .or_else(|_| execute("system76-power", &["profile", s76_prof]))
}

/// Applies a battery charge stop threshold via the standard Linux kernel power_supply sysfs ABI
/// (`charge_control_end_threshold` / `charge_control_limit_max` across `BAT*` devices, supporting
/// Framework `cros_charge-control`, ThinkPad, ASUS, and Dell laptops on Ubuntu), with
/// `system76-power` only as a last-resort fallback.
pub fn apply_battery_charge_limit(limit: u32) -> Result<(), String> {
    let clamped = limit.clamp(20, 100);
    let limit_str = clamped.to_string();
    let mut updated = false;

    if let Ok(entries) = fs::read_dir("/sys/class/power_supply") {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if !name.starts_with("BAT") {
                continue;
            }
            let base = entry.path();
            for node in ["charge_control_end_threshold", "charge_control_limit_max"] {
                let target = base.join(node);
                if target.exists() && fs::write(&target, &limit_str).is_ok() {
                    updated = true;
                    break;
                }
            }
        }
    }

    if updated {
        return Ok(());
    }

    execute("system76-power", &["charge-thresholds", "--max", &limit_str]).map(|_| ())
}

pub fn apply_profile(profile: Profile) -> Result<(), String> {
    apply_profile_by_id(profile.as_str())
}

pub fn apply_profile_by_id(id: &str) -> Result<(), String> {
    if let Some(config) = crate::config::find_profile(id) {
        apply_profile_config(&config)
    } else {
        Err(format!("Profile '{}' not found.", id))
    }
}

pub fn apply_profile_config(config: &crate::config::ProfileConfig) -> Result<(), String> {
    let previous_id = get_active_profile();
    let previous_config = crate::config::find_profile(&previous_id);

    if !is_privileged() {
        apply_lifecycle_hooks(previous_config.as_ref(), config);
        save_active_profile_str(&config.profile.id)?;
        return Ok(());
    }

    #[cfg(windows)]
    {
        crate::platform::windows::firewall::apply_windows_firewall(config)?;
        let _ = crate::platform::windows::power::apply_windows_power_profile(&config.profile.id);
        if let Some(idle) = config.desktop.idle_delay_seconds {
            crate::platform::windows::power::set_windows_idle_timeout(idle);
        }
        apply_lifecycle_hooks(previous_config.as_ref(), config);
        save_active_profile_str(&config.profile.id)?;
        return Ok(());
    }

    #[cfg(unix)]
    {
        // 1. Sysctls
    if !config.kernel.is_empty() {
        let mut sysctl_content = String::new();
        for (k, v) in &config.kernel {
            sysctl_content.push_str(&format!("{} = {}\n", k, v));
        }
        fs::write(SYSCTL_CONF, sysctl_content)
            .map_err(|e| format!("Writing sysctl failed: {}", e))?;
        let _ = execute("sysctl", &["-p", SYSCTL_CONF]);
    }

    // 2. Limits
    let mut limits_content = String::new();
    if let Some(ref core) = config.limits.core_dump {
        let c = core.trim();
        if c == "0" || c == "unlimited" || c.parse::<u64>().is_ok() {
            limits_content.push_str(&format!("* soft core {}\n", c));
            if c == "0" {
                limits_content.push_str("* hard core 0\n");
            }
        }
    }
    if let Some(nofile) = config.limits.nofile_soft {
        limits_content.push_str(&format!("* soft nofile {}\n", nofile));
    }
    if let Some(nofile) = config.limits.nofile_hard {
        limits_content.push_str(&format!("* hard nofile {}\n", nofile));
    }
    if !limits_content.is_empty() {
        let _ = fs::write(LIMITS_CONF, limits_content);
    }

    // 3. Firewall
    let _ = execute("ufw", &["--force", "default", &config.firewall.default_incoming, "incoming"]);
    let _ = execute("ufw", &["--force", "default", &config.firewall.default_outgoing, "outgoing"]);

    if config.firewall.allow_loopback {
        let _ = execute("ufw", &["allow", "in", "on", "lo"]);
        let _ = execute("ufw", &["allow", "out", "on", "lo"]);
    }

    clean_ufw_custom_rules();

    for iface in &config.firewall.allow_interfaces {
        let Ok(clean_iface) = crate::config::validator::validate_interface_name(iface) else {
            eprintln!("[!] Skipping invalid interface name: {}", iface);
            continue;
        };
        if clean_iface.contains('+')
            || std::path::Path::new(&format!("/sys/class/net/{}", clean_iface)).exists()
        {
            let _ = execute("ufw", &["allow", "in", "on", &clean_iface, "comment", "PostureFlow Profile Interface"]);
            let _ = execute("ufw", &["allow", "out", "on", &clean_iface, "comment", "PostureFlow Profile Interface"]);
        }
    }

    for rule in &config.firewall.allow_ports {
        let tagged_comment = if rule.comment.is_empty() {
            "PostureFlow".to_string()
        } else if rule.comment.contains("PostureFlow") {
            rule.comment.clone()
        } else {
            format!("PostureFlow: {}", rule.comment)
        };
        let _ = execute("ufw", &["allow", &rule.port, "comment", &tagged_comment]);
    }

    // In travel profile, enforce Anti-DNS-Leak outbound port 53 drop:
    if config.profile.id == "travel" {
        let _ = execute("ufw", &["deny", "out", "53/tcp", "comment", "PostureFlow Anti-DNS-Leak"]);
        let _ = execute("ufw", &["deny", "out", "53/udp", "comment", "PostureFlow Anti-DNS-Leak"]);
    }

    ensure_ssh_safety();
    let _ = execute("ufw", &["--force", "enable"]);

    // 4. Desktop idle delay
    if let Some(idle) = config.desktop.idle_delay_seconds {
        set_desktop_idle_delay(idle);
    }

    // 5. Platform Power & Battery Charge Thresholds (Ubuntu power-profiles-daemon + Linux sysfs)
    if let Some(prof) = config.power.power_profile.as_deref() {
        let _ = apply_power_profile(prof);
    }
    if let Some(charge_limit) = config.power.battery_charge_limit {
        let _ = apply_battery_charge_limit(charge_limit);
    }

    // 6. Deep Hardware & Display Power Orchestration
    if let Some(ref epp) = config.power.cpu_epp {
        let _ = apply_cpu_epp(epp);
    }
    if let Some(block_new_usb) = config.peripherals.block_new_usb {
        let _ = apply_usb_lockdown(block_new_usb);
    }
    if let Some(bt) = config.peripherals.bluetooth {
        let _ = apply_bluetooth(bt);
    }
    if let Some(cam) = config.peripherals.camera_blocked {
        let _ = apply_camera_blocked(cam);
    }
    if let Some(mic) = config.peripherals.microphone_muted {
        let _ = apply_microphone_muted(mic);
    }
    if let Some(loc) = config.peripherals.location_blocked {
        let _ = apply_location_blocked(loc);
    }

    // 7. Profile-Aware Encrypted DNS & Privacy Orchestration
    let _ = apply_dns_config(&config.dns);

    apply_lifecycle_hooks(previous_config.as_ref(), config);
    save_active_profile_str(&config.profile.id)?;
    let _ = crate::theme::apply_posture_theme(&config.profile.id);
    Ok(())
    }
}

pub fn apply_lifecycle_hooks(previous: Option<&crate::config::ProfileConfig>, target: &crate::config::ProfileConfig) {
    #[cfg(unix)]
    {
        // 1. Exiting previous profile: cloak credentials if leaving dev, and pause dev services.
        // Arbitrary shell hooks (on_exit / on_enter) are intentionally NOT executed as root.
        if let Some(prev) = previous {
            if prev.profile.id != target.profile.id {
                if let Some(ref exit_cmd) = prev.hooks.on_exit {
                    if !exit_cmd.trim().is_empty() && !is_privileged() {
                        let _ = Command::new("sh").args(["-c", exit_cmd]).spawn();
                    }
                }

                // If leaving dev profile: cloak credentials, purge ssh-agent, lock password managers
                if prev.profile.id == "dev" {
                    purge_ssh_agent();
                    let _ = set_aws_credentials_cloaked(true);
                    lock_password_managers();
                }

                // If leaving Docker-managed profile (e.g. dev) and target does not manage it, pause containers
                if prev.hooks.manage_docker == Some(true) && target.hooks.manage_docker != Some(true) {
                    let _ = Command::new("sh")
                        .args(["-c", "if command -v docker >/dev/null 2>&1; then c=$(docker ps -q 2>/dev/null); if [ -n \"$c\" ]; then docker pause $c >/dev/null 2>&1; fi; fi"])
                        .spawn();
                }

                // Stop user systemd services managed by previous profile if not in target
                for srv in &prev.hooks.manage_systemd_services {
                    if !target.hooks.manage_systemd_services.contains(srv) {
                        if let Ok(clean_srv) = crate::config::validator::validate_systemd_unit_name(srv) {
                            let _ = Command::new("systemctl")
                                .args(["--user", "stop", &clean_srv])
                                .spawn();
                        }
                    }
                }
            }
        }

        // 2. Entering target profile: resume Docker containers, uncloak credentials, & start user services
        if target.profile.id == "dev" {
            let _ = set_aws_credentials_cloaked(false);
        }

        if target.hooks.manage_docker == Some(true) {
            let _ = Command::new("sh")
                .args(["-c", "if command -v docker >/dev/null 2>&1; then p=$(docker ps -q -f status=paused 2>/dev/null); if [ -n \"$p\" ]; then docker unpause $p >/dev/null 2>&1; fi; fi"])
                .spawn();
        }

        for srv in &target.hooks.manage_systemd_services {
            if let Ok(clean_srv) = crate::config::validator::validate_systemd_unit_name(srv) {
                let _ = Command::new("systemctl")
                    .args(["--user", "start", &clean_srv])
                    .spawn();
            }
        }

        if let Some(ref enter_cmd) = target.hooks.on_enter {
            if !enter_cmd.trim().is_empty() && !is_privileged() {
                let _ = Command::new("sh").args(["-c", enter_cmd]).spawn();
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CredentialCloakReport {
    pub aws_credentials_exist: bool,
    pub aws_cloaked: bool,
    pub ssh_agent_active: bool,
    pub ssh_identities_count: usize,
    pub op_cli_available: bool,
    pub bw_cli_available: bool,
}

pub fn aws_credentials_path() -> Option<PathBuf> {
    if let Ok(home) = std::env::var("HOME") {
        let p = PathBuf::from(home).join(".aws/credentials");
        if p.exists() {
            return Some(p);
        }
    }
    if let Ok(sudo_user) = std::env::var("SUDO_USER") {
        let p = PathBuf::from(format!("/home/{}/.aws/credentials", sudo_user));
        if p.exists() {
            return Some(p);
        }
    }
    None
}

pub fn is_aws_credentials_cloaked() -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Some(path) = aws_credentials_path() {
            if let Ok(meta) = std::fs::metadata(&path) {
                return (meta.permissions().mode() & 0o777) == 0;
            }
        }
    }
    false
}

pub fn set_aws_credentials_cloaked(cloak: bool) -> Result<(), String> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if let Some(path) = aws_credentials_path() {
            let mode = if cloak { 0o000 } else { 0o600 };
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(mode))
                .map_err(|e| format!("Failed to set permissions on {}: {}", path.display(), e))?;
        }
    }
    Ok(())
}

pub fn purge_ssh_agent() {
    #[cfg(unix)]
    {
        if let Ok(user) = std::env::var("SUDO_USER") {
            let _ = Command::new("sudo").args(["-u", &user, "ssh-add", "-D"]).output();
        } else {
            let _ = Command::new("ssh-add").arg("-D").output();
        }
    }
}

pub fn lock_password_managers() {
    #[cfg(unix)]
    {
        let target_user = std::env::var("SUDO_USER").ok();
        let run_cmd = |binary: &str, arg: &str| {
            if let Some(ref u) = target_user {
                let _ = Command::new("sudo").args(["-u", u, binary, arg]).output();
            } else {
                let _ = Command::new(binary).arg(arg).output();
            }
        };

        run_cmd("op", "signout");
        run_cmd("bw", "lock");
    }
}

pub fn get_credential_cloak_status() -> CredentialCloakReport {
    let aws_path = aws_credentials_path();
    let aws_exists = aws_path.is_some();
    let aws_cloaked = is_aws_credentials_cloaked();

    let mut ssh_agent_active = false;
    let mut ssh_identities_count = 0;

    #[cfg(unix)]
    {
        let ssh_out = if let Ok(user) = std::env::var("SUDO_USER") {
            Command::new("sudo").args(["-u", &user, "ssh-add", "-l"]).output()
        } else {
            Command::new("ssh-add").arg("-l").output()
        };

        if let Ok(out) = ssh_out {
            let s = String::from_utf8_lossy(&out.stdout);
            if out.status.success() {
                ssh_agent_active = true;
                ssh_identities_count = s.lines().filter(|l| !l.trim().is_empty()).count();
            } else if out.status.code() == Some(1) {
                ssh_agent_active = true;
                ssh_identities_count = 0;
            }
        }
    }

    let op_avail = which_binary("op").is_some();
    let bw_avail = which_binary("bw").is_some();

    CredentialCloakReport {
        aws_credentials_exist: aws_exists,
        aws_cloaked,
        ssh_agent_active,
        ssh_identities_count,
        op_cli_available: op_avail,
        bw_cli_available: bw_avail,
    }
}

fn which_binary(name: &str) -> Option<PathBuf> {
    for path in &["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin", "/bin"] {
        let p = PathBuf::from(path).join(name);
        if p.exists() {
            return Some(p);
        }
    }
    None
}

pub fn apply_cpu_epp(preference: &str) -> Result<(), String> {
    if let Ok(entries) = fs::read_dir("/sys/devices/system/cpu/cpufreq") {
        for entry in entries.flatten() {
            let path = entry.path().join("energy_performance_preference");
            if path.exists() {
                let _ = fs::write(&path, preference.trim());
            }
        }
    }
    Ok(())
}

pub fn get_cpu_epp() -> Option<String> {
    if let Ok(val) = fs::read_to_string("/sys/devices/system/cpu/cpufreq/policy0/energy_performance_preference") {
        let trimmed = val.trim().to_string();
        if !trimmed.is_empty() {
            return Some(trimmed);
        }
    }
    None
}

pub fn apply_usb_lockdown(block_new: bool) -> Result<(), String> {
    let val = if block_new { "0" } else { "1" };
    if let Ok(entries) = fs::read_dir("/sys/bus/usb/devices") {
        for entry in entries.flatten() {
            let file_name = entry.file_name().to_string_lossy().to_string();
            if file_name.starts_with("usb") {
                let path = entry.path().join("authorized_default");
                if path.exists() {
                    let _ = fs::write(&path, val);
                }
            }
        }
    }
    Ok(())
}

pub fn is_usb_locked_down() -> bool {
    if let Ok(entries) = fs::read_dir("/sys/bus/usb/devices") {
        for entry in entries.flatten() {
            let file_name = entry.file_name().to_string_lossy().to_string();
            if file_name.starts_with("usb") {
                let path = entry.path().join("authorized_default");
                if let Ok(val) = fs::read_to_string(&path) {
                    if val.trim() == "0" {
                        return true;
                    }
                }
            }
        }
    }
    false
}

pub fn apply_bluetooth(enabled: bool) -> Result<(), String> {
    if enabled {
        let _ = execute("rfkill", &["unblock", "bluetooth"]);
    } else {
        let _ = execute("rfkill", &["block", "bluetooth"]);
    }
    Ok(())
}

pub fn is_bluetooth_blocked() -> bool {
    execute("rfkill", &["list", "bluetooth"])
        .map(|out| out.contains("Soft blocked: yes") || out.contains("Hard blocked: yes"))
        .unwrap_or(false)
}

pub fn lock_desktop_session() -> Result<(), String> {
    #[cfg(unix)]
    {
        let _ = execute("loginctl", &["lock-session"]);
        let _ = execute("xdg-screensaver", &["lock"]);
        let _ = execute("gnome-screensaver-command", &["-l"]);
        Ok(())
    }
    #[cfg(windows)]
    {
        let _ = Command::new("rundll32.exe")
            .args(["user32.dll,LockWorkStation"])
            .output();
        Ok(())
    }
}

#[cfg(unix)]
fn sensor_flag_path(name: &str) -> std::path::PathBuf {
    if is_privileged() {
        std::path::PathBuf::from(format!("/run/{}", name))
    } else if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR") {
        let p = std::path::PathBuf::from(dir);
        if p.is_dir() {
            return p.join(name);
        }
        std::path::PathBuf::from(format!("/tmp/{}", name))
    } else {
        std::path::PathBuf::from(format!("/tmp/{}", name))
    }
}

#[cfg(unix)]
fn is_sensor_flag_set(name: &str) -> bool {
    if std::path::Path::new(&format!("/run/{}", name)).exists() {
        return true;
    }
    if !is_privileged() {
        return sensor_flag_path(name).exists();
    }
    false
}

pub fn apply_camera_blocked(blocked: bool) -> Result<(), String> {
    #[cfg(unix)]
    {
        let flag_path = sensor_flag_path("postureflow_camera_blocked");
        if blocked {
            let _ = fs::write(&flag_path, "blocked");

            // Attempt kernel driver unbind if privileged
            if is_privileged() {
                if let Ok(entries) = fs::read_dir("/sys/bus/usb/drivers/uvcvideo") {
                    for entry in entries.flatten() {
                        let name = entry.file_name().to_string_lossy().to_string();
                        if name.contains(':') {
                            let _ = fs::write("/sys/bus/usb/drivers/uvcvideo/unbind", &name);
                        }
                    }
                }
            }
        } else {
            let _ = fs::remove_file(&flag_path);

            // Re-bind devices or reload driver
            if is_privileged() {
                let _ = execute("modprobe", &["uvcvideo"]);
            }
        }
        Ok(())
    }
    #[cfg(windows)]
    {
        let _ = blocked;
        Ok(())
    }
}

pub fn is_camera_blocked() -> bool {
    #[cfg(unix)]
    {
        is_sensor_flag_set("postureflow_camera_blocked")
    }
    #[cfg(windows)]
    {
        false
    }
}

pub fn apply_microphone_muted(muted: bool) -> Result<(), String> {
    #[cfg(unix)]
    {
        let flag_path = sensor_flag_path("postureflow_mic_muted");
        if muted {
            let _ = fs::write(&flag_path, "muted");
            let _ = execute("wpctl", &["set-mute", "@DEFAULT_AUDIO_SOURCE@", "1"]);
            let _ = execute("pactl", &["set-source-mute", "@DEFAULT_SOURCE@", "1"]);
            let _ = execute("amixer", &["set", "Capture", "nocap"]);
        } else {
            let _ = fs::remove_file(&flag_path);
            let _ = execute("wpctl", &["set-mute", "@DEFAULT_AUDIO_SOURCE@", "0"]);
            let _ = execute("pactl", &["set-source-mute", "@DEFAULT_SOURCE@", "0"]);
            let _ = execute("amixer", &["set", "Capture", "cap"]);
        }
        Ok(())
    }
    #[cfg(windows)]
    {
        let _ = muted;
        Ok(())
    }
}

pub fn is_microphone_muted() -> bool {
    #[cfg(unix)]
    {
        if is_sensor_flag_set("postureflow_mic_muted") {
            return true;
        }
        if let Ok(out) = execute("wpctl", &["get-volume", "@DEFAULT_AUDIO_SOURCE@"]) {
            if out.contains("[MUTED]") {
                return true;
            }
        }
        if let Ok(out) = execute("pactl", &["get-source-mute", "@DEFAULT_SOURCE@"]) {
            if out.to_lowercase().contains("yes") {
                return true;
            }
        }
        false
    }
    #[cfg(windows)]
    {
        false
    }
}

pub fn apply_location_blocked(blocked: bool) -> Result<(), String> {
    #[cfg(unix)]
    {
        let flag_path = sensor_flag_path("postureflow_loc_blocked");
        if blocked {
            let _ = fs::write(&flag_path, "blocked");
            let _ = execute("systemctl", &["stop", "geoclue.service"]);
            let _ = execute("gsettings", &["set", "org.gnome.system.location", "enabled", "false"]);
        } else {
            let _ = fs::remove_file(&flag_path);
            let _ = execute("systemctl", &["start", "geoclue.service"]);
            let _ = execute("gsettings", &["set", "org.gnome.system.location", "enabled", "true"]);
        }
        Ok(())
    }
    #[cfg(windows)]
    {
        let _ = blocked;
        Ok(())
    }
}

pub fn is_location_blocked() -> bool {
    #[cfg(unix)]
    {
        is_sensor_flag_set("postureflow_loc_blocked")
    }
    #[cfg(windows)]
    {
        false
    }
}

pub fn block_offender_ip(ip: &str) -> Result<(), String> {
    let parsed_ip: std::net::IpAddr = ip
        .trim()
        .parse()
        .map_err(|_| format!("Invalid IP address '{}'", ip))?;
    if parsed_ip.is_loopback() || parsed_ip.is_unspecified() || parsed_ip.is_multicast() {
        return Err(format!(
            "Refusing to block loopback/unspecified/multicast IP '{}'",
            parsed_ip
        ));
    }
    let clean_ip = parsed_ip.to_string();

    #[cfg(unix)]
    {
        if !is_privileged() {
            return Err("Root/Administrator privileges required to block IP address".to_string());
        }
        execute("ufw", &["insert", "1", "deny", "from", &clean_ip, "comment", "PostureFlow Honeypot Trap"])?;
        let _ = execute("ufw", &["reload"]);
        Ok(())
    }
    #[cfg(windows)]
    {
        let rule_name = format!("PostureFlow-Honeypot-{}", clean_ip);
        let _ = Command::new("netsh")
            .args([
                "advfirewall", "firewall", "add", "rule",
                &format!("name={}", rule_name),
                "dir=in", "action=block",
                &format!("remoteip={}", clean_ip),
                "enable=yes",
                "description=Blocked via PostureFlow Honeypot Trap",
            ])
            .output();
        Ok(())
    }
}

pub fn apply_dns_config(dns: &crate::config::schema::DnsConfig) -> Result<(), String> {
    #[cfg(unix)]
    {
        if !is_privileged() {
            return Ok(());
        }

        let has_custom_dns = !dns.servers.is_empty()
            || !dns.fallback_servers.is_empty()
            || dns.dns_over_tls.is_some()
            || dns.dnssec.is_some()
            || !dns.domains.is_empty();

        if !has_custom_dns {
            if std::path::Path::new(RESOLVED_CONF).exists() {
                let _ = fs::remove_file(RESOLVED_CONF);
                let _ = execute("systemctl", &["reload-or-restart", "systemd-resolved"]);
            }
            return Ok(());
        }

        let mut conf = String::from("# PostureFlow Profile-Aware Encrypted DNS & Privacy Configuration\n[Resolve]\n");
        if !dns.servers.is_empty() {
            conf.push_str(&format!("DNS={}\n", dns.servers.join(" ")));
        }
        if !dns.fallback_servers.is_empty() {
            conf.push_str(&format!("FallbackDNS={}\n", dns.fallback_servers.join(" ")));
        }
        if let Some(ref dot) = dns.dns_over_tls {
            conf.push_str(&format!("DNSOverTLS={}\n", dot));
        }
        if let Some(ref sec) = dns.dnssec {
            conf.push_str(&format!("DNSSEC={}\n", sec));
        }
        if !dns.domains.is_empty() {
            conf.push_str(&format!("Domains={}\n", dns.domains.join(" ")));
        }

        if let Some(parent) = std::path::Path::new(RESOLVED_CONF).parent() {
            let _ = fs::create_dir_all(parent);
        }
        fs::write(RESOLVED_CONF, conf).map_err(|e| format!("Failed to write resolved drop-in: {}", e))?;
        let _ = execute("systemctl", &["reload-or-restart", "systemd-resolved"]);
    }
    Ok(())
}

pub fn clear_dns_config() -> Result<(), String> {
    #[cfg(unix)]
    {
        if !is_privileged() {
            return Ok(());
        }
        if std::path::Path::new(RESOLVED_CONF).exists() {
            let _ = fs::remove_file(RESOLVED_CONF);
            let _ = execute("systemctl", &["reload-or-restart", "systemd-resolved"]);
        }
    }
    Ok(())
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct DnsStatusReport {
    pub is_encrypted: bool,
    pub dns_over_tls: String,
    pub dnssec: String,
    pub active_servers: Vec<String>,
    pub managed_by_postureflow: bool,
}

pub fn get_dns_status() -> DnsStatusReport {
    #[cfg(unix)]
    {
        let managed = std::path::Path::new(RESOLVED_CONF).exists();
        let mut is_encrypted = false;
        let mut dns_over_tls = "no".to_string();
        let mut dnssec = "no".to_string();
        let mut active_servers = Vec::new();

        if let Ok(content) = fs::read_to_string(RESOLVED_CONF) {
            for line in content.lines() {
                let trimmed = line.trim();
                if let Some(rest) = trimmed.strip_prefix("DNS=") {
                    active_servers = rest.split_whitespace().map(|s| s.to_string()).collect();
                } else if let Some(rest) = trimmed.strip_prefix("DNSOverTLS=") {
                    dns_over_tls = rest.to_string();
                    if dns_over_tls == "yes" || dns_over_tls == "opportunistic" {
                        is_encrypted = true;
                    }
                } else if let Some(rest) = trimmed.strip_prefix("DNSSEC=") {
                    dnssec = rest.to_string();
                }
            }
        }

        if active_servers.is_empty() {
            if let Ok(out) = execute("resolvectl", &["status", "--no-pager"]) {
                if out.contains("+DNSOverTLS") || out.contains("DNSOverTLS=yes") {
                    is_encrypted = true;
                    dns_over_tls = "yes".to_string();
                }
                if out.contains("DNSSEC=yes") {
                    dnssec = "yes".to_string();
                }
                for line in out.lines() {
                    if line.contains("DNS Servers:") || line.contains("Current DNS Server:") {
                        if let Some((_, rhs)) = line.split_once(':') {
                            for s in rhs.split_whitespace() {
                                if !active_servers.contains(&s.to_string()) {
                                    active_servers.push(s.to_string());
                                }
                            }
                        }
                    }
                }
            }
        }

        DnsStatusReport {
            is_encrypted,
            dns_over_tls,
            dnssec,
            active_servers,
            managed_by_postureflow: managed,
        }
    }
    #[cfg(windows)]
    {
        DnsStatusReport {
            is_encrypted: false,
            dns_over_tls: "no".to_string(),
            dnssec: "no".to_string(),
            active_servers: Vec::new(),
            managed_by_postureflow: false,
        }
    }
}

pub fn reset_to_defaults() -> Result<(), String> {
    let path = state_file_path();
    let _ = fs::remove_file(&path);

    #[cfg(windows)]
    {
        crate::platform::windows::power::set_windows_idle_timeout(900);
        if !is_privileged() {
            return Ok(());
        }
        crate::platform::windows::firewall::clean_postureflow_firewall_rules();
        let _ = crate::platform::windows::power::apply_windows_power_profile("home");
        let _ = fs::remove_file(STATE_FILE);
        return Ok(());
    }

    #[cfg(unix)]
    {
        // Restore desktop idle lock timeout to Ubuntu/GNOME default (15 minutes = 900 seconds)
        set_desktop_idle_delay(900);

        if !is_privileged() {
            return Ok(());
        }

        let _ = execute("ufw", &["--force", "disable"]);
        let _ = execute("ufw", &["--force", "reset"]);

        let _ = fs::remove_file(STATE_FILE);
        let _ = fs::remove_file(SYSCTL_CONF);
        let _ = fs::remove_file(LIMITS_CONF);
        // Clean up any legacy pre-Ubuntu config files if present from earlier installations
        let _ = fs::remove_file("/etc/popos-security-profile");
        let _ = fs::remove_file("/etc/sysctl.d/99-popos-security.conf");
        let _ = fs::remove_file("/etc/security/limits.d/99-popos-security.conf");

        let _ = execute("sysctl", &["--system"]);

        // Restore platform power profile to Ubuntu factory default ('balanced')
        let _ = apply_power_profile("balanced");

        // Restore battery charge threshold to 100% (unrestricted charging)
        let _ = apply_battery_charge_limit(100);

        // Restore CPU EPP to factory balanced performance
        let _ = apply_cpu_epp("balance_performance");

        // Restore USB authorization to standard auto-authorize
        let _ = apply_usb_lockdown(false);

        // Restore Bluetooth radio to unblocked
        let _ = apply_bluetooth(true);

        // Clear encrypted DNS configuration and restore default resolution
        let _ = clear_dns_config();

        // Restore hardware sensors to unblocked / unmuted
        let _ = apply_camera_blocked(false);
        let _ = apply_microphone_muted(false);
        let _ = apply_location_blocked(false);

        // Restore developer credentials permissions (uncloak ~/.aws/credentials)
        let _ = set_aws_credentials_cloaked(false);

        Ok(())
    }
}

pub fn get_status_report() -> String {
    let profile = get_active_profile();

    #[cfg(windows)]
    {
        format!(
            "Active Profile: {}\nPlatform:       Windows 11\nFirewall:       Windows Defender Firewall\nPower Scheme:   Active via powercfg",
            profile.to_uppercase()
        )
    }

    #[cfg(unix)]
    {
        let ptrace = execute("sysctl", &["-n", "kernel.yama.ptrace_scope"]).unwrap_or_else(|_| "N/A".into());
        let inotify = execute("sysctl", &["-n", "fs.inotify.max_user_watches"]).unwrap_or_else(|_| "N/A".into());
        let map_count = execute("sysctl", &["-n", "vm.max_map_count"]).unwrap_or_else(|_| "N/A".into());
        let ufw_status = execute("ufw", &["status"]).unwrap_or_else(|_| "inactive".into());
        let cpu_epp = get_cpu_epp().unwrap_or_else(|| "N/A".into());
        let usb_lockdown = if is_usb_locked_down() { "ENGAGED (BadUSB Blocked)" } else { "Standard (Auto-authorized)" };
        let bt_status = if is_bluetooth_blocked() { "Blocked / Radio Off" } else { "Active / Unblocked" };
        let dns_status = get_dns_status();
        let dns_summary = if dns_status.is_encrypted {
            format!("🔒 Encrypted (DoT: {}, DNSSEC: {})", dns_status.dns_over_tls, dns_status.dnssec)
        } else if !dns_status.active_servers.is_empty() {
            format!("⚠️ Plaintext ({})", dns_status.active_servers.join(", "))
        } else {
            "System Default (DHCP)".to_string()
        };

        let cam_status = if is_camera_blocked() { "BLOCKED (Privacy Lock)" } else { "Enabled / Active" };
        let mic_status = if is_microphone_muted() { "MUTED (Hardware Lock)" } else { "Active / Unmuted" };

        let cloak_rep = get_credential_cloak_status();
        let cloak_summary = if cloak_rep.aws_cloaked {
            "CLOAKED (000 - Protected)".to_string()
        } else if cloak_rep.aws_credentials_exist {
            "Active (0600 - Developer Access)".to_string()
        } else {
            "No ~/.aws/credentials found".to_string()
        };
        let ssh_summary = if !cloak_rep.ssh_agent_active {
            "Inactive".to_string()
        } else if cloak_rep.ssh_identities_count == 0 {
            "Purged (0 identities in memory)".to_string()
        } else {
            format!("Loaded ({} identities active)", cloak_rep.ssh_identities_count)
        };

        let pulsar = crate::inspector::pulsarkey::detect_pulsarkey();
        let pulsar_summary = if pulsar.installed || pulsar.config_found {
            pulsar.summary
        } else {
            "Not Installed".to_string()
        };

        format!(
            "Active Profile: {}\nCPU EPP Mode:   {}\nUSB Security:   {}\nBluetooth:      {}\nCamera Privacy: {}\nMic Privacy:    {}\nDNS Privacy:    {}\nCredential Cloak:{}\nSSH Agent:      {}\nPulsarKey Auth: {}\nptrace_scope:   {}\ninotify watches:{}\nvm.max_map_count: {}\nUFW Status:\n{}",
            profile.to_uppercase(),
            cpu_epp,
            usb_lockdown,
            bt_status,
            cam_status,
            mic_status,
            dns_summary,
            cloak_summary,
            ssh_summary,
            pulsar_summary,
            ptrace,
            inotify,
            map_count,
            ufw_status
        )
    }
}

pub fn block_port(port: u16, proto: &str) -> Result<(), String> {
    if !is_privileged() {
        return Err("Root/Administrator privileges required to block ports".to_string());
    }
    if port == 0 {
        return Err("Port number cannot be 0".to_string());
    }
    let clean_proto = proto.trim().to_lowercase();
    if clean_proto != "tcp" && clean_proto != "udp" {
        return Err(format!("Invalid protocol '{}': expected 'tcp' or 'udp'", proto));
    }

    #[cfg(windows)]
    {
        let rule_name = format!("PostureFlow-Block-{}", port);
        let _ = Command::new("netsh")
            .args([
                "advfirewall", "firewall", "add", "rule",
                &format!("name={}", rule_name),
                "dir=in", "action=block",
                &format!("protocol={}", clean_proto.to_uppercase()),
                &format!("localport={}", port),
                "enable=yes",
                "description=Blocked via PostureFlow Port Inspector",
            ])
            .output();
        Ok(())
    }

    #[cfg(unix)]
    {
        let rule = format!("{}/{}", port, clean_proto);
        execute("ufw", &["deny", &rule, "comment", "Blocked via PostureFlow Port Inspector"])?;
        let _ = execute("ufw", &["reload"]);
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_dns_status_report_default() {
        let rep = DnsStatusReport::default();
        assert!(!rep.is_encrypted);
        assert_eq!(rep.dns_over_tls, "");
        assert_eq!(rep.dnssec, "");
        assert!(rep.active_servers.is_empty());
        assert!(!rep.managed_by_postureflow);
    }

    #[test]
    fn test_dns_status_report_serialization() {
        let rep = DnsStatusReport {
            is_encrypted: true,
            dns_over_tls: "yes".to_string(),
            dnssec: "yes".to_string(),
            active_servers: vec!["9.9.9.9#dns.quad9.net".to_string()],
            managed_by_postureflow: true,
        };
        let json = serde_json::to_string(&rep).unwrap();
        let deserialized: DnsStatusReport = serde_json::from_str(&json).unwrap();
        assert_eq!(rep, deserialized);
    }

    #[test]
    fn test_credential_cloak_report_serialization() {
        let rep = CredentialCloakReport {
            aws_credentials_exist: true,
            aws_cloaked: true,
            ssh_agent_active: true,
            ssh_identities_count: 2,
            op_cli_available: false,
            bw_cli_available: true,
        };
        let json = serde_json::to_string(&rep).unwrap();
        let deserialized: CredentialCloakReport = serde_json::from_str(&json).unwrap();
        assert_eq!(rep, deserialized);
    }

    #[test]
    fn test_parse_managed_ufw_rule_numbers_preserves_ssh_and_lo() {
        let sample = "\
Status: active

     To                         Action      From
     --                         ------      ----
[ 1] Anywhere on lo             ALLOW IN    Anywhere
[ 2] 22/tcp                     ALLOW IN    Anywhere                   # SSH Anti-Lockout
[ 3] 8080/tcp                   ALLOW IN    Anywhere                   # PostureFlow: Dev Web
[ 4] Anywhere on docker0        ALLOW IN    Anywhere                   # PostureFlow Profile Interface
[ 5] 53/udp                     DENY OUT    Anywhere                   # PostureFlow Anti-DNS-Leak
[ 6] 443/tcp                    ALLOW IN    Anywhere                   # User Custom HTTPS
";
        let nums = parse_managed_ufw_rule_numbers(sample);
        // Must delete in descending order and preserve lo (1), SSH (2), and user rule (6)
        assert_eq!(nums, vec![5, 4, 3]);
    }

    #[test]
    fn test_power_profile_normalization_for_ubuntu_ppd() {
        assert_eq!(normalize_power_profile_for_ppd("battery"), "power-saver");
        assert_eq!(normalize_power_profile_for_ppd("power-saver"), "power-saver");
        assert_eq!(normalize_power_profile_for_ppd("POWER_SAVER"), "power-saver");
        assert_eq!(normalize_power_profile_for_ppd("balanced"), "balanced");
        assert_eq!(normalize_power_profile_for_ppd("performance"), "performance");

        assert_eq!(normalize_power_profile_for_system76("power-saver"), "battery");
        assert_eq!(normalize_power_profile_for_system76("battery"), "battery");
        assert_eq!(normalize_power_profile_for_system76("balanced"), "balanced");
        assert_eq!(normalize_power_profile_for_system76("performance"), "performance");
    }
}


