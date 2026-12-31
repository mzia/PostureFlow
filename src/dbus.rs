use std::sync::Arc;
use tokio::sync::Mutex;
use zbus::{interface, fdo};
use crate::system;

pub const DBUS_INTERFACE: &str = "io.github.mzia.PostureFlow";
pub const DBUS_PATH: &str = "/io/github/mzia/PostureFlow";
pub const POLKIT_ACTION_SET_PROFILE: &str = "io.github.mzia.PostureFlow.set-profile";
pub const POLKIT_ACTION_ADMIN: &str = "io.github.mzia.PostureFlow.admin";

#[derive(Clone)]
pub struct PostureFlowService {
    active_profile: Arc<Mutex<String>>,
    apply_lock: Arc<Mutex<()>>,
    enforce_polkit: bool,
}

impl PostureFlowService {
    pub fn new() -> Self {
        Self::new_with_polkit(true)
    }

    pub fn new_with_polkit(enforce_polkit: bool) -> Self {
        let current = system::get_active_profile();
        Self {
            active_profile: Arc::new(Mutex::new(current)),
            apply_lock: Arc::new(Mutex::new(())),
            enforce_polkit,
        }
    }

    pub async fn get_active_profile_str(&self) -> String {
        self.active_profile.lock().await.clone()
    }

    pub async fn set_active_profile_str(&self, id: &str) {
        let mut cur = self.active_profile.lock().await;
        *cur = id.to_string();
    }

    /// Serializes posture switches across D-Bus and background monitors while running
    /// blocking firewall/sysctl work off the Tokio executor via `spawn_blocking`.
    pub async fn apply_profile_serialized(&self, target_id: &str) -> Result<(), String> {
        let _guard = self.apply_lock.lock().await;
        let target_owned = target_id.trim().to_lowercase();
        let target_bg = target_owned.clone();
        tokio::task::spawn_blocking(move || system::apply_profile_by_id(&target_bg))
            .await
            .map_err(|e| format!("Profile worker panicked: {}", e))??;

        let mut cur = self.active_profile.lock().await;
        *cur = target_owned;
        Ok(())
    }

    /// Serializes factory resets off the Tokio executor.
    pub async fn reset_to_defaults_serialized(&self) -> Result<(), String> {
        let _guard = self.apply_lock.lock().await;
        tokio::task::spawn_blocking(system::reset_to_defaults)
            .await
            .map_err(|e| format!("Reset worker panicked: {}", e))??;

        let mut cur = self.active_profile.lock().await;
        *cur = "default".to_string();
        Ok(())
    }

    /// Serializes firewall port blocks off the Tokio executor.
    pub async fn block_port_serialized(&self, port: u16, proto: &str) -> Result<(), String> {
        let _guard = self.apply_lock.lock().await;
        let proto_owned = proto.to_string();
        tokio::task::spawn_blocking(move || system::block_port(port, &proto_owned))
            .await
            .map_err(|e| format!("Block port worker panicked: {}", e))?
    }
}

#[interface(name = "io.github.mzia.PostureFlow")]
impl PostureFlowService {
    /// Returns the active profile name ("home", "work", "dev", "travel", or "default")
    async fn get_active_profile(&self) -> String {
        let profile = self.active_profile.lock().await;
        profile.clone()
    }

    /// Sets the active profile and applies system changes
    async fn set_profile(
        &self,
        #[zbus(signal_context)] ctxt: zbus::SignalContext<'_>,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        profile: String,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_SET_PROFILE, self.enforce_polkit).await?;

        let target_id = profile.trim().to_lowercase();
        self.apply_profile_serialized(&target_id)
            .await
            .map_err(|e| fdo::Error::Failed(format!("Failed to apply profile: {}", e)))?;

        // Emit ProfileChanged signal
        Self::profile_changed(&ctxt, &target_id)
            .await
            .map_err(|e| fdo::Error::Failed(e.to_string()))?;

        Ok(())
    }

    /// Returns list of available profiles: (id, name, description, icon, is_active)
    async fn list_profiles(&self) -> Vec<(String, String, String, String, bool)> {
        let active = self.active_profile.lock().await.clone();
        crate::config::load_all_profiles()
            .into_iter()
            .map(|p| {
                let is_active = p.profile.id == active
                    || (active == "default" && p.profile.id == "home");
                (
                    p.profile.id,
                    p.profile.name,
                    p.profile.description,
                    p.profile.icon,
                    is_active,
                )
            })
            .collect()
    }

    /// Returns full TOML configuration for a specific profile ID
    async fn get_profile_details(&self, id: String) -> fdo::Result<String> {
        let conf = crate::config::find_profile(&id)
            .ok_or_else(|| fdo::Error::InvalidArgs(format!("Profile '{}' not found", id)))?;
        conf.to_toml()
            .map_err(|e| fdo::Error::Failed(format!("Failed to serialize TOML: {}", e)))
    }

    /// Validates a custom profile TOML without applying: returns (is_valid, warnings, sanitized_toml)
    async fn validate_profile(&self, toml_content: String) -> fdo::Result<(bool, Vec<String>, String)> {
        let parsed = crate::config::ProfileConfig::from_toml(&toml_content)
            .map_err(|e| fdo::Error::InvalidArgs(format!("TOML syntax error: {}", e)))?;
        let report = crate::config::validate_and_sanitize(parsed)
            .map_err(|e| fdo::Error::InvalidArgs(format!("Safety validation failed: {}", e)))?;
        let sanitized_toml = report
            .sanitized_config
            .to_toml()
            .map_err(|e| fdo::Error::Failed(format!("TOML serialization error: {}", e)))?;
        Ok((report.is_valid, report.warnings, sanitized_toml))
    }

    /// Saves a custom profile: requires Polkit authorization
    async fn save_custom_profile(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        toml_content: String,
    ) -> fdo::Result<String> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;

        let parsed = crate::config::ProfileConfig::from_toml(&toml_content)
            .map_err(|e| fdo::Error::InvalidArgs(format!("TOML syntax error: {}", e)))?;
        let is_system = system::is_privileged();
        let path = crate::config::save_custom_profile(parsed, is_system)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(path.to_string_lossy().to_string())
    }

    /// Deletes a custom profile: requires Polkit authorization
    async fn delete_custom_profile(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        id: String,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;

        crate::config::delete_custom_profile(&id)
            .map_err(|e| fdo::Error::Failed(e))
    }

    /// Returns the live system status report
    async fn get_status(&self) -> String {
        tokio::task::spawn_blocking(system::get_status_report)
            .await
            .unwrap_or_else(|_| "Status unavailable".to_string())
    }

    /// Resets firewall and sysctl to factory Ubuntu / Linux defaults
    async fn reset_to_defaults(
        &self,
        #[zbus(signal_context)] ctxt: zbus::SignalContext<'_>,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;

        self.reset_to_defaults_serialized()
            .await
            .map_err(fdo::Error::Failed)?;

        let _ = Self::profile_changed(&ctxt, "default").await;
        Ok(())
    }

    /// Calculates and returns the real-time Posture Score (0-100) and JSON report
    async fn get_posture_score(&self) -> fdo::Result<(i32, String)> {
        let report = tokio::task::spawn_blocking(crate::inspector::PostureScoreReport::compute)
            .await
            .map_err(|e| fdo::Error::Failed(format!("Score worker error: {}", e)))?;
        let json = serde_json::to_string(&report)
            .map_err(|e| fdo::Error::Failed(format!("Serialization error: {}", e)))?;
        Ok((report.total_score as i32, json))
    }

    /// Returns all listening sockets with process and exposure metadata (JSON string)
    async fn get_listening_ports(&self) -> fdo::Result<String> {
        let ports = tokio::task::spawn_blocking(crate::inspector::ports::scan_listening_ports)
            .await
            .map_err(|e| fdo::Error::Failed(format!("Port scan worker error: {}", e)))?;
        serde_json::to_string(&ports)
            .map_err(|e| fdo::Error::Failed(format!("Serialization error: {}", e)))
    }

    /// Blocks a listening port in UFW immediately: requires Polkit authorization
    async fn block_port(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        port: u16,
        proto: String,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        self.block_port_serialized(port, &proto)
            .await
            .map_err(fdo::Error::Failed)
    }

    /// Returns the active Auto-Flow status: (enabled, current_network, matched_profile)
    async fn get_auto_flow_status(&self) -> fdo::Result<(bool, String, String)> {
        tokio::task::spawn_blocking(|| {
            let cfg = crate::autoflow::load_autoflow_config();
            let net = crate::autoflow::detect_active_networks();
            let net_desc = net.current_ssid.clone().unwrap_or_else(|| net.primary_type.clone());
            let matched = crate::autoflow::evaluate_posture(&cfg, &net).unwrap_or_else(|| "none".to_string());
            (cfg.enabled, net_desc, matched)
        })
        .await
        .map_err(|e| fdo::Error::Failed(format!("Auto-Flow worker error: {}", e)))
    }

    /// Toggles Auto-Flow master switch: requires Polkit authorization
    async fn set_auto_flow_enabled(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        enabled: bool,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        let mut cfg = crate::autoflow::load_autoflow_config();
        cfg.enabled = enabled;
        crate::autoflow::save_autoflow_config(&cfg)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(())
    }

    /// Returns current Auto-Flow configuration TOML string
    async fn get_auto_flow_config(&self) -> fdo::Result<String> {
        let cfg = crate::autoflow::load_autoflow_config();
        toml::to_string_pretty(&cfg)
            .map_err(|e| fdo::Error::Failed(format!("TOML serialize error: {}", e)))
    }

    /// Updates Auto-Flow configuration: requires Polkit authorization
    async fn save_auto_flow_config(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        toml_str: String,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        let cfg: crate::autoflow::AutoFlowConfig = toml::from_str(&toml_str)
            .map_err(|e| fdo::Error::InvalidArgs(format!("Invalid TOML syntax: {}", e)))?;
        crate::autoflow::save_autoflow_config(&cfg)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(())
    }

    /// Returns the active Triggers status: (enabled, active_trigger_rule_name)
    async fn get_triggers_status(&self) -> fdo::Result<(bool, String)> {
        let cfg = crate::triggers::load_triggers_config();
        let running = crate::triggers::scan_running_processes();
        let matched = crate::triggers::evaluate_triggers(&cfg, &running);
        let active = matched.map(|m| m.rule_name).unwrap_or_else(|| "none".to_string());
        Ok((cfg.enabled, active))
    }

    /// Returns current Triggers configuration TOML string
    async fn get_triggers_config(&self) -> fdo::Result<String> {
        let cfg = crate::triggers::load_triggers_config();
        toml::to_string_pretty(&cfg)
            .map_err(|e| fdo::Error::Failed(format!("TOML serialize error: {}", e)))
    }

    /// Updates Triggers configuration: requires Polkit authorization
    async fn save_triggers_config(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        toml_str: String,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        let cfg: crate::triggers::TriggersConfig = toml::from_str(&toml_str)
            .map_err(|e| fdo::Error::InvalidArgs(format!("Invalid TOML syntax: {}", e)))?;
        crate::triggers::validate_triggers_config(&cfg)
            .map_err(|e| fdo::Error::InvalidArgs(format!("Invalid triggers config: {}", e)))?;
        crate::triggers::save_triggers_config(&cfg)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(())
    }

    /// Returns the active Circadian Schedule and Battery status: (enabled, active_rule_name, battery_percent, is_on_ac)
    async fn get_schedule_status(&self) -> fdo::Result<(bool, String, u32, bool)> {
        let cfg = crate::schedule::load_schedule_config();
        let now = crate::schedule::get_current_local_time();
        let battery = crate::schedule::get_battery_status();
        let matched = crate::schedule::evaluate_schedule(&cfg, &now, &battery);
        let active = match matched {
            Some(crate::schedule::ScheduleDecision::BatteryEmergency { rule_name, .. }) => rule_name,
            Some(crate::schedule::ScheduleDecision::ScheduledShift { rule_name, .. }) => rule_name,
            None => "none".to_string(),
        };
        let bat_pct = battery.capacity_percent.unwrap_or(0);
        Ok((cfg.enabled, active, bat_pct, battery.on_ac_power))
    }

    /// Returns current Circadian Schedule configuration TOML string
    async fn get_schedule_config(&self) -> fdo::Result<String> {
        let cfg = crate::schedule::load_schedule_config();
        toml::to_string_pretty(&cfg)
            .map_err(|e| fdo::Error::Failed(format!("TOML serialize error: {}", e)))
    }

    /// Updates Circadian Schedule configuration: requires Polkit authorization
    async fn save_schedule_config(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        toml_str: String,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        let cfg: crate::schedule::CircadianConfig = toml::from_str(&toml_str)
            .map_err(|e| fdo::Error::InvalidArgs(format!("Invalid TOML syntax: {}", e)))?;
        crate::schedule::save_schedule_config(&cfg)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(())
    }

    /// Toggles Circadian Schedule master switch: requires Polkit authorization
    async fn set_schedule_enabled(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        enabled: bool,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        let mut cfg = crate::schedule::load_schedule_config();
        cfg.enabled = enabled;
        crate::schedule::save_schedule_config(&cfg)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(())
    }

    /// Toggles Dynamic App Triggers master switch: requires Polkit authorization
    async fn set_triggers_enabled(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        enabled: bool,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        let mut cfg = crate::triggers::load_triggers_config();
        cfg.enabled = enabled;
        crate::triggers::save_triggers_config(&cfg)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(())
    }

    /// Returns current Hardware Defense configuration TOML string
    async fn get_hardware_defense_config(&self) -> fdo::Result<String> {
        let cfg = crate::hardware::load_hardware_config();
        cfg.to_toml()
            .map_err(|e| fdo::Error::Failed(format!("TOML serialize error: {}", e)))
    }

    /// Updates Hardware Defense configuration: requires Polkit authorization
    async fn save_hardware_defense_config(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
        toml_str: String,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_ADMIN, self.enforce_polkit).await?;
        let cfg: crate::hardware::HardwareDefenseConfig = crate::hardware::HardwareDefenseConfig::from_toml(&toml_str)
            .map_err(|e| fdo::Error::InvalidArgs(format!("Invalid TOML syntax: {}", e)))?;
        let is_system = system::is_privileged();
        crate::hardware::save_hardware_config(&cfg, is_system)
            .map_err(|e| fdo::Error::Failed(e))?;
        Ok(())
    }

    /// Emergency Kill Switch: immediately cuts camera driver, mutes microphone, disables location
    async fn emergency_kill_sensors(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_SET_PROFILE, self.enforce_polkit).await?;
        tokio::task::spawn_blocking(crate::hardware::sensors::emergency_kill_all_sensors)
            .await
            .map_err(|e| fdo::Error::Failed(format!("Sensor worker error: {}", e)))?
            .map_err(fdo::Error::Failed)
    }

    /// Restores camera, microphone, and geolocation sensors
    async fn restore_sensors(
        &self,
        #[zbus(connection)] conn: &zbus::Connection,
        #[zbus(header)] hdr: zbus::message::Header<'_>,
    ) -> fdo::Result<()> {
        check_posture_auth(conn, hdr.sender(), POLKIT_ACTION_SET_PROFILE, self.enforce_polkit).await?;
        tokio::task::spawn_blocking(crate::hardware::sensors::restore_all_sensors)
            .await
            .map_err(|e| fdo::Error::Failed(format!("Sensor worker error: {}", e)))?
            .map_err(fdo::Error::Failed)
    }

    /// Returns live sensor privacy report as JSON
    async fn get_sensor_privacy_report(&self) -> fdo::Result<String> {
        let rep = crate::hardware::sensors::get_sensor_privacy_report();
        serde_json::to_string(&rep)
            .map_err(|e| fdo::Error::Failed(format!("JSON serialization error: {}", e)))
    }

    /// D-Bus Signal emitted whenever the profile changes
    #[zbus(signal)]
    async fn profile_changed(ctxt: &zbus::SignalContext<'_>, new_profile: &str) -> zbus::Result<()>;
}

/// Verifies caller via PolicyKit (Polkit) authority over D-Bus.
/// Fails closed on the system bus whenever `enforce_polkit` is true.
async fn check_posture_auth(
    conn: &zbus::Connection,
    sender: Option<&zbus::names::UniqueName<'_>>,
    action_id: &str,
    enforce_polkit: bool,
) -> fdo::Result<()> {
    if !enforce_polkit {
        return Ok(());
    }

    let sender_unique = sender.ok_or_else(|| {
        fdo::Error::AccessDenied("Missing D-Bus sender identity; authorization denied".into())
    })?;

    let sender_name = sender_unique.as_str();
    if sender_name.is_empty() {
        return Err(fdo::Error::AccessDenied(
            "Empty D-Bus sender identity; authorization denied".into(),
        ));
    }

    let auth_proxy = zbus::fdo::DBusProxy::new(conn).await.map_err(|e| {
        fdo::Error::AccessDenied(format!("Failed to query D-Bus daemon for caller UID: {}", e))
    })?;

    let bus_name = zbus::names::BusName::from(sender_unique.clone().to_owned());
    let uid = auth_proxy
        .get_connection_unix_user(bus_name)
        .await
        .map_err(|e| {
            fdo::Error::AccessDenied(format!("Failed to resolve caller Unix UID: {}", e))
        })?;

    if uid == 0 {
        return Ok(());
    }

    let authority = zbus::Proxy::new(
        conn,
        "org.freedesktop.PolicyKit1",
        "/org/freedesktop/PolicyKit1/Authority",
        "org.freedesktop.PolicyKit1.Authority",
    )
    .await
    .map_err(|e| {
        fdo::Error::AccessDenied(format!("PolicyKit authority unavailable: {}", e))
    })?;

    let mut subject_details = std::collections::HashMap::new();
    subject_details.insert(
        "name".to_string(),
        zbus::zvariant::Value::from(sender_name),
    );
    let subject = ("system-bus-name", subject_details);

    let details: std::collections::HashMap<String, String> = std::collections::HashMap::new();
    let flags: u32 = 1; // AllowUserInteraction
    let cancellation_id = "";

    let (is_authorized, _, _) = authority
        .call::<_, _, (bool, bool, std::collections::HashMap<String, String>)>(
            "CheckAuthorization",
            &(subject, action_id, details, flags, cancellation_id),
        )
        .await
        .map_err(|e| {
            eprintln!("[!] Polkit query error for action '{}': {}", action_id, e);
            fdo::Error::AccessDenied(format!("PolicyKit authorization check failed: {}", e))
        })?;

    if !is_authorized {
        return Err(fdo::Error::AccessDenied(format!(
            "Polkit authorization required for action '{}'",
            action_id
        )));
    }

    Ok(())
}
