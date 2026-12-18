use crate::client::translate;
#[cfg(windows)]
use crate::ipc::Data;
#[cfg(windows)]
use hbb_common::tokio;
use hbb_common::{allow_err, log};
use base::config::keys;
use std::sync::{Arc, Mutex};
use std::time::Duration;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
struct TrayState {
    session_count: usize,
    online: bool,
    id: String,
    #[cfg(any(windows, target_os = "macos"))]
    start_on_boot: bool,
}

fn format_device_id(id: &str) -> String {
    let trimmed = id.trim();
    if trimmed.len() <= 3 || !trimmed.chars().all(|c| c.is_ascii_digit()) {
        return trimmed.to_owned();
    }
    let mut parts: Vec<&str> = Vec::new();
    let mut end = trimmed.len();
    while end > 0 {
        let start = end.saturating_sub(3);
        parts.push(&trimmed[start..end]);
        end = start;
    }
    parts.reverse();
    parts.join(" ")
}

fn build_status_label(state: &TrayState) -> String {
    let app = crate::get_app_name();
    if state.session_count > 0 {
        format!(
            "{} · {}",
            app,
            translate("{".to_string() + &format!("{}", state.session_count) + "} sessions"),
        )
    } else if state.online {
        format!("{} · {}", app, translate("Ready".to_owned()))
    } else {
        format!("{} · {}", app, translate("Service is running".to_owned()))
    }
}

fn build_disconnect_all_label(session_count: usize) -> String {
    let base = translate("Disconnect All".to_owned());
    if session_count > 0 {
        format!("{} ({})", base, session_count)
    } else {
        base
    }
}

pub fn start_tray() {
    if crate::ui_interface::get_builtin_option(keys::OPTION_HIDE_TRAY) == "Y" {
        #[cfg(not(target_os = "macos"))]
        {
            return;
        }
    }

    #[cfg(target_os = "linux")]
    crate::server::check_zombie();

    allow_err!(make_tray());
}

fn make_tray() -> hbb_common::ResultType<()> {
    // https://github.com/tauri-apps/tray-icon/blob/dev/examples/tao.rs
    use hbb_common::anyhow::Context;
    use tao::event_loop::{ControlFlow, EventLoopBuilder};
    #[cfg(any(windows, target_os = "macos"))]
    use tray_icon::menu::CheckMenuItem;
    use tray_icon::{
        menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem},
        TrayIcon, TrayIconBuilder, TrayIconEvent as TrayEvent,
    };

    // Duplicated tray icons kept piling up through the blind spots of
    // `check_process("--tray", ..)`. https://github.com/rustdesk/rustdesk/issues/15689
    #[cfg(windows)]
    if !crate::platform::windows::try_lock_tray_single_instance() {
        log::info!("Another tray process is already running in this session, exit");
        return Ok(());
    }

    let icon;
    #[cfg(target_os = "macos")]
    {
        icon = include_bytes!("../res/mac-tray-dark-x2.png"); // use as template, so color is not important
    }
    #[cfg(not(target_os = "macos"))]
    {
        icon = include_bytes!("../res/tray-icon.ico");
    }

    let (icon_rgba, icon_width, icon_height) = {
        #[cfg(target_os = "macos")]
        let image = image::load_from_memory(icon)
            .context("Failed to open icon path")?
            .into_rgba8();
        #[cfg(not(target_os = "macos"))]
        let image = load_icon_from_asset()
            .unwrap_or(image::load_from_memory(icon).context("Failed to open icon path")?)
            .into_rgba8();
        let (width, height) = image.dimensions();
        let rgba = image.into_raw();
        (rgba, width, height)
    };
    let icon = tray_icon::Icon::from_rgba(icon_rgba, icon_width, icon_height)
        .context("Failed to open icon")?;

    let mut event_loop = EventLoopBuilder::new().build();

    let mut current_state = TrayState {
        session_count: 0,
        online: false,
        id: hbb_common::config::Config::get_id(),
        #[cfg(windows)]
        start_on_boot: crate::platform::windows::is_start_on_boot_enabled(),
        #[cfg(target_os = "macos")]
        start_on_boot: crate::platform::macos::is_start_on_boot_enabled(),
    };

    let tray_menu = Menu::new();
    let hide_stop_service = crate::ui_interface::get_builtin_option(
        keys::OPTION_HIDE_STOP_SERVICE,
    ) == "Y";

    let status_i = MenuItem::new(build_status_label(&current_state), false, None);
    let sep_top = PredefinedMenuItem::separator();
    let open_i = MenuItem::new(translate("Open".to_owned()), true, None);
    #[cfg(any(windows, target_os = "macos"))]
    let start_on_boot_i = CheckMenuItem::new(
        translate("Start on boot".to_owned()),
        true,
        current_state.start_on_boot,
        None,
    );
    let sep_bottom = PredefinedMenuItem::separator();
    let disconnect_all_i = MenuItem::new(
        build_disconnect_all_label(current_state.session_count),
        current_state.session_count > 0,
        None,
    );
    // The tray icon is only shown when the service is running, so we don't need to check
    // the `stop-service` option here.
    let quit_i = if !hide_stop_service {
        Some(MenuItem::new(translate("Stop service".to_owned()), true, None))
    } else {
        None
    };

    #[cfg(any(windows, target_os = "macos"))]
    {
        if let Some(quit_i) = &quit_i {
            tray_menu
                .append_items(&[
                    &status_i,
                    &sep_top,
                    &open_i,
                    &start_on_boot_i,
                    &sep_bottom,
                    &disconnect_all_i,
                    quit_i,
                ])
                .ok();
        } else {
            tray_menu
                .append_items(&[
                    &status_i,
                    &sep_top,
                    &open_i,
                    &start_on_boot_i,
                    &sep_bottom,
                    &disconnect_all_i,
                ])
                .ok();
        }
    }
    #[cfg(not(any(windows, target_os = "macos")))]
    {
        if let Some(quit_i) = &quit_i {
            tray_menu
                .append_items(&[
                    &status_i,
                    &sep_top,
                    &open_i,
                    &sep_bottom,
                    &disconnect_all_i,
                    quit_i,
                ])
                .ok();
        } else {
            tray_menu
                .append_items(&[
                    &status_i,
                    &sep_top,
                    &open_i,
                    &sep_bottom,
                    &disconnect_all_i,
                ])
                .ok();
        }
    }

    let tooltip = |state: &TrayState| {
        let id_line = if state.id.is_empty() {
            String::new()
        } else {
            format!("\nID: {}", format_device_id(&state.id))
        };
        if state.session_count == 0 {
            format!(
                "{} {}{}",
                crate::get_app_name(),
                if state.online {
                    translate("Ready".to_owned())
                } else {
                    translate("Service is running".to_owned())
                },
                id_line,
            )
        } else {
            format!(
                "{} - {}\n{}{}",
                crate::get_app_name(),
                translate("Ready".to_owned()),
                translate("{".to_string() + &format!("{}", state.session_count) + "} sessions"),
                id_line,
            )
        }
    };
    let mut _tray_icon: Arc<Mutex<Option<TrayIcon>>> = Default::default();

    let menu_channel = MenuEvent::receiver();
    let tray_channel = TrayEvent::receiver();
    let (state_sender, state_receiver) = std::sync::mpsc::channel::<TrayState>();
    #[cfg(any(windows, target_os = "macos"))]
    let (boot_sender, boot_receiver) = std::sync::mpsc::channel::<bool>();

    let open_func = move || {
        if cfg!(not(feature = "flutter")) {
            crate::run_me::<&str>(vec![]).ok();
            return;
        }
        #[cfg(target_os = "macos")]
        crate::platform::macos::handle_application_should_open_untitled_file();
        #[cfg(target_os = "windows")]
        {
            // Do not use "start uni link" way, it may not work on some Windows, and pop out error
            // dialog, I found on one user's desktop, but no idea why, Windows is shit.
            // Use `run_me` instead.
            // `allow_multiple_instances` in `flutter/windows/runner/main.cpp` allows only one instance without args.
            crate::run_me::<&str>(vec![]).ok();
        }
        #[cfg(target_os = "linux")]
        {
            // Do not use "xdg-open", it won't read the config.
            if crate::dbus::invoke_new_connection(crate::get_uri_prefix()).is_err() {
                if let Ok(task) = crate::run_me::<&str>(vec![]) {
                    crate::server::CHILD_PROCESS.lock().unwrap().push(task);
                }
            }
        }
    };

    #[cfg(windows)]
    std::thread::spawn(move || {
        start_query_tray_state_windows(state_sender);
    });
    #[cfg(not(windows))]
    std::thread::spawn(move || {
        start_query_tray_state_local(state_sender);
    });

    #[cfg(windows)]
    let mut last_click = std::time::Instant::now();
    #[cfg(target_os = "macos")]
    {
        use tao::platform::macos::EventLoopExtMacOS;
        event_loop.set_activation_policy(tao::platform::macos::ActivationPolicy::Accessory);
    }
    let initial_tooltip = tooltip(&current_state);
    event_loop.run(move |event, _, control_flow| {
        *control_flow = ControlFlow::WaitUntil(
            std::time::Instant::now() + std::time::Duration::from_millis(100),
        );

        if let tao::event::Event::NewEvents(tao::event::StartCause::Init) = event {
            // for fixing https://github.com/rustdesk/rustdesk/discussions/10210#discussioncomment-14600745
            // so we start tray, but not to show it
            if crate::ui_interface::get_builtin_option(keys::OPTION_HIDE_TRAY) == "Y" {
                return;
            }
            // We create the icon once the event loop is actually running
            // to prevent issues like https://github.com/tauri-apps/tray-icon/issues/90
            let mut builder = TrayIconBuilder::new()
                .with_id(crate::get_app_name().to_lowercase())
                .with_menu(Box::new(tray_menu.clone()))
                .with_tooltip(&initial_tooltip)
                .with_icon(icon.clone());
            #[cfg(target_os = "macos")]
            {
                builder = builder.with_icon_as_template(true);
            }
            #[cfg(target_os = "windows")]
            {
                // Required since tray-icon 0.17
                // Fixes #15215, #15222, #15410
                builder = builder.with_menu_on_left_click(false);
            }
            let tray = builder.build();
            match tray {
                Ok(tray) => _tray_icon = Arc::new(Mutex::new(Some(tray))),
                Err(err) => {
                    log::error!("Failed to create tray icon: {}", err);
                }
            };

            // We have to request a redraw here to have the icon actually show up.
            // Tao only exposes a redraw method on the Window so we use core-foundation directly.
            #[cfg(target_os = "macos")]
            unsafe {
                use core_foundation::runloop::{CFRunLoopGetMain, CFRunLoopWakeUp};

                let rl = CFRunLoopGetMain();
                CFRunLoopWakeUp(rl);
            }
        }

        if let Ok(event) = menu_channel.try_recv() {
            if quit_i.as_ref().is_some_and(|q| event.id == q.id()) {
                // Remove the icon first: on success `uninstall_service()` ends
                // this process with `std::process::exit`, which skips the
                // destructor that would remove it, leaving a ghost icon behind.
                #[cfg(windows)]
                let _ = _tray_icon
                    .lock()
                    .unwrap()
                    .as_mut()
                    .map(|t| t.set_visible(false));
                if !crate::platform::uninstall_service(false, false) {
                    *control_flow = ControlFlow::Exit;
                }
                // Still alive, so stopping the service failed or was cancelled
                // in the UAC prompt. Show the icon again.
                #[cfg(windows)]
                let _ = _tray_icon
                    .lock()
                    .unwrap()
                    .as_mut()
                    .map(|t| t.set_visible(true));
            } else if event.id == open_i.id() {
                open_func();
            } else if event.id == disconnect_all_i.id() {
                #[cfg(windows)]
                std::thread::spawn(|| {
                    allow_err!(crate::ipc::set_data(&Data::Disconnected));
                });
                #[cfg(not(windows))]
                {
                    crate::Connection::disconnect_all_authed_conns();
                }
            } else {
                #[cfg(any(windows, target_os = "macos"))]
                if event.id == start_on_boot_i.id() {
                    let target = start_on_boot_i.is_checked();
                    let tx = boot_sender.clone();
                    std::thread::spawn(move || {
                        #[cfg(windows)]
                        {
                            if let Err(err) = crate::platform::windows::set_start_on_boot(target) {
                                log::warn!(
                                    "Tray failed to set start on boot ({}): {}",
                                    target,
                                    err
                                );
                            }
                            let _ = tx.send(crate::platform::windows::is_start_on_boot_enabled());
                        }
                        #[cfg(target_os = "macos")]
                        {
                            if let Err(err) = crate::platform::macos::set_start_on_boot(target) {
                                log::warn!(
                                    "Tray failed to set start on boot ({}): {}",
                                    target,
                                    err
                                );
                            }
                            let _ = tx.send(crate::platform::macos::is_start_on_boot_enabled());
                        }
                    });
                }
            }
        }

        if let Ok(_event) = tray_channel.try_recv() {
            #[cfg(windows)]
            match _event {
                TrayEvent::Click {
                    button,
                    button_state,
                    ..
                } => {
                    if button == tray_icon::MouseButton::Left
                        && button_state == tray_icon::MouseButtonState::Up
                    {
                        if last_click.elapsed() < std::time::Duration::from_secs(1) {
                            return;
                        }
                        open_func();
                        last_click = std::time::Instant::now();
                    }
                }
                _ => {}
            }
        }

        #[cfg(any(windows, target_os = "macos"))]
        {
            let mut latest_boot: Option<bool> = None;
            while let Ok(enabled) = boot_receiver.try_recv() {
                latest_boot = Some(enabled);
            }
            if let Some(enabled) = latest_boot {
                current_state.start_on_boot = enabled;
                start_on_boot_i.set_checked(enabled);
            }
        }

        let mut latest_state: Option<TrayState> = None;
        while let Ok(state) = state_receiver.try_recv() {
            latest_state = Some(state);
        }
        if let Some(state) = latest_state {
            if state != current_state {
                current_state = state;
                status_i.set_text(build_status_label(&current_state));
                #[cfg(any(windows, target_os = "macos"))]
                start_on_boot_i.set_checked(current_state.start_on_boot);
                disconnect_all_i.set_text(build_disconnect_all_label(current_state.session_count));
                disconnect_all_i.set_enabled(current_state.session_count > 0);
                let _ = _tray_icon
                    .lock()
                    .unwrap()
                    .as_mut()
                    .map(|t| t.set_tooltip(Some(tooltip(&current_state))));
            }
        }
    });
}

#[cfg(windows)]
#[tokio::main(flavor = "current_thread")]
async fn start_query_tray_state_windows(sender: std::sync::mpsc::Sender<TrayState>) {
    let mut state = TrayState {
        start_on_boot: crate::platform::windows::is_start_on_boot_enabled(),
        ..Default::default()
    };
    let mut last_sent = TrayState::default();
    let mut tick_count: u64 = 0;
    loop {
        if let Ok(mut c) = crate::ipc::connect(1000, "").await {
            let mut timer =
                crate::rustdesk_interval(tokio::time::interval(Duration::from_millis(1500)));
            loop {
                tokio::select! {
                    res = c.next() => {
                        match res {
                            Err(err) => {
                                log::error!("ipc connection closed: {}", err);
                                break;
                            }
                            Ok(Some(Data::ControlledSessionCount(count))) => {
                                state.session_count = count;
                            }
                            Ok(Some(Data::OnlineStatus(Some((x, _confirmed))))) => {
                                state.online = x > 0;
                            }
                            Ok(Some(Data::Config((name, value)))) => {
                                if name == "id" {
                                    if let Some(v) = value {
                                        if !v.is_empty() {
                                            state.id = v;
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                        if state != last_sent {
                            last_sent = state.clone();
                            if sender.send(state.clone()).is_err() {
                                return;
                            }
                        }
                    }

                    _ = timer.tick() => {
                        if tick_count % 2 == 0 {
                            state.start_on_boot = crate::platform::windows::is_start_on_boot_enabled();
                            if state != last_sent {
                                last_sent = state.clone();
                                if sender.send(state.clone()).is_err() {
                                    return;
                                }
                            }
                        }
                        tick_count = tick_count.wrapping_add(1);
                        c.send(&Data::ControlledSessionCount(0)).await.ok();
                        c.send(&Data::OnlineStatus(None)).await.ok();
                        c.send(&Data::Config(("id".to_owned(), None))).await.ok();
                    }
                }
            }
        }
        hbb_common::sleep(1.).await;
    }
}

#[cfg(not(windows))]
fn start_query_tray_state_local(sender: std::sync::mpsc::Sender<TrayState>) {
    let mut last_sent = TrayState::default();
    #[cfg(target_os = "macos")]
    let mut start_on_boot = crate::platform::macos::is_start_on_boot_enabled();
    #[cfg(target_os = "macos")]
    let mut tick_count: u64 = 0;
    loop {
        #[cfg(target_os = "macos")]
        {
            if tick_count % 2 == 0 {
                start_on_boot = crate::platform::macos::is_start_on_boot_enabled();
            }
            tick_count = tick_count.wrapping_add(1);
        }
        let state = TrayState {
            session_count: crate::Connection::alive_conns().len(),
            online: hbb_common::config::get_online_state() > 0,
            id: hbb_common::config::Config::get_id(),
            #[cfg(target_os = "macos")]
            start_on_boot,
        };
        if state != last_sent {
            last_sent = state.clone();
            if sender.send(state).is_err() {
                return;
            }
        }
        std::thread::sleep(Duration::from_millis(1500));
    }
}

#[cfg(not(target_os = "macos"))]
fn load_icon_from_asset() -> Option<image::DynamicImage> {
    let Some(path) = std::env::current_exe().map_or(None, |x| x.parent().map(|x| x.to_path_buf()))
    else {
        return None;
    };
    #[cfg(target_os = "macos")]
    let path = path.join("../Frameworks/App.framework/Resources/flutter_assets/assets/icon.png");
    #[cfg(windows)]
    let path = path.join(r"data\flutter_assets\assets\icon.png");
    #[cfg(target_os = "linux")]
    let path = path.join(r"data/flutter_assets/assets/icon.png");
    if path.exists() {
        if let Ok(image) = image::open(path) {
            return Some(image);
        }
    }
    None
}
