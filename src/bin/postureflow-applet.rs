use std::error::Error;
use std::sync::Arc;
use std::time::Duration;
use clap::Parser;
use futures_util::StreamExt;
use tokio::sync::{mpsc, RwLock};
use zbus::Connection;
use zbus::fdo::DBusProxy;

use postureflow::applet::{
    AppState, DaemonClient, DbusMenu, MenuAction, StatusNotifierItem,
    MENU_OBJECT_PATH, SNI_OBJECT_PATH, WATCHER_BUS_NAME, WATCHER_OBJECT_PATH,
};
use postureflow::profile::Profile;

#[derive(Parser, Debug)]
#[command(name = "postureflow-applet")]
#[command(author = "M. Zia")]
#[command(version = env!("CARGO_PKG_VERSION"))]
#[command(about = "Ubuntu / GNOME System Tray Applet for PostureFlow", long_about = None)]
struct Cli {
    /// Connect to Session Bus instead of System Bus for daemon communication (test mode)
    #[arg(long)]
    session_bus: bool,

    /// Query and print current daemon status, then exit
    #[arg(long, short = 's')]
    status: bool,

    /// Cycle to the next profile and exit
    #[arg(long, short = 'c')]
    cycle: bool,

    /// Reset all settings to Ubuntu / Linux factory defaults and exit
    #[arg(long, short = 'r')]
    reset: bool,
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn Error>> {
    let cli = Cli::parse();

    println!("[*] Initializing PostureFlow Applet (v{})...", env!("CARGO_PKG_VERSION"));
    let daemon = DaemonClient::connect(cli.session_bus).await?;

    if cli.reset {
        println!("[*] Resetting to Ubuntu / Linux factory defaults via D-Bus daemon...");
        match daemon.reset_to_defaults().await {
            Ok(()) => {
                println!("[+] Successfully restored Ubuntu / Linux factory defaults.");
                return Ok(());
            }
            Err(e) => {
                eprintln!("[-] Failed to reset defaults: {}", e);
                return Err(e);
            }
        }
    }

    if cli.status {
        match daemon.get_status().await {
            Ok(status) => println!("{}", status),
            Err(e) => eprintln!("[-] Failed to query status: {}", e),
        }
        return Ok(());
    }

    if cli.cycle {
        let active = daemon.get_active_profile().await.unwrap_or(Profile::Home);
        let next = active.next();
        println!("[*] Cycling from {} to {}...", active.as_str(), next.as_str());
        daemon.set_profile(next).await?;
        println!("[+] Switched to {}", next.as_str().to_uppercase());
        return Ok(());
    }

    // Determine initial profile
    let initial_profile = match daemon.get_active_profile().await {
        Ok(p) => {
            println!("[+] Connected to daemon. Active profile: [{}]", p.as_str().to_uppercase());
            p
        }
        Err(e) => {
            eprintln!("[!] Could not fetch active profile from daemon ({}). Defaulting to Home.", e);
            Profile::Home
        }
    };

    let state = Arc::new(RwLock::new(AppState::new(initial_profile)));
    let (action_tx, mut action_rx) = mpsc::channel::<MenuAction>(32);

    let session_conn = daemon.session_conn().clone();

    // Register StatusNotifierItem and DBusMenu
    let sni = StatusNotifierItem::new(state.clone(), action_tx.clone());
    let menu = DbusMenu::new(state.clone(), action_tx.clone());

    session_conn.object_server().at(SNI_OBJECT_PATH, sni).await?;
    session_conn.object_server().at(MENU_OBJECT_PATH, menu).await?;

    println!("[+] Registered D-Bus interfaces at {} and {}", SNI_OBJECT_PATH, MENU_OBJECT_PATH);

    // Request well-known session bus name
    let _ = session_conn.request_name("io.github.mzia.PostureFlow.Applet").await;

    // Note: Do NOT set SIGCHLD to SIG_IGN; doing so causes std::process::Command::output()
    // and child.wait() across the applet to fail with ECHILD. Spawned GUI children are
    // reaped explicitly via spawn_blocking(move || child.wait()).
    let mut last_gui_spawn = std::time::Instant::now() - std::time::Duration::from_secs(10);

    // Register with StatusNotifierWatcher
    register_with_watcher(&session_conn).await;

    // Spawn watcher watchdog: re-registers if GNOME Shell / AppIndicator watcher restarts
    let session_conn_clone = session_conn.clone();
    tokio::spawn(async move {
        if let Ok(dbus_proxy) = DBusProxy::new(&session_conn_clone).await {
            if let Ok(mut stream) = dbus_proxy.receive_name_owner_changed().await {
                while let Some(signal) = stream.next().await {
                    if let Ok(args) = signal.args() {
                        if args.name() == WATCHER_BUS_NAME && args.new_owner().is_some() {
                            println!("[*] StatusNotifierWatcher restarted. Re-registering applet...");
                            tokio::time::sleep(Duration::from_millis(500)).await;
                            register_with_watcher(&session_conn_clone).await;
                        }
                    }
                }
            }
        }
    });

    // Spawn listener for ProfileChanged signals from the system daemon
    let (signal_tx, mut signal_rx) = mpsc::channel::<Profile>(16);
    if let Err(e) = daemon.listen_profile_changed(signal_tx).await {
        eprintln!("[!] Warning: Could not subscribe to ProfileChanged signal: {}", e);
    }

    // Spawn background telemetry refresher (runs expensive score/pulsarkey/nmcli/proc scans
    // off the D-Bus async executor and updates cached MenuTelemetrySnapshot every 10s).
    let state_telemetry = state.clone();
    let session_conn_telemetry = session_conn.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_secs(10));
        loop {
            interval.tick().await;
            if let Ok(snapshot) = tokio::task::spawn_blocking(
                postureflow::applet::state::MenuTelemetrySnapshot::collect,
            )
            .await
            {
                let changed = {
                    let mut st = state_telemetry.write().await;
                    st.update_telemetry(snapshot)
                };
                if changed {
                    emit_profile_updated(&session_conn_telemetry, &state_telemetry).await;
                }
            }
        }
    });

    // Spawn background poller for state file changes (catches CLI, bash, scripts)
    let state_file_watcher = state.clone();
    let session_conn_watcher = session_conn.clone();
    let daemon_watcher = daemon.clone();
    tokio::spawn(async move {
        let mut interval = tokio::time::interval(Duration::from_millis(1500));
        let mut last_profile = {
            state_file_watcher.read().await.active_profile
        };

        loop {
            interval.tick().await;

            let current_id = postureflow::system::get_active_profile();
            if let Ok(profile) = current_id.parse::<Profile>() {
                if profile != last_profile {
                    last_profile = profile;
                    let changed = {
                        let mut st = state_file_watcher.write().await;
                        st.set_profile(profile)
                    };
                    if changed {
                        println!("[*] State check: Active profile shifted to [{}]", profile.as_str().to_uppercase());
                        emit_profile_updated(&session_conn_watcher, &state_file_watcher).await;
                        daemon_watcher.send_notification(
                            "PostureFlow",
                            &format!("Active posture is [{}]", profile.as_str().to_uppercase()),
                            profile.icon_name(),
                        ).await;
                    }
                }
            }
        }
    });

    println!("[+] Applet successfully loaded into System Tray. Listening for interactions...");

    // Main event loop
    loop {

        tokio::select! {
            // Signal from system daemon: external profile change (e.g. from CLI or script)
            Some(new_profile) = signal_rx.recv() => {
                let changed = {
                    let mut st = state.write().await;
                    st.set_profile(new_profile)
                };
                if changed {
                    println!("[*] Daemon signal: Active profile changed to [{}]", new_profile.as_str().to_uppercase());
                    emit_profile_updated(&session_conn, &state).await;
                    daemon.send_notification(
                        "PostureFlow",
                        &format!("Profile switched to [{}]", new_profile.as_str().to_uppercase()),
                        new_profile.icon_name(),
                    ).await;
                    let _ = postureflow::theme::apply_posture_theme(new_profile.as_str());
                }
            }

            // Action from user clicking menu or panel icon
            Some(action) = action_rx.recv() => {
                match action {
                    MenuAction::SwitchProfile(target) => {
                        let current = state.read().await.active_profile;
                        if current == target {
                            println!("[*] Profile already [{}]", target.as_str().to_uppercase());
                            continue;
                        }

                        println!("[*] Switching profile to [{}]...", target.as_str().to_uppercase());
                        daemon.send_notification(
                            "PostureFlow",
                            &format!("Applying profile: {}...", target.display_name()),
                            target.icon_name(),
                        ).await;

                        match daemon.set_profile(target).await {
                            Ok(()) => {
                                {
                                    let mut st = state.write().await;
                                    st.set_profile(target);
                                }
                                emit_profile_updated(&session_conn, &state).await;
                                daemon.send_notification(
                                    "PostureFlow",
                                    &format!("Active profile is now [{}]", target.as_str().to_uppercase()),
                                    target.icon_name(),
                                ).await;
                                let _ = postureflow::theme::apply_posture_theme(target.as_str());
                                println!("[+] Successfully activated [{}] mode!", target.as_str().to_uppercase());
                            }
                            Err(e) => {
                                eprintln!("[-] Failed to switch profile: {}", e);
                                daemon.send_notification(
                                    "PostureFlow Error",
                                    &format!("Failed to switch profile: {}", e),
                                    "dialog-error-symbolic",
                                ).await;
                            }
                        }
                    }

                    MenuAction::ShowStatus => {
                        println!("[*] Fetching system status from daemon...");
                        match daemon.get_status().await {
                            Ok(status) => {
                                let lines: Vec<&str> = status.lines().take(6).collect();
                                let summary = lines.join("\n");
                                let active = state.read().await.active_profile;
                                daemon.send_notification(
                                    "PostureFlow Posture",
                                    &summary,
                                    active.icon_name(),
                                ).await;
                            }
                            Err(e) => {
                                eprintln!("[-] Failed to query status: {}", e);
                            }
                        }
                    }

                    MenuAction::ToggleAutoFlow => {
                        println!("[*] Toggling Auto-Flow state...");
                        let enabled = tokio::task::spawn_blocking(|| {
                            let mut cfg = postureflow::autoflow::load_autoflow_config();
                            cfg.enabled = !cfg.enabled;
                            let _ = postureflow::autoflow::save_autoflow_config(&cfg);
                            cfg.enabled
                        })
                        .await
                        .unwrap_or(false);
                        let notif_text = if enabled {
                            "Auto-Flow Enabled: PostureFlow will dynamically adapt to connected networks."
                        } else {
                            "Auto-Flow Disabled: Manual profile switching engaged."
                        };
                        if let Ok(snapshot) = tokio::task::spawn_blocking(
                            postureflow::applet::state::MenuTelemetrySnapshot::collect,
                        )
                        .await
                        {
                            let mut st = state.write().await;
                            if !st.update_telemetry(snapshot) {
                                st.bump_revision();
                            }
                        } else {
                            state.write().await.bump_revision();
                        }
                        daemon.send_notification(
                            "PostureFlow Auto-Flow",
                            notif_text,
                            "network-wireless-symbolic",
                        ).await;
                        emit_profile_updated(&session_conn, &state).await;
                    }

                    MenuAction::ToggleAppTriggers => {
                        println!("[*] Toggling App-Aware Triggers state...");
                        let enabled = tokio::task::spawn_blocking(|| {
                            let mut cfg = postureflow::triggers::load_triggers_config();
                            cfg.enabled = !cfg.enabled;
                            let _ = postureflow::triggers::save_triggers_config(&cfg);
                            cfg.enabled
                        })
                        .await
                        .unwrap_or(false);
                        let notif_text = if enabled {
                            "App Triggers Enabled: Posture will dynamically adapt to games and dev tools."
                        } else {
                            "App Triggers Disabled: Automatic process watching disengaged."
                        };
                        if let Ok(snapshot) = tokio::task::spawn_blocking(
                            postureflow::applet::state::MenuTelemetrySnapshot::collect,
                        )
                        .await
                        {
                            let mut st = state.write().await;
                            if !st.update_telemetry(snapshot) {
                                st.bump_revision();
                            }
                        } else {
                            state.write().await.bump_revision();
                        }
                        daemon.send_notification(
                            "PostureFlow App Triggers",
                            notif_text,
                            "applications-games-symbolic",
                        ).await;
                        emit_profile_updated(&session_conn, &state).await;
                    }

                    MenuAction::ToggleSchedule => {
                        println!("[*] Toggling Circadian Schedule state...");
                        let enabled = tokio::task::spawn_blocking(|| {
                            let mut cfg = postureflow::schedule::load_schedule_config();
                            cfg.enabled = !cfg.enabled;
                            let _ = postureflow::schedule::save_schedule_config(&cfg);
                            cfg.enabled
                        })
                        .await
                        .unwrap_or(false);
                        let notif_text = if enabled {
                            "Circadian Schedule Enabled: Posture will dynamically adapt to time-of-day and battery levels."
                        } else {
                            "Circadian Schedule Disabled: Manual posture control holds."
                        };
                        if let Ok(snapshot) = tokio::task::spawn_blocking(
                            postureflow::applet::state::MenuTelemetrySnapshot::collect,
                        )
                        .await
                        {
                            let mut st = state.write().await;
                            if !st.update_telemetry(snapshot) {
                                st.bump_revision();
                            }
                        } else {
                            state.write().await.bump_revision();
                        }
                        daemon.send_notification(
                            "PostureFlow Schedule",
                            notif_text,
                            "preferences-system-time-symbolic",
                        ).await;
                        emit_profile_updated(&session_conn, &state).await;
                    }

                    MenuAction::OpenInspector => {
                        let now = std::time::Instant::now();
                        if now.duration_since(last_gui_spawn) < std::time::Duration::from_millis(750) {
                            println!("[*] Ignoring duplicate OpenInspector request (debounced).");
                            continue;
                        }
                        last_gui_spawn = now;
                        println!("[*] Launching postureflow-gui in Port Inspector view...");
                        let mut cmd = std::process::Command::new("postureflow-gui");
                        cmd.arg("--tab").arg("ports");
                        if let Ok(mut child) = cmd.spawn() {
                            tokio::task::spawn_blocking(move || {
                                let _ = child.wait();
                            });
                        }
                    }

                    MenuAction::OpenPulsarKey => {
                        println!("[*] OpenPulsarKey action triggered from system tray applet...");
                        let candidates = [
                            ("pulsarkey-settings", vec![]),
                            ("pulsarkey", vec!["applet"]),
                            ("gnome-terminal", vec!["--", "pulsarkey"]),
                            ("kgx", vec!["-e", "pulsarkey"]),
                            ("x-terminal-emulator", vec!["-e", "pulsarkey"]),
                        ];
                        let mut launched = false;
                        for (cmd_name, args) in &candidates {
                            if let Ok(mut child) = std::process::Command::new(cmd_name).args(args).spawn() {
                                tokio::task::spawn_blocking(move || {
                                    let _ = child.wait();
                                });
                                launched = true;
                                println!("[+] Successfully launched PulsarKey via {}", cmd_name);
                                break;
                            }
                        }

                        if !launched {
                            println!("[*] Graphical PulsarKey launcher unavailable; broadcasting telemetry notification...");
                            let pulsar = postureflow::inspector::pulsarkey::detect_pulsarkey();
                            daemon.send_notification(
                                "PulsarKey Hardware Identity",
                                &format!("Profile: {}\nSentinel: {}\nEnrolled Tokens: {}\nFIDO2 SSH: {}",
                                    pulsar.profile.as_deref().unwrap_or("Detected"),
                                    if pulsar.sentinel_running { "Armed" } else { "Standby" },
                                    pulsar.registered_tokens_count,
                                    if pulsar.fido2_ssh_keys.is_empty() { "None" } else { "Hardware Enclave" }
                                ),
                                "security-high-symbolic",
                            ).await;
                        }
                    }

                    MenuAction::ResetDefaults => {
                        println!("[*] Resetting to Ubuntu / Linux factory defaults...");
                        match daemon.reset_to_defaults().await {
                            Ok(()) => {
                                {
                                    let mut st = state.write().await;
                                    st.set_profile(Profile::Home);
                                }
                                emit_profile_updated(&session_conn, &state).await;
                                daemon.send_notification(
                                    "PostureFlow",
                                    "Firewall and system power settings restored to factory defaults.",
                                    "security-medium-symbolic",
                                ).await;
                                println!("[+] Reset to defaults complete.");
                            }
                            Err(e) => {
                                eprintln!("[-] Failed to reset defaults: {}", e);
                            }
                        }
                    }

                    MenuAction::OpenGui => {
                        let now = std::time::Instant::now();
                        if now.duration_since(last_gui_spawn) < std::time::Duration::from_millis(750) {
                            println!("[*] Ignoring duplicate OpenGui request (debounced).");
                            continue;
                        }
                        last_gui_spawn = now;
                        println!("[*] Launching postureflow-gui...");
                        let mut cmd = std::process::Command::new("postureflow-gui");
                        match cmd.spawn() {
                            Ok(mut child) => {
                                tokio::task::spawn_blocking(move || {
                                    let _ = child.wait();
                                });
                            }
                            Err(e) => {
                                eprintln!("[-] Could not launch postureflow-gui from PATH ({}). Trying exe directory...", e);
                                if let Ok(exe) = std::env::current_exe() {
                                    if let Some(dir) = exe.parent() {
                                        let candidate = dir.join("postureflow-gui");
                                        if candidate.exists() {
                                            if let Ok(mut child) = std::process::Command::new(candidate).spawn() {
                                                tokio::task::spawn_blocking(move || {
                                                    let _ = child.wait();
                                                });
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }

                    MenuAction::CheckForUpdates => {
                        println!("[*] Checking origin remote for PostureFlow updates...");
                        let rep = tokio::task::spawn_blocking(|| {
                            postureflow::inspector::updater::check_for_updates(true)
                        })
                        .await
                        .unwrap_or_default();

                        let body = if rep.update_available {
                            let commits_preview = rep
                                .incoming_commits
                                .iter()
                                .take(3)
                                .cloned()
                                .collect::<Vec<_>>()
                                .join("\n• ");
                            format!(
                                "{}\n• {}\nRun 'postureflow --update' to sync.",
                                rep.summary, commits_preview
                            )
                        } else {
                            rep.summary.clone()
                        };

                        daemon
                            .send_notification(
                                "PostureFlow Update Check",
                                &body,
                                if rep.update_available {
                                    "software-update-available-symbolic"
                                } else {
                                    "security-high-symbolic"
                                },
                            )
                            .await;
                    }

                    MenuAction::Quit => {
                        println!("[*] Quit action received. Exiting applet...");
                        break;
                    }
                }
            }

            _ = tokio::signal::ctrl_c() => {
                println!("\n[*] Shutting down PostureFlow Applet...");
                break;
            }
        }
    }

    Ok(())
}

async fn register_with_watcher(conn: &Connection) {
    match zbus::Proxy::new(
        conn,
        WATCHER_BUS_NAME,
        WATCHER_OBJECT_PATH,
        WATCHER_BUS_NAME,
    ).await {
        Ok(proxy) => {
            // According to the SNI specification, RegisterStatusNotifierItem takes the bus name
            // (or "service_name/object_path"). Passing just an object path like "/StatusNotifierItem"
            // causes StatusNotifierWatcher (e.g. Ubuntu AppIndicator) to fail or hang trying to look up
            // "/StatusNotifierItem" as a service name.
            let bus_name = "io.github.mzia.PostureFlow.Applet";
            let call = async {
                let r: Result<(), zbus::Error> = proxy.call("RegisterStatusNotifierItem", &(bus_name,)).await;
                r
            };
            match tokio::time::timeout(Duration::from_secs(5), call).await {
                Ok(Ok(())) => println!("[+] Successfully registered with StatusNotifierWatcher!"),
                Ok(Err(e)) => eprintln!("[!] Watcher registration notice: {}", e),
                Err(_) => eprintln!("[!] Watcher registration call timed out after 5s (StatusNotifierWatcher may be busy)"),
            }
        }
        Err(e) => {
            eprintln!("[!] Could not connect to StatusNotifierWatcher: {}", e);
        }
    }
}

async fn emit_profile_updated(conn: &Connection, state: &Arc<RwLock<AppState>>) {
    let rev = state.read().await.menu_revision;

    if let Ok(sni_ctxt) = zbus::SignalContext::new(conn, SNI_OBJECT_PATH) {
        let _ = StatusNotifierItem::new_icon(&sni_ctxt).await;
        let _ = StatusNotifierItem::new_tool_tip(&sni_ctxt).await;
        let _ = StatusNotifierItem::new_title(&sni_ctxt).await;
        let _ = StatusNotifierItem::new_status(&sni_ctxt, "Active").await;
    }


    if let Ok(menu_ctxt) = zbus::SignalContext::new(conn, MENU_OBJECT_PATH) {
        let _ = DbusMenu::layout_updated(&menu_ctxt, rev, 0).await;
    }
}

