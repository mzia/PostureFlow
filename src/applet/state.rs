use std::sync::Arc;
use tokio::sync::RwLock;
use crate::profile::Profile;

/// Cached telemetry snapshot refreshed off the D-Bus/Tokio executor so
/// `StatusNotifierItem::tool_tip` and `DbusMenu::get_layout` never spawn blocking subprocesses.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MenuTelemetrySnapshot {
    pub score_total: u32,
    pub score_grade: String,
    pub pulsar_visible: bool,
    pub pulsar_summary: String,
    pub autoflow_enabled: bool,
    pub autoflow_label: String,
    pub triggers_enabled: bool,
    pub triggers_label: String,
    pub schedule_enabled: bool,
    pub schedule_label: String,
}

impl Default for MenuTelemetrySnapshot {
    fn default() -> Self {
        Self {
            score_total: 0,
            score_grade: "...".to_string(),
            pulsar_visible: false,
            pulsar_summary: String::new(),
            autoflow_enabled: false,
            autoflow_label: "⚡ Auto-Flow: Loading...".to_string(),
            triggers_enabled: false,
            triggers_label: "🎮 App Triggers: Loading...".to_string(),
            schedule_enabled: false,
            schedule_label: "🕒 Schedule: Loading...".to_string(),
        }
    }
}

impl MenuTelemetrySnapshot {
    /// Collects live telemetry synchronously (intended to be called inside `spawn_blocking`).
    pub fn collect() -> Self {
        let score = crate::inspector::PostureScoreReport::compute();

        // Reuse PulsarKey status already computed by PostureScoreReport instead of scanning twice
        let (pulsar_visible, pulsar_summary) = if let Some(ref p) = score.pulsarkey_status {
            (p.installed || p.config_found, p.summary.clone())
        } else {
            let p = crate::inspector::pulsarkey::detect_pulsarkey();
            (p.installed || p.config_found, p.summary)
        };

        let autoflow_cfg = crate::autoflow::load_autoflow_config();
        let autoflow_label = if autoflow_cfg.enabled {
            let net = crate::autoflow::detect_active_networks();
            format!(
                "⚡ Auto-Flow: ACTIVE (SSID: {})",
                net.current_ssid.as_deref().unwrap_or(&net.primary_type)
            )
        } else {
            "⚡ Auto-Flow: DISABLED (Click to Enable)".to_string()
        };

        let triggers_cfg = crate::triggers::load_triggers_config();
        let triggers_label = if !triggers_cfg.enabled {
            "🎮 App Triggers: DISABLED (Click to Enable)".to_string()
        } else if let Some(m) = crate::triggers::evaluate_triggers_fast(&triggers_cfg) {
            format!("🎮 App Trigger: ACTIVE [{}]", m.rule_name)
        } else {
            "🎮 App Triggers: ACTIVE (Watching Processes)".to_string()
        };

        let sched_cfg = crate::schedule::load_schedule_config();
        let schedule_label = if !sched_cfg.enabled {
            "🕒 Schedule: DISABLED (Click to Enable)".to_string()
        } else {
            let now = crate::schedule::get_current_local_time();
            let battery = crate::schedule::get_battery_status();
            let decision = crate::schedule::evaluate_schedule(&sched_cfg, &now, &battery);
            if let Some(crate::schedule::ScheduleDecision::BatteryEmergency {
                battery_percent,
                ref target_profile,
                ..
            }) = decision
            {
                format!(
                    "🔋 Battery Critical ({}%): EMERGENCY [{}]",
                    battery_percent,
                    target_profile.to_uppercase()
                )
            } else if let Some(crate::schedule::ScheduleDecision::ScheduledShift {
                ref rule_name,
                ref target_profile,
                ..
            }) = decision
            {
                format!(
                    "🕒 Schedule: ACTIVE [{} ➔ {}]",
                    rule_name,
                    target_profile.to_uppercase()
                )
            } else {
                let bat_str = battery
                    .capacity_percent
                    .map(|c| format!("{}%", c))
                    .unwrap_or_else(|| "N/A".to_string());
                format!(
                    "🕒 Schedule: ACTIVE ({:02}:{:02}, Bat: {})",
                    now.hour, now.minute, bat_str
                )
            }
        };

        Self {
            score_total: score.total_score,
            score_grade: score.letter_grade,
            pulsar_visible,
            pulsar_summary,
            autoflow_enabled: autoflow_cfg.enabled,
            autoflow_label,
            triggers_enabled: triggers_cfg.enabled,
            triggers_label,
            schedule_enabled: sched_cfg.enabled,
            schedule_label,
        }
    }
}

#[derive(Debug, Clone)]
pub struct AppState {
    pub active_profile: Profile,
    pub menu_revision: u32,
    pub cached_status: Option<String>,
    pub telemetry: MenuTelemetrySnapshot,
}

impl AppState {
    pub fn new(initial_profile: Profile) -> Self {
        Self {
            active_profile: initial_profile,
            menu_revision: 1,
            cached_status: None,
            telemetry: MenuTelemetrySnapshot::default(),
        }
    }

    pub fn set_profile(&mut self, profile: Profile) -> bool {
        if self.active_profile != profile {
            self.active_profile = profile;
            self.menu_revision = self.menu_revision.wrapping_add(1);
            true
        } else {
            false
        }
    }

    pub fn update_telemetry(&mut self, snapshot: MenuTelemetrySnapshot) -> bool {
        if self.telemetry != snapshot {
            self.telemetry = snapshot;
            self.menu_revision = self.menu_revision.wrapping_add(1);
            true
        } else {
            false
        }
    }

    pub fn bump_revision(&mut self) {
        self.menu_revision = self.menu_revision.wrapping_add(1);
    }
}

pub type SharedState = Arc<RwLock<AppState>>;
