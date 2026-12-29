use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

pub const HONEYPOT_INCIDENTS_PATH: &str = "/run/postureflow_honeypot_incidents.json";
pub const HONEYPOT_FALLBACK_PATH: &str = "/tmp/postureflow_honeypot_incidents.json";

static INCIDENT_FILE_LOCK: OnceLock<Mutex<()>> = OnceLock::new();

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HoneypotIncident {
    pub timestamp: u64,
    pub source_ip: String,
    pub trap_port: u16,
    pub blocked: bool,
    pub description: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HoneypotConfig {
    #[serde(default = "default_false")]
    pub enabled: bool,
    #[serde(default = "default_trap_ports")]
    pub trap_ports: Vec<u16>,
    #[serde(default = "default_true")]
    pub auto_block_offender: bool,
    #[serde(default = "default_true")]
    pub notify_on_intrusion: bool,
}

fn default_false() -> bool {
    false
}

fn default_true() -> bool {
    true
}

fn default_trap_ports() -> Vec<u16> {
    vec![2222, 8080, 4450]
}

impl Default for HoneypotConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            trap_ports: default_trap_ports(),
            auto_block_offender: true,
            notify_on_intrusion: true,
        }
    }
}

/// Resolves the honeypot incidents file path safely, avoiding `/tmp` when running as root.
pub fn get_incidents_file_path() -> PathBuf {
    if std::path::Path::new("/run").is_dir() && crate::system::is_privileged() {
        return PathBuf::from(HONEYPOT_INCIDENTS_PATH);
    }
    if std::path::Path::new(HONEYPOT_INCIDENTS_PATH).exists() {
        return PathBuf::from(HONEYPOT_INCIDENTS_PATH);
    }
    if let Ok(dir) = std::env::var("XDG_RUNTIME_DIR") {
        let p = PathBuf::from(dir);
        if p.is_dir() {
            return p.join("postureflow_honeypot_incidents.json");
        }
    }
    if crate::system::is_privileged() {
        PathBuf::from(HONEYPOT_INCIDENTS_PATH)
    } else {
        PathBuf::from(HONEYPOT_FALLBACK_PATH)
    }
}

/// Load recent honeypot intrusion incidents
pub fn load_recent_incidents() -> Vec<HoneypotIncident> {
    let path = get_incidents_file_path();
    if let Ok(data) = fs::read_to_string(&path) {
        if let Ok(list) = serde_json::from_str::<Vec<HoneypotIncident>>(&data) {
            return list;
        }
    }
    Vec::new()
}

/// Record a detected intrusion incident atomically with mutual exclusion across tasks.
pub fn record_incident(incident: HoneypotIncident) {
    let lock = INCIDENT_FILE_LOCK.get_or_init(|| Mutex::new(()));
    let _guard = lock.lock().unwrap_or_else(|e| e.into_inner());

    let path = get_incidents_file_path();
    let mut incidents = fs::read_to_string(&path)
        .ok()
        .and_then(|d| serde_json::from_str::<Vec<HoneypotIncident>>(&d).ok())
        .unwrap_or_default();

    incidents.push(incident);

    // Keep the most recent 100 incidents
    if incidents.len() > 100 {
        let excess = incidents.len() - 100;
        incidents.drain(0..excess);
    }

    if let Ok(json) = serde_json::to_string_pretty(&incidents) {
        let tmp_path = path.with_extension("json.tmp");
        if fs::write(&tmp_path, &json).is_ok() {
            if fs::rename(&tmp_path, &path).is_err() {
                let _ = fs::remove_file(&tmp_path);
                let _ = fs::write(&path, json);
            }
        }
    }
}

/// Start an async TCP honeypot trap listener on a specific port.
/// Offloads blocking firewall, notification, and disk writes to `spawn_blocking`
/// and deduplicates blocked offender IPs to avoid flooding UFW.
pub async fn run_port_trap_listener(
    port: u16,
    auto_block: bool,
    notify: bool,
    shutdown: Arc<AtomicBool>,
) {
    let bind_addr = format!("0.0.0.0:{}", port);
    let listener = match tokio::net::TcpListener::bind(&bind_addr).await {
        Ok(l) => {
            println!("[+] 🪤 Decoy Honeypot Trap listening on TCP port {}", port);
            l
        }
        Err(e) => {
            eprintln!("[-] Could not bind honeypot trap to {}: {}", bind_addr, e);
            return;
        }
    };

    let mut already_blocked_ips: HashSet<String> = HashSet::new();

    while !shutdown.load(Ordering::Relaxed) {
        tokio::select! {
            accept_result = listener.accept() => {
                if let Ok((_stream, peer_addr)) = accept_result {
                    let ip = peer_addr.ip();
                    // Ignore all loopback addresses (127.0.0.0/8, ::1, and IPv4-mapped loopback)
                    let is_mapped_loopback = match ip {
                        std::net::IpAddr::V6(v6) => v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback()),
                        std::net::IpAddr::V4(_) => false,
                    };
                    if ip.is_loopback() || ip.is_unspecified() || is_mapped_loopback {
                        continue;
                    }

                    let peer_ip = ip.to_string();
                    let now = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
                    let should_block = auto_block && !already_blocked_ips.contains(&peer_ip);
                    if should_block {
                        already_blocked_ips.insert(peer_ip.clone());
                    }

                    println!(
                        "[!] ⚠️ HONEYPOT INTRUSION: Rogue scan detected from {} on decoy port {}",
                        peer_ip, port
                    );

                    // Offload blocking UFW, notify-send, and atomic JSON write off the Tokio worker
                    let peer_ip_bg = peer_ip.clone();
                    tokio::task::spawn_blocking(move || {
                        let mut blocked = !should_block && auto_block;
                        if should_block {
                            if let Err(e) = crate::system::block_offender_ip(&peer_ip_bg) {
                                eprintln!("[-] Failed to block offender IP {}: {}", peer_ip_bg, e);
                            } else {
                                println!("[✔] Automatically blocked offender IP {} via firewall", peer_ip_bg);
                                blocked = true;
                            }
                        }

                        if notify {
                            let _ = crate::system::execute(
                                "notify-send",
                                &[
                                    "-u",
                                    "critical",
                                    "PostureFlow Honeypot Trap",
                                    &format!(
                                        "⚠️ Port scan intrusion detected from IP {}\nTargeting trap port {}\nAction: {}",
                                        peer_ip_bg,
                                        port,
                                        if blocked { "Firewall Blocked" } else { "Logged" }
                                    ),
                                ],
                            );
                        }

                        let incident = HoneypotIncident {
                            timestamp: now,
                            source_ip: peer_ip_bg,
                            trap_port: port,
                            blocked,
                            description: format!("Connection attempt to decoy honeypot trap port {}", port),
                        };

                        record_incident(incident);
                    });
                }
            }
            _ = tokio::time::sleep(tokio::time::Duration::from_millis(500)) => {
                if shutdown.load(Ordering::Relaxed) {
                    break;
                }
            }
        }
    }

    println!("[*] Honeypot listener on port {} shut down cleanly", port);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_honeypot_default_config() {
        let cfg = HoneypotConfig::default();
        assert!(!cfg.enabled);
        assert_eq!(cfg.trap_ports, vec![2222, 8080, 4450]);
        assert!(cfg.auto_block_offender);
        assert!(cfg.notify_on_intrusion);
    }

    #[test]
    fn test_incident_serialization() {
        let incident = HoneypotIncident {
            timestamp: 1726000000,
            source_ip: "192.168.1.99".to_string(),
            trap_port: 8080,
            blocked: true,
            description: "Test probe".to_string(),
        };

        let json = serde_json::to_string(&incident).unwrap();
        let deserialized: HoneypotIncident = serde_json::from_str(&json).unwrap();
        assert_eq!(incident, deserialized);
    }
}
