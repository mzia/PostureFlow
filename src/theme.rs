use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

pub const SYSTEM_THEME_CONFIG: &str = "/etc/postureflow/theme.toml";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProfileTheme {
    pub display_name: String,
    pub accent_hex: String,
    pub wallpaper_path: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DynamicThemeConfig {
    #[serde(default = "default_true")]
    pub enabled: bool,
    #[serde(default = "default_true")]
    pub apply_accent: bool,
    #[serde(default = "default_true")]
    pub apply_wallpaper: bool,
    #[serde(default = "default_themes")]
    pub themes: HashMap<String, ProfileTheme>,
}

fn default_true() -> bool {
    true
}

fn default_themes() -> HashMap<String, ProfileTheme> {
    let mut map = HashMap::new();

    map.insert(
        "home".to_string(),
        ProfileTheme {
            display_name: "Warm Amber Sunset".to_string(),
            accent_hex: "#FF8C00FF".to_string(),
            wallpaper_path: String::new(),
        },
    );

    map.insert(
        "work".to_string(),
        ProfileTheme {
            display_name: "Focused Corporate Cyan".to_string(),
            accent_hex: "#48B9C7FF".to_string(),
            wallpaper_path: String::new(),
        },
    );

    map.insert(
        "dev".to_string(),
        ProfileTheme {
            display_name: "Matrix Hacker Emerald".to_string(),
            accent_hex: "#26AC72FF".to_string(),
            wallpaper_path: String::new(),
        },
    );

    map.insert(
        "travel".to_string(),
        ProfileTheme {
            display_name: "Stealth Crimson Lockdown".to_string(),
            accent_hex: "#FF5555FF".to_string(),
            wallpaper_path: String::new(),
        },
    );

    map
}

impl Default for DynamicThemeConfig {
    fn default() -> Self {
        Self {
            enabled: true,
            apply_accent: true,
            apply_wallpaper: true,
            themes: default_themes(),
        }
    }
}

impl DynamicThemeConfig {
    pub fn to_toml(&self) -> Result<String, toml::ser::Error> {
        toml::to_string_pretty(self)
    }

    pub fn from_toml(content: &str) -> Result<Self, toml::de::Error> {
        toml::from_str(content)
    }
}

pub fn user_theme_config_path() -> PathBuf {
    let home = std::env::var("HOME").unwrap_or_else(|_| ".".to_string());
    PathBuf::from(home).join(".config/postureflow/theme.toml")
}

pub fn load_theme_config() -> DynamicThemeConfig {
    let user_path = user_theme_config_path();
    if user_path.exists() {
        if let Ok(content) = fs::read_to_string(&user_path) {
            if let Ok(cfg) = DynamicThemeConfig::from_toml(&content) {
                return cfg;
            }
        }
    }

    let sys_path = Path::new(SYSTEM_THEME_CONFIG);
    if sys_path.exists() {
        if let Ok(content) = fs::read_to_string(sys_path) {
            if let Ok(cfg) = DynamicThemeConfig::from_toml(&content) {
                return cfg;
            }
        }
    }

    DynamicThemeConfig::default()
}

pub fn save_theme_config(config: &DynamicThemeConfig, privileged: bool) -> Result<(), String> {
    let toml = config.to_toml().map_err(|e| format!("Serialization error: {}", e))?;

    let path = if privileged {
        PathBuf::from(SYSTEM_THEME_CONFIG)
    } else {
        user_theme_config_path()
    };

    if let Some(parent) = path.parent() {
        let _ = fs::create_dir_all(parent);
    }

    fs::write(&path, toml).map_err(|e| format!("Failed to write {:?}: {}", path, e))?;
    Ok(())
}

/// Maps a `#RRGGBB[AA]` hex accent color to the closest native Ubuntu / GNOME 47+
/// `org.gnome.desktop.interface accent-color` enum value and corresponding Ubuntu Yaru variant.
pub fn map_hex_to_gnome_accent(accent_hex: &str) -> (&'static str, &'static str) {
    let cleaned = accent_hex.trim().trim_start_matches('#');
    if cleaned.len() >= 6 {
        if let (Ok(r), Ok(g), Ok(b)) = (
            u8::from_str_radix(&cleaned[0..2], 16),
            u8::from_str_radix(&cleaned[2..4], 16),
            u8::from_str_radix(&cleaned[4..6], 16),
        ) {
            // Simple dominant-channel / hue bucket mapping to GNOME 47+ accent-color names:
            // blue, teal, green, yellow, orange, red, pink, purple, slate
            let max_c = r.max(g).max(b);
            let min_c = r.min(g).min(b);
            if max_c.saturating_sub(min_c) < 25 {
                return ("slate", "dark");
            }
            if r >= g && r >= b {
                if g > 180 && b < 100 {
                    return ("yellow", "bark");
                } else if g >= 110 && b < 100 {
                    return ("orange", "bark");
                } else if b >= 140 {
                    return ("pink", "magenta");
                } else {
                    return ("red", "red");
                }
            } else if g >= r && g >= b {
                if b >= 150 {
                    return ("teal", "prussiangreen");
                } else {
                    return ("green", "sage");
                }
            } else if r >= 130 {
                return ("purple", "purple");
            } else if g >= 150 {
                return ("teal", "prussiangreen");
            } else {
                return ("blue", "blue");
            }
        }
    }
    ("blue", "blue")
}

/// Runs `gsettings` targeting the active desktop user's session bus when invoked under `sudo`,
/// or directly when invoked from the user's desktop session (e.g., `postureflow-applet` / GUI).
fn run_gsettings(args: &[&str]) -> Option<std::process::Output> {
    #[cfg(unix)]
    {
        if let Ok(user) = std::env::var("SUDO_USER") {
            if let Ok(id_out) = Command::new("id").args(["-u", &user]).output() {
                if id_out.status.success() {
                    let uid = String::from_utf8_lossy(&id_out.stdout).trim().to_string();
                    if !uid.is_empty() {
                        let bus = format!("DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/{}/bus", uid);
                        let mut cmd_args: Vec<&str> = vec!["-u", &user, &bus, "gsettings"];
                        cmd_args.extend_from_slice(args);
                        return Command::new("sudo").args(&cmd_args).output().ok();
                    }
                }
            }
        }
    }
    Command::new("gsettings").args(args).output().ok()
}

/// Apply posture-aware ambient theme (accent + wallpaper) to Ubuntu / GNOME desktop
pub fn apply_posture_theme(profile_id: &str) -> Result<(), String> {
    let config = load_theme_config();
    if !config.enabled {
        return Ok(());
    }

    if let Some(theme) = config.themes.get(profile_id) {
        println!(
            "[+] 🎨 Applying dynamic posture theme for [{}]: {}",
            profile_id.to_uppercase(),
            theme.display_name
        );

        if config.apply_accent {
            apply_gnome_accent(&theme.accent_hex);
        }

        if config.apply_wallpaper
            && !theme.wallpaper_path.is_empty()
            && Path::new(&theme.wallpaper_path).exists()
        {
            apply_gnome_wallpaper(&theme.wallpaper_path);
        }
    }

    Ok(())
}

/// Applies Ubuntu / GNOME accent color:
/// 1. Prefers native GNOME 47+ / Ubuntu 24.10+ `org.gnome.desktop.interface accent-color`.
/// 2. Falls back to matching Yaru GTK theme variant on Ubuntu 22.04 / 24.04 LTS ONLY when
///    the user is already on a Yaru theme and the target theme exists in `/usr/share/themes`.
fn apply_gnome_accent(accent_hex: &str) {
    let (gnome_accent, yaru_variant) = map_hex_to_gnome_accent(accent_hex);

    if let Some(out) = run_gsettings(&[
        "set",
        "org.gnome.desktop.interface",
        "accent-color",
        gnome_accent,
    ]) {
        if out.status.success() {
            return;
        }
    }

    // Fallback for Ubuntu 24.04 LTS (GNOME 46) Yaru themes
    if let Some(out) = run_gsettings(&["get", "org.gnome.desktop.interface", "gtk-theme"]) {
        if out.status.success() {
            let current = String::from_utf8_lossy(&out.stdout)
                .trim()
                .trim_matches('\'')
                .to_string();
            if current.starts_with("Yaru") {
                let is_dark = current.ends_with("-dark");
                let candidate = if yaru_variant == "dark" {
                    if is_dark { "Yaru-dark".to_string() } else { "Yaru".to_string() }
                } else if is_dark {
                    format!("Yaru-{}-dark", yaru_variant)
                } else {
                    format!("Yaru-{}", yaru_variant)
                };
                if Path::new("/usr/share/themes").join(&candidate).exists() {
                    let _ = run_gsettings(&[
                        "set",
                        "org.gnome.desktop.interface",
                        "gtk-theme",
                        &candidate,
                    ]);
                }
            }
        }
    }
}

fn apply_gnome_wallpaper(wallpaper_path: &str) {
    let uri = format!("file://{}", wallpaper_path);
    let _ = run_gsettings(&["set", "org.gnome.desktop.background", "picture-uri-dark", &uri]);
    let _ = run_gsettings(&["set", "org.gnome.desktop.background", "picture-uri", &uri]);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_default_theme_config() {
        let cfg = DynamicThemeConfig::default();
        assert!(cfg.enabled);
        assert!(cfg.themes.contains_key("home"));
        assert!(cfg.themes.contains_key("work"));
        assert!(cfg.themes.contains_key("dev"));
        assert!(cfg.themes.contains_key("travel"));
    }

    #[test]
    fn test_theme_toml_roundtrip() {
        let cfg = DynamicThemeConfig::default();
        let toml = cfg.to_toml().unwrap();
        let loaded = DynamicThemeConfig::from_toml(&toml).unwrap();
        assert_eq!(cfg, loaded);
    }

    #[test]
    fn test_gnome_accent_mapping() {
        assert_eq!(map_hex_to_gnome_accent("#FF8C00FF").0, "orange");
        assert_eq!(map_hex_to_gnome_accent("#48B9C7FF").0, "teal");
        assert_eq!(map_hex_to_gnome_accent("#26AC72FF").0, "green");
        assert_eq!(map_hex_to_gnome_accent("#FF5555FF").0, "red");
        assert_eq!(map_hex_to_gnome_accent("#3B82F6FF").0, "blue");
    }
}
