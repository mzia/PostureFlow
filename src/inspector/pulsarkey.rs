use serde::{Deserialize, Serialize};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PulsarKeyStatus {
    pub installed: bool,
    pub config_found: bool,
    pub profile: Option<String>,
    pub autolock: bool,
    pub sentinel_running: bool,
    pub applet_running: bool,
    pub sudo_pam_enforced: bool,
    pub greeter_pam_enforced: bool,
    pub polkit_pam_enforced: bool,
    pub registered_tokens_count: usize,
    pub has_user_verification: bool,
    pub fido2_ssh_keys: Vec<String>,
    pub summary: String,
}

impl Default for PulsarKeyStatus {
    fn default() -> Self {
        Self {
            installed: false,
            config_found: false,
            profile: None,
            autolock: false,
            sentinel_running: false,
            applet_running: false,
            sudo_pam_enforced: false,
            greeter_pam_enforced: false,
            polkit_pam_enforced: false,
            registered_tokens_count: 0,
            has_user_verification: false,
            fido2_ssh_keys: Vec::new(),
            summary: "Not Detected".to_string(),
        }
    }
}

#[derive(Deserialize)]
struct RawPulsarConfig {
    autolock: Option<bool>,
    profile: Option<String>,
}

/// Safely resolves the invoking user's home directory, prioritizing `SUDO_USER` when running as root.
fn resolve_target_user_home() -> PathBuf {
    #[cfg(unix)]
    let is_root = unsafe { libc::geteuid() == 0 };
    #[cfg(not(unix))]
    let is_root = false;

    if is_root {
        if let Ok(sudo_user) = std::env::var("SUDO_USER") {
            if !sudo_user.is_empty()
                && sudo_user != "root"
                && crate::inspector::updater::is_valid_username(&sudo_user)
            {
                #[cfg(target_os = "linux")]
                if let Ok(out) = Command::new("getent").args(["passwd", &sudo_user]).output() {
                    if out.status.success() {
                        let line = String::from_utf8_lossy(&out.stdout);
                        if let Some(home) = line.trim().split(':').nth(5) {
                            if !home.is_empty() {
                                return PathBuf::from(home);
                            }
                        }
                    }
                }

                #[cfg(target_os = "macos")]
                if let Ok(out) = Command::new("dscl")
                    .args([".", "-read", &format!("/Users/{}", sudo_user), "NFSHomeDirectory"])
                    .output()
                {
                    if out.status.success() {
                        let text = String::from_utf8_lossy(&out.stdout);
                        if let Some(home) = text.split_whitespace().nth(1) {
                            if !home.is_empty() {
                                return PathBuf::from(home);
                            }
                        }
                    }
                }

                for base in ["/home", "/Users"] {
                    let candidate = Path::new(base).join(&sudo_user);
                    if candidate.is_dir() {
                        return candidate;
                    }
                }
            }
        }
    }

    if let Ok(home) = std::env::var("HOME") {
        if !home.is_empty() {
            return PathBuf::from(home);
        }
    }

    PathBuf::from("/root")
}

/// Resolves user configuration path for PulsarKey (~/.config/pulsarkey/config.json)
pub fn get_pulsarkey_config_path() -> PathBuf {
    resolve_target_user_home().join(".config/pulsarkey/config.json")
}

/// Matches a raw `/proc/<pid>/cmdline` buffer (NUL-separated argv) against target patterns.
pub fn cmdline_matches_target(raw_cmdline: &[u8], pattern: &str) -> bool {
    let normalized = String::from_utf8_lossy(raw_cmdline).replace('\0', " ");
    normalized.contains(pattern)
}

/// Detects whether PulsarKey sentinel and applet processes are running in a single `/proc` pass.
fn detect_pulsarkey_processes() -> (bool, bool) {
    let mut sentinel_running = false;
    let mut applet_running = false;

    #[cfg(unix)]
    {
        let proc_path = Path::new("/proc");
        if proc_path.is_dir() {
            if let Ok(entries) = fs::read_dir(proc_path) {
                for entry in entries.flatten() {
                    let fname = entry.file_name();
                    let Some(name_str) = fname.to_str() else {
                        continue;
                    };
                    // Only inspect numeric PID directories
                    if !name_str.bytes().all(|b| b.is_ascii_digit()) {
                        continue;
                    }

                    let path = entry.path();
                    if let Ok(comm) = fs::read_to_string(path.join("comm")) {
                        let c = comm.trim();
                        if c.contains("pulsarkey-sentinel") {
                            sentinel_running = true;
                        }
                        if c.contains("pulsarkey-applet") {
                            applet_running = true;
                        }
                    }

                    if (!sentinel_running || !applet_running)
                        && path.join("cmdline").is_file()
                    {
                        if let Ok(raw_cmd) = fs::read(path.join("cmdline")) {
                            if !sentinel_running
                                && (cmdline_matches_target(&raw_cmd, "pulsarkey-sentinel")
                                    || cmdline_matches_target(&raw_cmd, "pulsarkey sentinel"))
                            {
                                sentinel_running = true;
                            }
                            if !applet_running
                                && (cmdline_matches_target(&raw_cmd, "pulsarkey-applet")
                                    || cmdline_matches_target(&raw_cmd, "pulsarkey applet"))
                            {
                                applet_running = true;
                            }
                        }
                    }

                    if sentinel_running && applet_running {
                        break;
                    }
                }
            }
            return (sentinel_running, applet_running);
        }

        // Non-procfs Unix (e.g. macOS): fallback to pgrep
        let check_pgrep = |pat: &str| {
            Command::new("pgrep")
                .arg("-f")
                .arg(pat)
                .output()
                .map(|o| o.status.success() && !o.stdout.is_empty())
                .unwrap_or(false)
        };
        sentinel_running = check_pgrep("pulsarkey-sentinel") || check_pgrep("pulsarkey sentinel");
        applet_running = check_pgrep("pulsarkey-applet") || check_pgrep("pulsarkey applet");
    }

    (sentinel_running, applet_running)
}

/// Check if a PAM configuration file enforces pam_u2f.so
fn check_pam_file(path: &str) -> bool {
    if let Ok(content) = fs::read_to_string(path) {
        content.lines().any(|l| {
            let trimmed = l.trim();
            !trimmed.starts_with('#') && trimmed.contains("pam_u2f.so")
        })
    } else {
        false
    }
}

/// Parse /etc/yubico/u2f_keys for enrolled tokens and user verification flags
pub fn parse_u2f_mapping_content(content: &str) -> (usize, bool) {
    let mut count = 0;
    let mut has_uv = false;
    for line in content.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        // Each entry is user:token1:token2...
        for token_seg in trimmed.split(':').skip(1) {
            let seg = token_seg.trim();
            if seg.is_empty() {
                continue;
            }
            count += 1;
            if seg.contains("+verification") {
                has_uv = true;
            }
        }
    }
    (count, has_uv)
}

/// Inspect /etc/yubico/u2f_keys
fn check_enrolled_tokens() -> (usize, bool) {
    let mapping_path = Path::new("/etc/yubico/u2f_keys");
    if let Ok(content) = fs::read_to_string(mapping_path) {
        parse_u2f_mapping_content(&content)
    } else {
        (0, false)
    }
}

/// Inspect user's ~/.ssh directory for FIDO2 hardware-backed resident and non-resident keys (_sk)
fn check_fido2_ssh_keys() -> Vec<String> {
    let mut found = Vec::new();
    let ssh_dir = resolve_target_user_home().join(".ssh");
    if let Ok(entries) = fs::read_dir(ssh_dir) {
        for entry in entries.flatten() {
            let fname = entry.file_name().to_string_lossy().to_string();
            if fname.contains("_sk") && !fname.ends_with(".pub") {
                found.push(fname);
            }
        }
    }
    found.sort();
    found
}

/// Detect full PulsarKey installation, configuration, PAM, and Sentinel state
pub fn detect_pulsarkey() -> PulsarKeyStatus {
    let config_path = get_pulsarkey_config_path();
    let config_found = config_path.exists();

    let mut autolock = false;
    let mut profile = None;

    if config_found {
        if let Ok(content) = fs::read_to_string(&config_path) {
            if let Ok(parsed) = serde_json::from_str::<RawPulsarConfig>(&content) {
                autolock = parsed.autolock.unwrap_or(true);
                profile = parsed.profile;
            }
        }
    }

    // Single-pass process check
    let (sentinel_running, applet_running) = detect_pulsarkey_processes();

    // PAM checks
    #[cfg(target_os = "macos")]
    let sudo_pam_enforced = check_pam_file("/etc/pam.d/sudo_local") || check_pam_file("/etc/pam.d/sudo");
    #[cfg(not(target_os = "macos"))]
    let sudo_pam_enforced = check_pam_file("/etc/pam.d/sudo");

    #[cfg(target_os = "macos")]
    let greeter_pam_enforced = check_pam_file("/etc/pam.d/screensaver");
    #[cfg(not(target_os = "macos"))]
    let greeter_pam_enforced = check_pam_file("/etc/pam.d/cosmic-greeter") || check_pam_file("/etc/pam.d/gdm-password");

    #[cfg(target_os = "macos")]
    let polkit_pam_enforced = check_pam_file("/etc/pam.d/authorization");
    #[cfg(not(target_os = "macos"))]
    let polkit_pam_enforced = check_pam_file("/etc/pam.d/polkit-1");

    // Enrolled tokens & FIDO2 SSH
    let (registered_tokens_count, has_user_verification) = check_enrolled_tokens();
    let fido2_ssh_keys = check_fido2_ssh_keys();

    // Binary / installation check
    let binary_exists = Path::new("/usr/bin/pulsarkey").exists()
        || Path::new("/usr/local/bin/pulsarkey").exists()
        || Path::new("/usr/bin/cosmic-fido2").exists()
        || Command::new("which")
            .arg("pulsarkey")
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false);

    let installed = binary_exists
        || config_found
        || (registered_tokens_count > 0)
        || sudo_pam_enforced
        || sentinel_running
        || applet_running;

    let summary = if !installed && !config_found {
        "Not Installed".to_string()
    } else {
        let prof_str = match profile.as_deref() {
            Some("lockdown") => "Lockdown (Mandatory)",
            Some("fortress") => "Fortress (2FA)",
            Some("convenience") => "Convenience (1FA)",
            Some(other) => other,
            None => "Configured",
        };

        let sentinel_tag = if sentinel_running {
            "Sentinel: Armed"
        } else if autolock {
            "Sentinel: Standby"
        } else {
            "Sentinel: Off"
        };

        format!("{} • {}", prof_str, sentinel_tag)
    };

    PulsarKeyStatus {
        installed,
        config_found,
        profile,
        autolock,
        sentinel_running,
        applet_running,
        sudo_pam_enforced,
        greeter_pam_enforced,
        polkit_pam_enforced,
        registered_tokens_count,
        has_user_verification,
        fido2_ssh_keys,
        summary,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_pulsarkey_default_status() {
        let status = PulsarKeyStatus::default();
        assert!(!status.installed);
        assert_eq!(status.summary, "Not Detected");
        assert_eq!(status.registered_tokens_count, 0);
    }

    #[test]
    fn test_parse_u2f_mapping_content() {
        let mapping = "mzia:token_handle_abc,pubkey1:token_handle_def,pubkey2+verification\n# comment\n";
        let (count, has_uv) = parse_u2f_mapping_content(mapping);
        assert_eq!(count, 2);
        assert!(has_uv);
    }

    #[test]
    fn test_parse_u2f_ignores_empty_segments() {
        let mapping = "mzia:\nuser2::token_handle_1,pk1:\n";
        let (count, has_uv) = parse_u2f_mapping_content(mapping);
        assert_eq!(count, 1);
        assert!(!has_uv);
    }

    #[test]
    fn test_cmdline_nul_delimiter_matching() {
        let raw = b"/usr/bin/pulsarkey\0sentinel\0--daemon\0";
        assert!(cmdline_matches_target(raw, "pulsarkey sentinel"));
        assert!(!cmdline_matches_target(raw, "pulsarkey applet"));
    }

    #[test]
    fn test_raw_config_parsing() {
        let json = r#"{"autolock": true, "profile": "fortress"}"#;
        let parsed: RawPulsarConfig = serde_json::from_str(json).unwrap();
        assert_eq!(parsed.autolock, Some(true));
        assert_eq!(parsed.profile.as_deref(), Some("fortress"));
    }

    #[test]
    fn test_pulsarkey_serialization_roundtrip() {
        let status = PulsarKeyStatus {
            installed: true,
            config_found: true,
            profile: Some("lockdown".to_string()),
            autolock: true,
            sentinel_running: true,
            applet_running: false,
            sudo_pam_enforced: true,
            greeter_pam_enforced: true,
            polkit_pam_enforced: true,
            registered_tokens_count: 2,
            has_user_verification: true,
            fido2_ssh_keys: vec!["id_ed25519_sk".to_string()],
            summary: "Lockdown (Mandatory) • Sentinel: Armed".to_string(),
        };

        let serialized = serde_json::to_string(&status).unwrap();
        let deserialized: PulsarKeyStatus = serde_json::from_str(&serialized).unwrap();
        assert_eq!(status, deserialized);
    }

    #[test]
    fn test_empty_u2f_mapping() {
        let (count, has_uv) = parse_u2f_mapping_content("");
        assert_eq!(count, 0);
        assert!(!has_uv);

        let (count, has_uv) = parse_u2f_mapping_content("# Just comments\n# Another comment\n");
        assert_eq!(count, 0);
        assert!(!has_uv);
    }

    #[test]
    fn test_summary_formatting() {
        let mut status = PulsarKeyStatus::default();
        assert_eq!(status.summary, "Not Detected");

        status.installed = true;
        status.profile = Some("fortress".to_string());
        status.sentinel_running = true;
        assert_eq!(status.profile.as_deref(), Some("fortress"));
    }
}
