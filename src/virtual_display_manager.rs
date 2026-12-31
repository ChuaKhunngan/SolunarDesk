use base::platform::windows::is_windows_version_or_greater;
use hbb_common::{bail, ResultType};

// This string is defined here.
//  https://github.com/rustdesk-org/RustDeskIddDriver/blob/b370aad3f50028b039aad211df60c8051c4a64d6/RustDeskIddDriver/RustDeskIddDriver.inf#LL73C1-L73C40
pub const RUSTDESK_IDD_DEVICE_STRING: &'static str = "RustDeskIddDriver Device\0";
pub const AMYUNI_IDD_DEVICE_STRING: &'static str = "USB Mobile Monitor Virtual Display\0";
pub const SOLUNAR_VDD_DEVICE_STRING: &'static str = "SolunarDesk Virtual Display Adapter\0";

const IDD_IMPL_RUSTDESK: &str = "rustdesk_idd";
const IDD_IMPL_AMYUNI: &str = "amyuni_idd";
const IDD_IMPL_SOLUNAR_VDD: &str = "solunar_vdd";
const IDD_PLUG_OUT_ALL_INDEX: i32 = -1;

#[inline]
fn active_idd_impl() -> &'static str {
    if !crate::platform::windows::is_msix_packaged() && solunar_vdd::is_available() {
        IDD_IMPL_SOLUNAR_VDD
    } else {
        IDD_IMPL_AMYUNI
    }
}

pub fn is_amyuni_idd() -> bool {
    active_idd_impl() == IDD_IMPL_AMYUNI
}

pub fn is_solunar_vdd() -> bool {
    active_idd_impl() == IDD_IMPL_SOLUNAR_VDD
}

pub fn has_any_physical_display() -> bool {
    windows::has_any_physical_display()
}

pub fn is_my_display(name: &str) -> bool {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::is_my_display(name),
        IDD_IMPL_AMYUNI => amyuni_idd::is_my_display(name),
        IDD_IMPL_RUSTDESK => rustdesk_idd::is_virtual_display(name),
        _ => false,
    }
}

pub fn get_cur_device_string() -> &'static str {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => SOLUNAR_VDD_DEVICE_STRING,
        IDD_IMPL_RUSTDESK => RUSTDESK_IDD_DEVICE_STRING,
        IDD_IMPL_AMYUNI => AMYUNI_IDD_DEVICE_STRING,
        _ => "",
    }
}

pub fn is_virtual_display_supported() -> bool {
    #[cfg(target_os = "windows")]
    {
        is_windows_version_or_greater(10, 0, 19041, 0, 0)
    }
    #[cfg(not(target_os = "windows"))]
    {
        false
    }
}

pub fn plug_in_headless() -> ResultType<()> {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::plug_in_headless(),
        IDD_IMPL_RUSTDESK => rustdesk_idd::plug_in_headless(),
        IDD_IMPL_AMYUNI => amyuni_idd::plug_in_headless(),
        _ => bail!("Unsupported virtual display implementation."),
    }
}

pub fn get_platform_additions() -> serde_json::Map<String, serde_json::Value> {
    let mut map = serde_json::Map::new();
    if !crate::platform::windows::is_self_service_running() {
        return map;
    }
    let idd_impl = active_idd_impl();
    map.insert("idd_impl".into(), serde_json::json!(idd_impl));
    match idd_impl {
        IDD_IMPL_SOLUNAR_VDD => {
            let c = solunar_vdd::get_monitor_count();
            if c > 0 {
                map.insert("solunar_virtual_displays".into(), serde_json::json!(c));
                map.insert("amyuni_virtual_displays".into(), serde_json::json!(c));
            }
        }
        IDD_IMPL_RUSTDESK => {
            let virtual_displays = rustdesk_idd::get_virtual_displays();
            if !virtual_displays.is_empty() {
                map.insert(
                    "rustdesk_virtual_displays".into(),
                    serde_json::json!(virtual_displays),
                );
            }
        }
        IDD_IMPL_AMYUNI => {
            let c = amyuni_idd::get_monitor_count();
            if c > 0 {
                map.insert("amyuni_virtual_displays".into(), serde_json::json!(c));
            }
        }
        _ => {}
    }
    map
}

#[inline]
pub fn plug_in_monitor(idx: u32, modes: Vec<virtual_display::MonitorMode>) -> ResultType<()> {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::plug_in_monitor(modes),
        IDD_IMPL_RUSTDESK => rustdesk_idd::plug_in_index_modes(idx, modes),
        IDD_IMPL_AMYUNI => amyuni_idd::plug_in_monitor(),
        _ => bail!("Unsupported virtual display implementation."),
    }
}

pub fn plug_out_monitor(index: i32, force_all: bool, force_one: bool) -> ResultType<()> {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::plug_out_monitor(index, force_all, force_one),
        IDD_IMPL_RUSTDESK => {
            let indices = if index == IDD_PLUG_OUT_ALL_INDEX {
                rustdesk_idd::get_virtual_displays()
            } else {
                vec![index as _]
            };
            rustdesk_idd::plug_out_peer_request(&indices)
        }
        IDD_IMPL_AMYUNI => amyuni_idd::plug_out_monitor(index, force_all, force_one),
        _ => bail!("Unsupported virtual display implementation."),
    }
}

pub fn plug_in_peer_request(modes: Vec<Vec<virtual_display::MonitorMode>>) -> ResultType<Vec<u32>> {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::plug_in_peer_request(modes),
        IDD_IMPL_RUSTDESK => rustdesk_idd::plug_in_peer_request(modes),
        IDD_IMPL_AMYUNI => {
            amyuni_idd::plug_in_monitor()?;
            Ok(vec![0])
        }
        _ => bail!("Unsupported virtual display implementation."),
    }
}

pub fn plug_out_monitor_indices(
    indices: &[u32],
    force_all: bool,
    force_one: bool,
) -> ResultType<()> {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::plug_out_indices(indices, force_all, force_one),
        IDD_IMPL_RUSTDESK => rustdesk_idd::plug_out_peer_request(indices),
        IDD_IMPL_AMYUNI => {
            for _idx in indices.iter() {
                amyuni_idd::plug_out_monitor(0, force_all, force_one)?;
            }
            Ok(())
        }
        _ => bail!("Unsupported virtual display implementation."),
    }
}

pub fn reset_all() -> ResultType<()> {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::reset_all(),
        IDD_IMPL_RUSTDESK => rustdesk_idd::reset_all(),
        IDD_IMPL_AMYUNI => amyuni_idd::reset_all(),
        _ => bail!("Unsupported virtual display implementation."),
    }
}

pub fn cleanup_stale_on_connect() {
    match active_idd_impl() {
        IDD_IMPL_SOLUNAR_VDD => solunar_vdd::cleanup_stale_on_connect(),
        IDD_IMPL_AMYUNI => amyuni_idd::cleanup_stale_on_connect(),
        _ => {}
    }
}

pub mod rustdesk_idd {
    use super::windows;
    use hbb_common::{allow_err, bail, lazy_static, log, ResultType};
    use std::{
        collections::{HashMap, HashSet},
        sync::{Arc, Mutex},
    };

    // virtual display index range: 0 - 2 are reserved for headless and other special uses.
    const VIRTUAL_DISPLAY_INDEX_FOR_HEADLESS: u32 = 0;
    const VIRTUAL_DISPLAY_START_FOR_PEER: u32 = 1;
    const VIRTUAL_DISPLAY_MAX_COUNT: u32 = 5;

    lazy_static::lazy_static! {
        static ref VIRTUAL_DISPLAY_MANAGER: Arc<Mutex<VirtualDisplayManager>> =
            Arc::new(Mutex::new(VirtualDisplayManager::default()));
    }

    #[derive(Default)]
    struct VirtualDisplayManager {
        headless_index_name: Option<(u32, String)>,
        peer_index_name: HashMap<u32, String>,
        is_driver_installed: bool,
    }

    impl VirtualDisplayManager {
        fn prepare_driver(&mut self) -> ResultType<()> {
            if !self.is_driver_installed {
                self.install_update_driver()?;
            }
            Ok(())
        }

        fn install_update_driver(&mut self) -> ResultType<()> {
            if let Err(e) = virtual_display::create_device() {
                if !e.to_string().contains("Device is already created") {
                    bail!("Create device failed {}", e);
                }
            }
            // Reboot is not required for this case.
            let mut _reboot_required = false;
            virtual_display::install_update_driver(&mut _reboot_required)?;
            self.is_driver_installed = true;
            Ok(())
        }

        fn plug_in_monitor(index: u32, modes: &[virtual_display::MonitorMode]) -> ResultType<()> {
            if let Err(e) = virtual_display::plug_in_monitor(index) {
                bail!("Plug in monitor failed {}", e);
            }
            if let Err(e) = virtual_display::update_monitor_modes(index, &modes) {
                log::error!("Update monitor modes failed {}", e);
            }
            Ok(())
        }
    }

    pub fn install_update_driver() -> ResultType<()> {
        VIRTUAL_DISPLAY_MANAGER
            .lock()
            .unwrap()
            .install_update_driver()
    }

    #[inline]
    fn get_device_names() -> Vec<String> {
        windows::get_device_names(Some(super::RUSTDESK_IDD_DEVICE_STRING))
    }

    pub fn plug_in_headless() -> ResultType<()> {
        let mut manager = VIRTUAL_DISPLAY_MANAGER.lock().unwrap();
        manager.prepare_driver()?;
        let modes = [virtual_display::MonitorMode {
            width: 1920,
            height: 1080,
            sync: 60,
        }];
        let device_names = get_device_names().into_iter().collect();
        VirtualDisplayManager::plug_in_monitor(VIRTUAL_DISPLAY_INDEX_FOR_HEADLESS, &modes)?;
        let device_name = get_new_device_name(&device_names);
        manager.headless_index_name = Some((VIRTUAL_DISPLAY_INDEX_FOR_HEADLESS, device_name));
        Ok(())
    }

    pub fn plug_out_headless() -> bool {
        let mut manager = VIRTUAL_DISPLAY_MANAGER.lock().unwrap();
        if let Some((index, _)) = manager.headless_index_name.take() {
            if let Err(e) = virtual_display::plug_out_monitor(index) {
                log::error!("Plug out monitor failed {}", e);
            }
            true
        } else {
            false
        }
    }

    fn get_new_device_name(device_names: &HashSet<String>) -> String {
        for _ in 0..3 {
            let device_names_af: HashSet<String> = get_device_names().into_iter().collect();
            let diff_names: Vec<_> = device_names_af.difference(&device_names).collect();
            if diff_names.len() == 1 {
                return diff_names[0].clone();
            } else if diff_names.len() > 1 {
                log::error!(
                    "Failed to get diff device names after plugin virtual display, more than one diff names: {:?}",
                    &diff_names
                );
                return "".to_string();
            }
            // Sleep is needed here to wait for the virtual display to be ready.
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        log::error!("Failed to get diff device names after plugin virtual display",);
        "".to_string()
    }

    pub fn get_virtual_displays() -> Vec<u32> {
        VIRTUAL_DISPLAY_MANAGER
            .lock()
            .unwrap()
            .peer_index_name
            .keys()
            .cloned()
            .collect()
    }

    pub fn plug_in_index_modes(
        idx: u32,
        mut modes: Vec<virtual_display::MonitorMode>,
    ) -> ResultType<()> {
        let mut manager = VIRTUAL_DISPLAY_MANAGER.lock().unwrap();
        manager.prepare_driver()?;
        if !manager.peer_index_name.contains_key(&idx) {
            let device_names = get_device_names().into_iter().collect();
            if modes.is_empty() {
                modes.push(virtual_display::MonitorMode {
                    width: 1920,
                    height: 1080,
                    sync: 60,
                });
            }
            match VirtualDisplayManager::plug_in_monitor(idx, modes.as_slice()) {
                Ok(_) => {
                    let device_name = get_new_device_name(&device_names);
                    manager.peer_index_name.insert(idx, device_name);
                }
                Err(e) => {
                    log::error!("Plug in monitor failed {}", e);
                }
            }
        }
        Ok(())
    }

    pub fn reset_all() -> ResultType<()> {
        if super::is_virtual_display_supported() {
            return Ok(());
        }

        if let Err(e) = plug_out_peer_request(&get_virtual_displays()) {
            log::error!("Failed to plug out virtual displays: {}", e);
        }
        let _ = plug_out_headless();
        Ok(())
    }

    pub fn plug_in_peer_request(
        modes: Vec<Vec<virtual_display::MonitorMode>>,
    ) -> ResultType<Vec<u32>> {
        let mut manager = VIRTUAL_DISPLAY_MANAGER.lock().unwrap();
        manager.prepare_driver()?;

        let mut indices: Vec<u32> = Vec::new();
        for m in modes.iter() {
            for idx in VIRTUAL_DISPLAY_START_FOR_PEER..VIRTUAL_DISPLAY_MAX_COUNT {
                if !manager.peer_index_name.contains_key(&idx) {
                    let device_names = get_device_names().into_iter().collect();
                    match VirtualDisplayManager::plug_in_monitor(idx, m) {
                        Ok(_) => {
                            let device_name = get_new_device_name(&device_names);
                            manager.peer_index_name.insert(idx, device_name);
                            indices.push(idx);
                        }
                        Err(e) => {
                            log::error!("Plug in monitor failed {}", e);
                        }
                    }
                    break;
                }
            }
        }

        Ok(indices)
    }

    pub fn plug_out_peer_request(indices: &[u32]) -> ResultType<()> {
        let mut manager = VIRTUAL_DISPLAY_MANAGER.lock().unwrap();
        for idx in indices.iter() {
            if manager.peer_index_name.contains_key(idx) {
                allow_err!(virtual_display::plug_out_monitor(*idx));
                manager.peer_index_name.remove(idx);
            }
        }
        Ok(())
    }

    pub fn is_virtual_display(name: &str) -> bool {
        let lock = VIRTUAL_DISPLAY_MANAGER.lock().unwrap();
        if let Some((_, device_name)) = &lock.headless_index_name {
            if windows::is_device_name(device_name, name) {
                return true;
            }
        }
        for (_, v) in lock.peer_index_name.iter() {
            if windows::is_device_name(v, name) {
                return true;
            }
        }
        false
    }

    fn change_resolution(index: u32, w: u32, h: u32) -> bool {
        let modes = [virtual_display::MonitorMode {
            width: w,
            height: h,
            sync: 60,
        }];
        match virtual_display::update_monitor_modes(index, &modes) {
            Ok(_) => true,
            Err(e) => {
                log::error!("Update monitor {} modes {:?} failed: {}", index, &modes, e);
                false
            }
        }
    }

    pub fn change_resolution_if_is_virtual_display(name: &str, w: u32, h: u32) -> Option<bool> {
        let lock = VIRTUAL_DISPLAY_MANAGER.lock().unwrap();
        if let Some((index, device_name)) = &lock.headless_index_name {
            if windows::is_device_name(device_name, name) {
                return Some(change_resolution(*index, w, h));
            }
        }

        for (k, v) in lock.peer_index_name.iter() {
            if windows::is_device_name(v, name) {
                return Some(change_resolution(*k, w, h));
            }
        }
        None
    }
}

pub mod amyuni_idd {
    use super::windows;
    use crate::platform::{reg_display_settings, win_device};
    use hbb_common::{bail, lazy_static, log, tokio::time::Instant, ResultType};
    use std::{
        ptr::null_mut,
        sync::{atomic, Arc, Mutex},
        time::Duration,
    };
    use winapi::{
        shared::{guiddef::GUID, winerror::ERROR_NO_MORE_ITEMS},
        um::shellapi::ShellExecuteA,
    };

    const INF_PATH: &str = r#"usbmmidd_v2\usbmmIdd.inf"#;
    const INTERFACE_GUID: GUID = GUID {
        Data1: 0xb5ffd75f,
        Data2: 0xda40,
        Data3: 0x4353,
        Data4: [0x8f, 0xf8, 0xb6, 0xda, 0xf6, 0xf1, 0xd8, 0xca],
    };
    const HARDWARE_ID: &str = "usbmmidd";
    const PLUG_MONITOR_IO_CONTROL_CDOE: u32 = 2307084;
    const INSTALLER_EXE_FILE: &str = "deviceinstaller64.exe";
    const DIAGNOSTIC_LOG_INTERVAL: Duration = Duration::from_secs(1);
    const PRIVACY_INITIALIZATION_TIMEOUT: Duration = Duration::from_secs(20);
    // First-install traces show resets after PnP is idle and the monitor is visible.
    // This quiet interval is an empirical margin, not an initialization-complete signal.
    const PRIVACY_DISPLAY_STABLE_FOR: Duration = Duration::from_secs(5);
    const PRIVACY_INITIALIZATION_POLL: Duration = Duration::from_millis(300);
    const PRIVACY_MONITOR_TIMEOUT: Duration = Duration::from_secs(6);
    const PRIVACY_MONITOR_INDEX: u32 = 0;
    // Accessed under PREPARATION_LOCK; failed first-install work must survive retries.
    static PRIVACY_INITIALIZATION_PENDING: atomic::AtomicBool = atomic::AtomicBool::new(false);

    lazy_static::lazy_static! {
        static ref LOCK: Arc<Mutex<()>> = Default::default();
        static ref LAST_PLUG_IN_HEADLESS_TIME: Arc<Mutex<Option<Instant>>> = Arc::new(Mutex::new(None));
    }
    const VIRTUAL_DISPLAY_MAX_COUNT: usize = 4;
    // The count of virtual displays plugged in.
    // This count is not accurate, because:
    // 1. The virtual display driver may also be controlled by other processes.
    // 2. RustDesk may crash and restart, but the virtual displays are kept.
    //
    // to-do: Maybe a better way is to add an option asking the user if plug out all virtual displays on disconnect.
    static VIRTUAL_DISPLAY_COUNT: atomic::AtomicUsize = atomic::AtomicUsize::new(0);

    fn get_deviceinstaller64_work_dir() -> ResultType<Option<Vec<u8>>> {
        let cur_exe = std::env::current_exe()?;
        let Some(cur_dir) = cur_exe.parent() else {
            bail!("Cannot get parent of current exe file.");
        };
        let work_dir = cur_dir.join("usbmmidd_v2");
        if !work_dir.exists() {
            return Ok(None);
        }
        let exe_path = work_dir.join(INSTALLER_EXE_FILE);
        if !exe_path.exists() {
            return Ok(None);
        }

        let Some(work_dir) = work_dir.to_str() else {
            bail!("Cannot convert work_dir to string.");
        };
        let mut work_dir2 = work_dir.as_bytes().to_vec();
        work_dir2.push(0);
        Ok(Some(work_dir2))
    }

    pub fn uninstall_driver() -> ResultType<()> {
        if let Ok(Some(work_dir)) = get_deviceinstaller64_work_dir() {
            if crate::platform::windows::is_x64() {
                log::info!("Uninstalling driver by deviceinstaller64.exe");
                install_if_x86_on_x64(&work_dir, "remove usbmmidd")?;
                // Sleep some time to wait for the driver to be uninstalled.
                std::thread::sleep(Duration::from_secs(2));
                return Ok(());
            }
        }

        log::info!("Uninstalling driver by SetupAPI");
        let mut reboot_required = false;
        let _ = unsafe { win_device::uninstall_driver(HARDWARE_ID, &mut reboot_required)? };
        Ok(())
    }

    // SetupDiCallClassInstaller() will always fail if current_exe() is built as x86 and running on x64.
    // So we need to call another x64 version exe to install and uninstall the driver.
    fn install_if_x86_on_x64(work_dir: &[u8], args: &str) -> ResultType<()> {
        const SW_HIDE: i32 = 0;
        let mut args = args.bytes().collect::<Vec<_>>();
        args.push(0);
        let mut exe_file = INSTALLER_EXE_FILE.bytes().collect::<Vec<_>>();
        exe_file.push(0);
        let hi = unsafe {
            ShellExecuteA(
                null_mut(),
                "open\0".as_ptr() as _,
                exe_file.as_ptr() as _,
                args.as_ptr() as _,
                work_dir.as_ptr() as _,
                SW_HIDE,
            ) as i32
        };
        if hi <= 32 {
            log::error!("Failed to run deviceinstaller: {}", hi);
            bail!("Failed to run deviceinstaller.")
        }
        Ok(())
    }

    // If the driver is installed by "deviceinstaller64.exe", the driver will be installed asynchronously.
    // The caller must wait some time before using the driver.
    // Returns whether this call started driver installation.
    fn check_install_driver(is_async: &mut bool) -> ResultType<bool> {
        let _l = LOCK.lock().unwrap();
        let drivers = windows::get_display_drivers();
        if drivers
            .iter()
            .any(|(s, c)| s == super::AMYUNI_IDD_DEVICE_STRING && *c == 0)
        {
            *is_async = false;
            return Ok(false);
        }

        if let Ok(Some(work_dir)) = get_deviceinstaller64_work_dir() {
            if crate::platform::windows::is_x64() {
                log::info!("Installing driver by deviceinstaller64.exe");
                install_if_x86_on_x64(&work_dir, "install usbmmidd.inf usbmmidd")?;
                *is_async = true;
                return Ok(true);
            }
        }

        let exe_file = std::env::current_exe()?;
        let Some(cur_dir) = exe_file.parent() else {
            bail!("Cannot get parent of current exe file");
        };
        let inf_path = cur_dir.join(INF_PATH);
        if !inf_path.exists() {
            bail!("Driver inf file not found.");
        }
        let inf_path = inf_path.to_string_lossy().to_string();

        log::info!("Installing driver by SetupAPI");
        let mut reboot_required = false;
        let _ =
            unsafe { win_device::install_driver(&inf_path, HARDWARE_ID, &mut reboot_required)? };
        *is_async = false;
        Ok(true)
    }

    pub fn reset_all() -> ResultType<()> {
        let _ = crate::privacy_mode::turn_off_privacy(0, None);
        let _ = plug_out_monitor(super::IDD_PLUG_OUT_ALL_INDEX, true, false);
        *LAST_PLUG_IN_HEADLESS_TIME.lock().unwrap() = None;
        Ok(())
    }

    /// Reconcile leftover Amyuni virtual displays / driver instances on a fresh
    /// remote connection (e.g. after a previous crash or abnormal exit).
    /// Only runs when the host has at least one physical display and is not in
    /// privacy mode, so headless machines and active privacy sessions are never
    /// disturbed.
    pub fn cleanup_stale_on_connect() {
        if crate::privacy_mode::is_in_privacy_mode() {
            return;
        }
        let _l = LOCK.lock().unwrap();
        let all_count = windows::get_device_names(None).len();
        let amyuni_count = get_monitor_count();
        if all_count <= amyuni_count {
            // Headless host (only virtual displays or no displays): do not touch.
            return;
        }
        let has_amyuni_driver = windows::get_display_drivers()
            .iter()
            .any(|(s, _)| s == super::AMYUNI_IDD_DEVICE_STRING);
        if amyuni_count == 0 && !has_amyuni_driver {
            return;
        }
        log::info!(
            "Cleaning up stale Amyuni virtual display state on connect (amyuni_count={}, all_count={}, driver_present={})",
            amyuni_count,
            all_count,
            has_amyuni_driver
        );
        for _ in 0..amyuni_count {
            let _ = plug_monitor_(false, None);
        }
        VIRTUAL_DISPLAY_COUNT.store(0, atomic::Ordering::Relaxed);
        let _ = uninstall_driver();
        *LAST_PLUG_IN_HEADLESS_TIME.lock().unwrap() = None;
    }

    #[inline]
    fn plug_monitor_(
        add: bool,
        wait_timeout: Option<Duration>,
    ) -> Result<bool, win_device::DeviceError> {
        let cmd = if add { 0x10 } else { 0x00 };
        let cmd = [cmd, 0x00, 0x00, 0x00];
        let now = Instant::now();
        let c1 = get_monitor_count();
        unsafe {
            win_device::device_io_control(&INTERFACE_GUID, PLUG_MONITOR_IO_CONTROL_CDOE, &cmd, 0)?;
        }
        let mut count_changed = wait_timeout.is_none();
        if let Some(wait_timeout) = wait_timeout {
            while now.elapsed() < wait_timeout {
                let c2 = get_monitor_count();
                if (add && c2 > c1) || (!add && c2 < c1) {
                    count_changed = true;
                    break;
                }
                std::thread::sleep(Duration::from_millis(40));
            }
        }
        // Only adjust VIRTUAL_DISPLAY_COUNT when we didn't wait or when the OS
        // actually reflected the monitor change.
        if count_changed {
            if add {
                if VIRTUAL_DISPLAY_COUNT.load(atomic::Ordering::SeqCst) < VIRTUAL_DISPLAY_MAX_COUNT
                {
                    VIRTUAL_DISPLAY_COUNT.fetch_add(1, atomic::Ordering::SeqCst);
                }
            } else if VIRTUAL_DISPLAY_COUNT.load(atomic::Ordering::SeqCst) > 0 {
                VIRTUAL_DISPLAY_COUNT.fetch_sub(1, atomic::Ordering::SeqCst);
            }
        }
        Ok(count_changed)
    }

    // `std::thread::sleep()` with a timeout is acceptable here.
    // Because user can wait for a while to plug in a monitor.
    fn plug_in_monitor_(
        add: bool,
        is_driver_async_installed: bool,
        wait_timeout: Option<Duration>,
    ) -> ResultType<()> {
        let timeout = if is_driver_async_installed {
            Duration::from_secs(12)
        } else {
            Duration::from_secs(5)
        };
        let now = Instant::now();
        let reg_connectivity_old = reg_display_settings::read_reg_connectivity();
        let mut zero_change_retries = 0u32;
        loop {
            match plug_monitor_(add, wait_timeout) {
                Ok(changed) => {
                    if !add || wait_timeout.is_none() || changed {
                        break;
                    }
                    // On fresh IddCx driver installation, the device interface can accept
                    // IOCTL 0x10 before EvtIddCxAdapterInitFinished completes and silently
                    // drop the hot-plug request. Retry until Windows enumerates the new display.
                    if zero_change_retries < 4 && now.elapsed() < timeout {
                        zero_change_retries += 1;
                        log::warn!(
                            "Amyuni plug_in IOCTL succeeded but monitor count did not increase (attempt {}), retrying...",
                            zero_change_retries
                        );
                        std::thread::sleep(Duration::from_millis(500));
                        continue;
                    }
                    bail!("Virtual display driver did not attach a new display in time.");
                }
                Err(e) => {
                    if is_driver_async_installed && now.elapsed() < timeout {
                        if let win_device::DeviceError::WinApiLastErr(_, e2) = &e {
                            log::debug!(
                                "Waiting for async Amyuni driver interface (err={:?}, elapsed={:?})",
                                e2.raw_os_error(),
                                now.elapsed()
                            );
                            std::thread::sleep(Duration::from_millis(150));
                            continue;
                        }
                    } else if let win_device::DeviceError::WinApiLastErr(_, e2) = &e {
                        if e2.raw_os_error() == Some(ERROR_NO_MORE_ITEMS as _)
                            && now.elapsed() < timeout
                        {
                            std::thread::sleep(Duration::from_millis(100));
                            continue;
                        }
                    }
                    return Err(e.into());
                }
            }
        }
        // Workaround for the issue that we can't set the default the resolution.
        if let Ok(old_connectivity_old) = reg_connectivity_old {
            std::thread::spawn(move || {
                try_reset_resolution_on_first_plug_in(old_connectivity_old.len(), 1920, 1080);
            });
        }

        Ok(())
    }

    fn try_reset_resolution_on_first_plug_in(
        old_connectivity_len: usize,
        width: usize,
        height: usize,
    ) {
        for _ in 0..10 {
            std::thread::sleep(Duration::from_millis(300));
            if let Ok(reg_connectivity_new) = reg_display_settings::read_reg_connectivity() {
                if reg_connectivity_new.len() != old_connectivity_len {
                    for name in
                        windows::get_device_names(Some(super::AMYUNI_IDD_DEVICE_STRING)).iter()
                    {
                        crate::platform::change_resolution(&name, width, height).ok();
                    }
                    break;
                }
            }
        }
    }

    pub fn plug_in_headless() -> ResultType<()> {
        let mut tm = LAST_PLUG_IN_HEADLESS_TIME.lock().unwrap();
        if let Some(tm) = &mut *tm {
            if tm.elapsed() < Duration::from_secs(3) {
                bail!("Plugging in too frequently.");
            }
        }
        *tm = Some(Instant::now());
        drop(tm);

        let mut is_async = false;
        if let Err(e) = check_install_driver(&mut is_async) {
            log::error!("Failed to install driver: {}", e);
            bail!("Failed to install driver.");
        }

        plug_in_monitor_(true, is_async, Some(Duration::from_millis(3_000)))
    }

    fn ensure_extended_topology(before_displays: usize) {
        if before_displays == 0 {
            return;
        }
        // Give DXGI a short window to reflect the newly attached virtual monitor.
        let mut after_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
        if after_displays > before_displays {
            return;
        }
        for _ in 0..6 {
            std::thread::sleep(Duration::from_millis(100));
            after_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
            if after_displays > before_displays {
                return;
            }
        }
        // Windows CCD can default a newly plugged Amyuni monitor (especially the
        // first one on a 1-physical-monitor host, or a combination cached from an
        // earlier privacy-mode session) to Duplicate/Clone or single-display mode.
        // Force Extend topology so the 1st click immediately exposes a new screen.
        log::info!(
            "Amyuni monitor attached without increasing desktop displays (before={}, after={}); applying SDC_TOPOLOGY_EXTEND",
            before_displays,
            after_displays
        );
        let rc = windows::set_display_topology_extend();
        if rc != 0 {
            log::warn!("SetDisplayConfig(SDC_TOPOLOGY_EXTEND) returned error code {}", rc);
            return;
        }
        for _ in 0..15 {
            std::thread::sleep(Duration::from_millis(100));
            after_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
            if after_displays > before_displays {
                log::info!(
                    "Desktop displays extended successfully (before={}, after={})",
                    before_displays,
                    after_displays
                );
                return;
            }
        }
        log::warn!(
            "Desktop display count remained {} after SDC_TOPOLOGY_EXTEND (before={})",
            after_displays,
            before_displays
        );
    }

    pub fn plug_in_monitor() -> ResultType<()> {
        let mut is_async = false;
        if let Err(e) = check_install_driver(&mut is_async) {
            log::error!("Failed to install driver: {}", e);
            bail!("Failed to install driver.");
        }

        if get_monitor_count() == VIRTUAL_DISPLAY_MAX_COUNT {
            bail!("There are already {VIRTUAL_DISPLAY_MAX_COUNT} monitors plugged in.");
        }

        let before_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);

        // Wait for Windows to actually attach the new virtual display (and retry
        // if the first IOCTL was dropped during fresh IddCx adapter bring-up).
        plug_in_monitor_(true, is_async, Some(Duration::from_secs(3)))?;
        ensure_extended_topology(before_displays);
        Ok(())
    }

    fn privacy_initialization_capturer(reason: &str) -> ResultType<scrap::Capturer> {
        use scrap::TraitCapturer;

        let started = Instant::now();
        // DXGI allows one duplication per output per process. The video service
        // may already own the physical output; observe the monitor we just created.
        let display = scrap::Display::all()?
            .into_iter()
            .find(|display| is_my_display(&display.name()))
            .ok_or_else(|| {
                hbb_common::anyhow::anyhow!("No active Amyuni display during initialization.")
            })?;
        let display_name = display.name();
        let capturer = scrap::Capturer::new(display)?;
        hbb_common::throttled_log!(
            DIAGNOSTIC_LOG_INTERVAL,
            info,
            "First-use DXGI probe created: display={}, reason={}, elapsed={:?}, gdi={}, pixel_readback=false",
            display_name,
            reason,
            started.elapsed(),
            capturer.is_gdi()
        );
        Ok(capturer)
    }

    // Observe independently: session capture may fall back to GDI during initialization.
    fn wait_for_privacy_display_stability() -> ResultType<()> {
        use scrap::TraitCapturer;
        use std::io::ErrorKind;

        let started = Instant::now();
        let mut capturer = privacy_initialization_capturer("initial");
        let mut stable_since = Instant::now();
        while started.elapsed() < PRIVACY_INITIALIZATION_TIMEOUT {
            let capture = match capturer.as_mut() {
                Ok(capture) if !capture.is_gdi() => capture,
                _ => {
                    hbb_common::throttled_log!(
                        DIAGNOSTIC_LOG_INTERVAL, warn,
                        "Cannot observe DXGI initialization (GDI or error: {:?}); retrying within {:?} first-install wait",
                        capturer.as_ref().err(), PRIVACY_INITIALIZATION_TIMEOUT
                    );
                    drop(capturer);
                    std::thread::sleep(PRIVACY_INITIALIZATION_POLL);
                    capturer = privacy_initialization_capturer("retry");
                    stable_since = Instant::now();
                    continue;
                }
            };
            // A static desktop can time out without losing the duplication interface.
            match capture.probe_frame() {
                Ok(()) => {}
                Err(error) if error.kind() == ErrorKind::WouldBlock => {}
                Err(error) if error.kind() == ErrorKind::ConnectionReset => {
                    drop(capturer);
                    capturer = privacy_initialization_capturer("access_lost");
                    stable_since = Instant::now();
                }
                Err(error) => {
                    capturer = Err(error.into());
                    continue;
                }
            }
            if stable_since.elapsed() >= PRIVACY_DISPLAY_STABLE_FOR {
                hbb_common::throttled_log!(
                    DIAGNOSTIC_LOG_INTERVAL,
                    info,
                    "First-use display capture stable for {:?} after {:?}",
                    PRIVACY_DISPLAY_STABLE_FOR,
                    started.elapsed()
                );
                return Ok(());
            }
            std::thread::sleep(PRIVACY_INITIALIZATION_POLL);
        }
        privacy_display_stability_timeout(&capturer)
    }

    fn privacy_display_stability_timeout(capturer: &ResultType<scrap::Capturer>) -> ResultType<()> {
        use scrap::TraitCapturer;

        if matches!(capturer, Ok(capture) if !capture.is_gdi()) {
            bail!("Timed out waiting for display initialization to stabilize.");
        }
        // GDI cannot establish readiness; retain the full-wait fallback only at the deadline.
        hbb_common::throttled_log!(
            DIAGNOSTIC_LOG_INTERVAL, warn,
            "Cannot observe DXGI initialization (GDI or error: {:?}); proceeding after {:?} first-install wait",
            capturer.as_ref().err(), PRIVACY_INITIALIZATION_TIMEOUT
        );
        Ok(())
    }

    fn finish_privacy_initialization() -> ResultType<()> {
        if PRIVACY_INITIALIZATION_PENDING.load(atomic::Ordering::Relaxed) {
            wait_for_privacy_display_stability()?;
            // The full-wait fallback can finish after reset_all removed the output.
            if get_monitor_count() == 0 {
                bail!("No active virtual displays after privacy mode preparation.");
            }
            PRIVACY_INITIALIZATION_PENDING.store(false, atomic::Ordering::Relaxed);
        }
        Ok(())
    }

    fn lock_privacy_preparation<'a>(
        lock: &'a Mutex<()>,
        cancelled: impl Fn() -> bool,
    ) -> ResultType<std::sync::MutexGuard<'a, ()>> {
        // A cancelled first-install worker still finishes initialization. Let retries
        // wait for it, but release cancelled waiters without waiting for the lock.
        loop {
            if cancelled() {
                bail!("Privacy mode preparation cancelled.");
            }
            match lock.try_lock() {
                Ok(preparation) => return Ok(preparation),
                Err(std::sync::TryLockError::WouldBlock) => {
                    std::thread::sleep(PRIVACY_INITIALIZATION_POLL);
                }
                Err(error) => bail!("Privacy mode preparation is unavailable: {}", error),
            }
        }
    }

    fn cleanup_prepared_monitor() -> ResultType<()> {
        let monitor_count = get_monitor_count();
        if monitor_count == 0 {
            // The driver can create an inactive monitor that enumeration misses.
            // Undo its request directly; normal unplug may reject a physical-only layout.
            plug_monitor_(false, None)?;
            return Ok(());
        }
        // Keep single-monitor safety checks here because plug_out_monitor
        // discards driver errors in its bulk-removal loop.
        if VIRTUAL_DISPLAY_COUNT.load(atomic::Ordering::Relaxed) == 0 {
            bail!("The virtual display is managed by other processes.");
        }
        match windows::get_device_names(None).len() {
            0 => return Ok(()),
            1 => bail!("This only virtual display cannot be plugged out."),
            _ => {}
        }
        // Keep preparation serialized until removal is visible to the next attempt.
        plug_monitor_(false, Some(PRIVACY_MONITOR_TIMEOUT))?;
        if get_monitor_count() >= monitor_count {
            bail!("Virtual display count did not decrease after preparation cleanup.");
        }
        Ok(())
    }

    pub fn prepare_privacy_monitor(cancelled: impl Fn() -> bool) -> ResultType<Option<u32>> {
        static PREPARATION_LOCK: Mutex<()> = Mutex::new(());
        let _preparation = lock_privacy_preparation(&PREPARATION_LOCK, &cancelled)?;
        if cancelled() {
            bail!("Privacy mode preparation cancelled.");
        }
        if get_monitor_count() > 0 {
            finish_privacy_initialization()?;
            return Ok(None);
        }
        if windows::get_device_names(None).is_empty() {
            bail!(crate::privacy_mode::NO_PHYSICAL_DISPLAYS);
        }
        let mut is_async = false;
        if check_install_driver(&mut is_async)? {
            PRIVACY_INITIALIZATION_PENDING.store(true, atomic::Ordering::Relaxed);
        }
        if get_monitor_count() == VIRTUAL_DISPLAY_MAX_COUNT {
            bail!("There are already {VIRTUAL_DISPLAY_MAX_COUNT} monitors plugged in.");
        }
        plug_in_monitor_(true, is_async, Some(PRIVACY_MONITOR_TIMEOUT))?;
        // Complete observation even if cancelled, so a retry can reuse the result.
        if let Err(error) = finish_privacy_initialization() {
            let cleanup = cleanup_prepared_monitor();
            hbb_common::throttled_log!(
                DIAGNOSTIC_LOG_INTERVAL,
                error,
                "First-use display initialization failed: {}; cleanup: {:?}",
                error,
                cleanup
            );
            return Err(error);
        }
        if cancelled() {
            cleanup_prepared_monitor()?;
            bail!("Privacy mode preparation cancelled.");
        }
        if get_monitor_count() == 0 {
            if let Err(error) = cleanup_prepared_monitor() {
                bail!(
                    "No active virtual displays; preparation cleanup failed: {}",
                    error
                );
            }
            bail!("No active virtual displays after privacy mode preparation.");
        }
        Ok(Some(PRIVACY_MONITOR_INDEX))
    }

    // `index` the display index to plug out. -1 means plug out all.
    // `force_all` is used to forcibly plug out all virtual displays.
    // `force_one` is used to forcibly plug out one virtual display managed by other processes
    //             if there're no virtual displays managed by RustDesk.
    pub fn plug_out_monitor(index: i32, force_all: bool, force_one: bool) -> ResultType<()> {
        let plug_out_all = index == super::IDD_PLUG_OUT_ALL_INDEX;
        // If `plug_out_all and force_all` is true, forcibly plug out all virtual displays.
        // Though the driver may be controlled by other processes,
        // we still forcibly plug out all virtual displays.
        //
        // 1. RustDesk plug in 2 virtual displays. (RustDesk)
        // 2. Other process plug out all virtual displays. (User manually)
        // 3. Other process plug in 1 virtual display. (User manually)
        // 4. RustDesk plug out all virtual displays in this call. (RustDesk disconnect)
        //
        // This is not a normal scenario, RustDesk will plug out virtual display unexpectedly.
        let mut plug_in_count = VIRTUAL_DISPLAY_COUNT.load(atomic::Ordering::Relaxed);
        let amyuni_count = get_monitor_count();
        if !plug_out_all {
            if plug_in_count == 0 && amyuni_count > 0 {
                if force_one {
                    plug_in_count = 1;
                } else {
                    bail!("The virtual display is managed by other processes.");
                }
            }
        } else {
            // Ignore the message if trying to plug out all virtual displays.
        }

        let all_count = windows::get_device_names(None).len();
        let mut to_plug_out_count = match all_count {
            0 => return Ok(()),
            1 => {
                if plug_in_count == 0 {
                    bail!("No virtual displays to plug out.")
                } else {
                    if force_all {
                        1
                    } else {
                        bail!("This only virtual display cannot be plugged out.")
                    }
                }
            }
            _ => {
                if all_count == plug_in_count {
                    if force_all {
                        all_count
                    } else {
                        all_count - 1
                    }
                } else {
                    plug_in_count
                }
            }
        };
        if to_plug_out_count != 0 && !plug_out_all {
            to_plug_out_count = 1;
        }

        for _i in 0..to_plug_out_count {
            let _ = plug_monitor_(false, None);
        }
        // When no virtual displays remain active, uninstall the Amyuni IddCx
        // adapter so Windows immediately restores hardware cursor planes (no
        // software-cursor ghosting) and never accumulates duplicate devices.
        if get_monitor_count() == 0 {
            log::info!("All Amyuni virtual displays removed; uninstalling virtual display driver");
            let _ = uninstall_driver();
        }
        Ok(())
    }

    fn should_unplug_privacy_monitor(name: &str, active: &[String]) -> ResultType<bool> {
        let found = active
            .iter()
            .any(|device| windows::is_device_name(device, name));
        // The Amyuni unplug request takes no monitor identifier.
        if found && active.len() > 1 {
            bail!("Cannot select {name} among multiple active Amyuni displays");
        }
        Ok(found)
    }

    pub(crate) fn recover_privacy_monitor(name: &str) -> ResultType<()> {
        let active = windows::get_device_names(Some(super::AMYUNI_IDD_DEVICE_STRING));
        if !should_unplug_privacy_monitor(name, &active)? {
            return Ok(());
        }
        plug_monitor_(false, Some(PRIVACY_MONITOR_TIMEOUT))?;
        if is_my_display(name) {
            bail!("Privacy mode display {name} is still attached");
        }
        Ok(())
    }

    #[inline]
    pub fn get_monitor_count() -> usize {
        windows::get_device_names(Some(super::AMYUNI_IDD_DEVICE_STRING)).len()
    }

    #[inline]
    pub fn is_my_display(name: &str) -> bool {
        windows::get_device_names(Some(super::AMYUNI_IDD_DEVICE_STRING))
            .iter()
            .any(|s| windows::is_device_name(s, name))
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use std::sync::mpsc::{channel, RecvTimeoutError};

        #[test]
        fn restart_unplugs_only_the_recorded_amyuni_display() {
            let saved = r"\\.\DISPLAY2";
            let display = format!("{saved}\0");
            let other = String::from("\\\\.\\DISPLAY3\0");
            let should_unplug = |active: &[String]| should_unplug_privacy_monitor(saved, active);
            assert!(should_unplug(std::slice::from_ref(&display)).unwrap());
            assert!(!should_unplug(&[]).unwrap());
            assert!(!should_unplug(std::slice::from_ref(&other)).unwrap());
            assert!(!should_unplug(&[other.clone(), String::from("\\\\.\\DISPLAY4\0")]).unwrap());
            assert!(should_unplug(&[display, other]).is_err());
        }

        #[test]
        fn privacy_preparation_waits_and_can_be_cancelled() {
            const PENDING_CHECK: Duration = Duration::from_millis(100);
            const COMPLETION_TIMEOUT: Duration = Duration::from_secs(2);
            for cancel in [false, true] {
                let lock = Mutex::new(());
                let mut held = Some(lock.lock().unwrap());
                let cancelled = atomic::AtomicBool::new(false);
                let (sender, receiver) = channel();
                std::thread::scope(|scope| {
                    scope.spawn(|| {
                        let result = lock_privacy_preparation(&lock, || {
                            cancelled.load(atomic::Ordering::Relaxed)
                        })
                        .map(|_| ());
                        sender.send(result).unwrap();
                    });
                    assert!(matches!(
                        receiver.recv_timeout(PENDING_CHECK),
                        Err(RecvTimeoutError::Timeout)
                    ));
                    if cancel {
                        cancelled.store(true, atomic::Ordering::Relaxed);
                    } else {
                        drop(held.take());
                    }
                    let result = receiver.recv_timeout(COMPLETION_TIMEOUT).unwrap();
                    if cancel {
                        assert!(result.unwrap_err().to_string().contains("cancelled"));
                    } else {
                        result.unwrap();
                    }
                });
            }
        }
    }
}

pub mod solunar_vdd {
    use super::windows;
    use crate::platform::win_device;
    use hbb_common::{bail, lazy_static, log, ResultType};
    use std::{
        os::windows::process::CommandExt,
        path::PathBuf,
        process::Command,
        sync::{
            atomic::{AtomicBool, Ordering},
            Arc, Mutex,
        },
        time::{Duration, Instant},
    };
    use winapi::shared::guiddef::GUID;

    const INF_REL_PATH: &str = r#"solunar_vdd\SolunarVDD.inf"#;
    const CER_REL_PATH: &str = r#"solunar_vdd\SolunarVDD.cer"#;
    const HARDWARE_ID: &str = r#"Root\SolunarDesk\SolunarVDD"#;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    // Matches GUID_DEVINTERFACE_SOLUNAR_VDD in drivers/solunar_vdd/Common/Include/solunarvdd-ioctl.h
    // {7c9b3a41-6e2d-4f88-9b5a-2c4e8d1a90f3}
    const INTERFACE_GUID: GUID = GUID {
        Data1: 0x7c9b3a41,
        Data2: 0x6e2d,
        Data3: 0x4f88,
        Data4: [0x9b, 0x5a, 0x2c, 0x4e, 0x8d, 0x1a, 0x90, 0xf3],
    };

    // CTL_CODE(FILE_DEVICE_UNKNOWN (0x22), func, METHOD_BUFFERED (0), FILE_ANY_ACCESS (0))
    const IOCTL_ADD_VIRTUAL_DISPLAY: u32 = 0x0022_2000;
    const IOCTL_REMOVE_VIRTUAL_DISPLAY: u32 = 0x0022_2004;
    const IOCTL_SET_RENDER_ADAPTER: u32 = 0x0022_2008;
    #[allow(dead_code)]
    const IOCTL_GET_WATCHDOG: u32 = 0x0022_200C;
    const IOCTL_DRIVER_PING: u32 = 0x0022_2220;
    const IOCTL_GET_PROTOCOL_VERSION: u32 = 0x0022_23FC;

    const VIRTUAL_DISPLAY_MAX_COUNT: usize = 4;
    const DEFAULT_WIDTH: u32 = 1920;
    const DEFAULT_HEIGHT: u32 = 1080;
    const DEFAULT_REFRESH_RATE: u32 = 60;

    #[repr(C)]
    #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
    pub struct Luid {
        pub low_part: u32,
        pub high_part: i32,
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct VirtualDisplayAddParams {
        width: u32,
        height: u32,
        refresh_rate: u32,
        monitor_guid: GUID,
        device_name: [u8; 14],
        serial_number: [u8; 14],
    }

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct VirtualDisplayRemoveParams {
        monitor_guid: GUID,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Debug, Default)]
    struct VirtualDisplayAddOut {
        adapter_luid: Luid,
        target_id: u32,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Debug, Default)]
    struct VirtualDisplaySetRenderAdapterParams {
        adapter_luid: Luid,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Debug, Default)]
    #[allow(dead_code)]
    struct VirtualDisplayGetWatchdogOut {
        timeout: u32,
        countdown: u32,
    }

    #[repr(C)]
    #[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
    pub struct ProtocolVersion {
        pub major: u8,
        pub minor: u8,
        pub incremental: u8,
        pub test_build: u8,
    }

    #[derive(Clone, Copy)]
    struct TrackedMonitor {
        index: u32,
        guid: GUID,
        #[allow(dead_code)]
        adapter_luid: Luid,
        #[allow(dead_code)]
        target_id: u32,
    }

    #[derive(Default)]
    struct SolunarVddState {
        monitors: Vec<TrackedMonitor>,
        next_index: u32,
        last_headless_plug_in: Option<Instant>,
        last_gdi_self_heal: Option<Instant>,
    }

    static WATCHDOG_STARTED: AtomicBool = AtomicBool::new(false);
    static WATCHDOG_ACTIVE: AtomicBool = AtomicBool::new(false);

    lazy_static::lazy_static! {
        static ref OP_LOCK: Arc<Mutex<()>> = Default::default();
        static ref INSTALL_LOCK: Arc<Mutex<()>> = Default::default();
        static ref IOCTL_LOCK: Arc<Mutex<()>> = Default::default();
        static ref STATE: Arc<Mutex<SolunarVddState>> = Arc::new(Mutex::new(SolunarVddState::default()));
    }

    /// Win32 error codes commonly returned while a newly installed UMDF2 / IddCx
    /// driver is still completing PnP start and `IddCxAdapterInitAsync`.
    fn is_transient_vdd_startup_error(err: &win_device::DeviceError) -> bool {
        let win_device::DeviceError::WinApiLastErr(_, e2) = err else {
            return false;
        };
        matches!(
            e2.raw_os_error(),
            Some(
                1       // ERROR_INVALID_FUNCTION
                | 2     // ERROR_FILE_NOT_FOUND
                | 3     // ERROR_PATH_NOT_FOUND
                | 21    // ERROR_NOT_READY
                | 22    // ERROR_BAD_COMMAND
                | 31    // ERROR_GEN_FAILURE
                | 32    // ERROR_SHARING_VIOLATION
                | 170   // ERROR_BUSY
                | 259   // ERROR_NO_MORE_ITEMS
                | 1167  // ERROR_DEVICE_NOT_CONNECTED
            )
        )
    }

    fn wait_for_driver_ready(timeout: Duration) {
        let start = Instant::now();
        loop {
            match send_ioctl(IOCTL_DRIVER_PING, &[], 0) {
                Ok(_) => {
                    log::info!(
                        "SolunarVDD device interface ready after {:?}",
                        start.elapsed()
                    );
                    return;
                }
                Err(e) if is_transient_vdd_startup_error(&e) && start.elapsed() < timeout => {
                    std::thread::sleep(Duration::from_millis(150));
                }
                Err(e) => {
                    log::warn!(
                        "SolunarVDD readiness wait ended after {:?}: {}",
                        start.elapsed(),
                        e
                    );
                    return;
                }
            }
        }
    }

    #[inline]
    unsafe fn struct_as_bytes<T: Copy>(val: &T) -> &[u8] {
        std::slice::from_raw_parts((val as *const T) as *const u8, std::mem::size_of::<T>())
    }

    fn uuid_to_guid(u: uuid::Uuid) -> GUID {
        let (d1, d2, d3, d4) = u.as_fields();
        GUID {
            Data1: d1,
            Data2: d2,
            Data3: d3,
            Data4: *d4,
        }
    }

    fn fill_ascii_fixed<const N: usize>(src: &str) -> [u8; N] {
        let mut buf = [0u8; N];
        let bytes = src.as_bytes();
        let len = bytes.len().min(N.saturating_sub(1));
        buf[..len].copy_from_slice(&bytes[..len]);
        buf
    }

    fn find_driver_file(rel: &str) -> Option<PathBuf> {
        let exe = std::env::current_exe().ok()?;
        let dir = exe.parent()?;
        let path = dir.join(rel);
        if path.exists() {
            Some(path)
        } else {
            None
        }
    }

    pub fn is_driver_installed() -> bool {
        windows::get_display_drivers()
            .iter()
            .any(|(s, c)| s == super::SOLUNAR_VDD_DEVICE_STRING && *c == 0)
    }

    pub fn is_available() -> bool {
        if crate::platform::windows::is_msix_packaged() {
            return false;
        }
        is_driver_installed() || find_driver_file(INF_REL_PATH).is_some()
    }

    fn import_cert_if_present() {
        let Some(cer_path) = find_driver_file(CER_REL_PATH) else {
            return;
        };
        for store in ["Root", "TrustedPublisher"] {
            match Command::new("certutil")
                .args(["-addstore", "-f", store])
                .arg(&cer_path)
                .creation_flags(CREATE_NO_WINDOW)
                .output()
            {
                Ok(out) if out.status.success() => {
                    log::info!("Imported SolunarVDD certificate into LocalMachine\\{}", store);
                }
                Ok(out) => {
                    log::warn!(
                        "certutil -addstore {} returned {}: {}",
                        store,
                        out.status,
                        String::from_utf8_lossy(&out.stderr).trim()
                    );
                }
                Err(e) => {
                    log::warn!("Failed to run certutil for {}: {}", store, e);
                }
            }
        }
    }

    /// Deletes any previously staged `solunarvdd.inf` packages (`oemXX.inf`) from the
    /// Windows Driver Store so an older version (e.g. `0.6.10.0`) cannot linger or
    /// outrank a newly installed driver package (`0.6.10.1+`).
    fn purge_driver_store_packages() {
        let out = match Command::new("pnputil")
            .args(["/enum-drivers"])
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        {
            Ok(o) => o,
            Err(e) => {
                log::warn!("pnputil /enum-drivers failed: {}", e);
                return;
            }
        };
        let text = String::from_utf8_lossy(&out.stdout);
        let mut current_oem: Option<String> = None;
        let mut oem_list: Vec<String> = Vec::new();
        for raw_line in text.lines() {
            let line = raw_line.trim();
            if line.is_empty() {
                current_oem = None;
                continue;
            }
            if let Some((_, val)) = line.split_once(':') {
                let v = val.trim();
                let lower = v.to_ascii_lowercase();
                if lower.starts_with("oem") && lower.ends_with(".inf") {
                    current_oem = Some(v.to_string());
                } else if lower == "solunarvdd.inf" {
                    if let Some(oem) = current_oem.take() {
                        oem_list.push(oem);
                    }
                }
            }
        }
        for oem in oem_list {
            match Command::new("pnputil")
                .args(["/delete-driver", &oem, "/uninstall", "/force"])
                .creation_flags(CREATE_NO_WINDOW)
                .output()
            {
                Ok(del) if del.status.success() => {
                    log::info!("Purged old SolunarVDD Driver Store package: {}", oem);
                }
                Ok(del) => {
                    log::warn!(
                        "pnputil /delete-driver {} returned {}: {}",
                        oem,
                        del.status,
                        String::from_utf8_lossy(&del.stdout).trim()
                    );
                }
                Err(e) => {
                    log::warn!("Failed to run pnputil /delete-driver {}: {}", oem, e);
                }
            }
        }
    }

    pub fn install_driver() -> ResultType<()> {
        if crate::platform::windows::is_msix_packaged() {
            bail!("SolunarVDD is disabled in MSIX builds.");
        }
        let _l = INSTALL_LOCK.lock().unwrap();
        import_cert_if_present();
        let Some(inf_path) = find_driver_file(INF_REL_PATH) else {
            bail!("SolunarVDD driver INF not found ({INF_REL_PATH}).");
        };
        let inf_str = inf_path.to_string_lossy().to_string();

        // Remove any older SolunarVDD packages from the Windows Driver Store first
        // so Windows cannot keep binding ROOT\DISPLAY\0001 to a stale 0.6.10.0 oemXX.inf.
        purge_driver_store_packages();

        // Stage the new INF into the Driver Store and immediately apply it to any
        // matching present device.
        match Command::new("pnputil")
            .args(["/add-driver", &inf_str, "/install"])
            .creation_flags(CREATE_NO_WINDOW)
            .output()
        {
            Ok(out) if out.status.success() => {
                log::info!("pnputil /add-driver /install succeeded for {}", inf_str);
            }
            Ok(out) => {
                log::warn!(
                    "pnputil /add-driver /install returned {}: {}",
                    out.status,
                    String::from_utf8_lossy(&out.stdout).trim()
                );
            }
            Err(e) => {
                log::warn!("Failed to run pnputil /add-driver: {}", e);
            }
        }

        let mut reboot_required = false;
        if is_driver_installed() {
            log::info!(
                "Updating existing SolunarVDD driver via SetupAPI (INSTALLFLAG_FORCE): {}",
                inf_str
            );
            unsafe {
                win_device::update_driver(&inf_str, HARDWARE_ID, &mut reboot_required)?;
            }
        } else {
            log::info!("Installing SolunarVDD driver via SetupAPI: {}", inf_str);
            unsafe {
                win_device::install_driver(&inf_str, HARDWARE_ID, &mut reboot_required)?;
            }
        }
        Ok(())
    }

    pub fn check_install_driver() -> ResultType<bool> {
        if crate::platform::windows::is_msix_packaged() {
            bail!("SolunarVDD is disabled in MSIX builds.");
        }
        let _l = INSTALL_LOCK.lock().unwrap();
        if is_driver_installed() {
            return Ok(false);
        }
        import_cert_if_present();
        let Some(inf_path) = find_driver_file(INF_REL_PATH) else {
            bail!("SolunarVDD driver INF not found ({INF_REL_PATH}).");
        };
        let inf_str = inf_path.to_string_lossy().to_string();
        log::info!("Installing SolunarVDD driver via SetupAPI: {}", inf_str);
        let mut reboot_required = false;
        unsafe {
            win_device::install_driver(&inf_str, HARDWARE_ID, &mut reboot_required)?;
        }
        Ok(true)
    }

    pub fn uninstall_driver() -> ResultType<()> {
        let _ = reset_all();
        let _l = INSTALL_LOCK.lock().unwrap();
        log::info!("Uninstalling SolunarVDD driver via SetupAPI");
        let mut reboot_required = false;
        unsafe {
            win_device::uninstall_driver(HARDWARE_ID, &mut reboot_required)?;
        }
        purge_driver_store_packages();
        Ok(())
    }

    fn send_ioctl(
        control_code: u32,
        inbuf: &[u8],
        outbuf_max_len: usize,
    ) -> Result<Vec<u8>, win_device::DeviceError> {
        let _l = IOCTL_LOCK.lock().unwrap();
        unsafe {
            win_device::device_io_control(&INTERFACE_GUID, control_code, inbuf, outbuf_max_len)
        }
    }

    pub fn ping_driver() -> ResultType<()> {
        send_ioctl(IOCTL_DRIVER_PING, &[], 0)?;
        Ok(())
    }

    pub fn get_protocol_version() -> ResultType<ProtocolVersion> {
        let out = send_ioctl(
            IOCTL_GET_PROTOCOL_VERSION,
            &[],
            std::mem::size_of::<ProtocolVersion>(),
        )?;
        if out.len() < std::mem::size_of::<ProtocolVersion>() {
            bail!(
                "SolunarVDD protocol version response too short: {} bytes",
                out.len()
            );
        }
        Ok(ProtocolVersion {
            major: out[0],
            minor: out[1],
            incremental: out[2],
            test_build: out[3],
        })
    }

    fn ensure_watchdog_thread() {
        WATCHDOG_ACTIVE.store(true, Ordering::SeqCst);
        if WATCHDOG_STARTED
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
        {
            std::thread::Builder::new()
                .name("solunar-vdd-watchdog".into())
                .spawn(|| {
                    let mut no_remote_ticks: u32 = 0;
                    loop {
                        std::thread::sleep(Duration::from_secs(1));
                        if !WATCHDOG_ACTIVE.load(Ordering::Acquire) {
                            no_remote_ticks = 0;
                            continue;
                        }
                        let remote_count = crate::server::AUTHED_CONNS
                            .lock()
                            .unwrap()
                            .iter()
                            .filter(|c| c.conn_type == crate::server::AuthConnType::Remote)
                            .count();
                        if remote_count == 0 {
                            no_remote_ticks = no_remote_ticks.saturating_add(1);
                            if no_remote_ticks >= 10 {
                                log::warn!(
                                    "SolunarVDD watchdog detected {}s with 0 remote sessions; forcing virtual display & privacy reset",
                                    no_remote_ticks
                                );
                                no_remote_ticks = 0;
                                let _ = reset_all();
                                continue;
                            }
                        } else {
                            no_remote_ticks = 0;
                        }
                        if let Err(e) = ping_driver() {
                            log::debug!("SolunarVDD watchdog ping failed: {}", e);
                        }
                    }
                })
                .ok();
        }
    }

    fn ensure_extended_topology(before_displays: usize, adapter_luid: Luid, target_id: u32) {
        let mut after_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
        if after_displays > before_displays {
            return;
        }
        for _ in 0..6 {
            std::thread::sleep(Duration::from_millis(100));
            after_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
            if after_displays > before_displays {
                return;
            }
        }
        log::info!(
            "SolunarVDD monitor attached without increasing desktop displays (before={}, after={}, target_id={}); activating CCD path",
            before_displays,
            after_displays,
            target_id
        );
        // Explicitly activate the newly arrived IddCx target via QDC_ALL_PATHS +
        // SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES | SDC_APPLY | SDC_SAVE_TO_DATABASE.
        // Falls back to SDC_TOPOLOGY_EXTEND | SDC_APPLY if target_id is unavailable.
        let mut applied = false;
        let mut last_rc = 0;
        for attempt in 1..=8 {
            after_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
            if after_displays > before_displays {
                return;
            }
            last_rc = if target_id != 0 {
                let rc = windows::activate_display_target(
                    adapter_luid.low_part,
                    adapter_luid.high_part,
                    target_id,
                );
                if rc == 0 {
                    0
                } else {
                    log::debug!(
                        "activate_display_target(target_id={}) attempt {} returned {}; trying SDC_TOPOLOGY_EXTEND",
                        target_id,
                        attempt,
                        rc
                    );
                    windows::set_display_topology_extend()
                }
            } else {
                windows::set_display_topology_extend()
            };
            if last_rc == 0 {
                applied = true;
                if attempt > 1 {
                    log::info!(
                        "CCD virtual display activation succeeded on attempt {}",
                        attempt
                    );
                }
                for _ in 0..15 {
                    std::thread::sleep(Duration::from_millis(100));
                    after_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
                    if after_displays > before_displays {
                        return;
                    }
                }
                continue;
            }
            log::debug!(
                "CCD virtual display activation attempt {} returned error code {}; retrying...",
                attempt,
                last_rc
            );
            std::thread::sleep(Duration::from_millis(350));
        }
        if !applied {
            log::warn!(
                "CCD virtual display activation failed after retries (last error code {})",
                last_rc
            );
        }
    }

    /// Best-effort enable Windows HDR (Advanced Color) on a newly attached SolunarVDD target.
    fn try_enable_hdr_for_target(adapter_luid: Luid, target_id: u32) {
        #[repr(C)]
        struct DisplayConfigDeviceInfoHeader {
            info_type: i32,
            size: u32,
            adapter_id: Luid,
            id: u32,
        }
        #[repr(C)]
        struct DisplayConfigSetAdvancedColorState {
            header: DisplayConfigDeviceInfoHeader,
            value: u32,
        }
        const DISPLAYCONFIG_DEVICE_INFO_SET_ADVANCED_COLOR_STATE: i32 = 10;
        #[link(name = "user32")]
        extern "system" {
            fn DisplayConfigSetDeviceInfo(request_packet: *const std::ffi::c_void) -> i32;
        }
        let req = DisplayConfigSetAdvancedColorState {
            header: DisplayConfigDeviceInfoHeader {
                info_type: DISPLAYCONFIG_DEVICE_INFO_SET_ADVANCED_COLOR_STATE,
                size: std::mem::size_of::<DisplayConfigSetAdvancedColorState>() as u32,
                adapter_id: adapter_luid,
                id: target_id,
            },
            value: 1,
        };
        let rc = unsafe { DisplayConfigSetDeviceInfo(&req as *const _ as *const std::ffi::c_void) };
        if rc == 0 {
            log::info!(
                "Enabled Windows HDR (Advanced Color) on SolunarVDD target {}",
                target_id
            );
        } else {
            log::debug!(
                "DisplayConfigSetDeviceInfo(enable HDR) for target {} returned {}",
                target_id,
                rc
            );
        }
    }

    /// Retroactively enables Windows HDR (Advanced Color) on all currently tracked
    /// SolunarVDD targets (e.g. when the viewer toggles HDR ON after connecting).
    pub fn enable_hdr_on_all_monitors() {
        let targets: Vec<(Luid, u32)> = {
            let st = STATE.lock().unwrap();
            st.monitors
                .iter()
                .filter(|m| m.target_id != 0)
                .map(|m| (m.adapter_luid, m.target_id))
                .collect()
        };
        if targets.is_empty() {
            return;
        }
        std::thread::spawn(move || {
            for (luid, target_id) in targets {
                try_enable_hdr_for_target(luid, target_id);
            }
        });
    }

    /// Scores a DXGI adapter for SolunarVDD rendering.
    /// Priority: Discrete NV > Discrete AMD > Discrete Intel > Other Discrete > iGPU AMD > iGPU Intel > Other iGPU.
    /// Uses authoritative D3D12 UMA detection when available so modern AMD/Intel iGPUs with 2-4GB
    /// shared UMA memory are never misclassified as discrete GPUs; falls back to VRAM heuristic only
    /// when `is_uma` is `None`. Skips software/WARP adapters (VendorId 0x1414 or flag 0x2).
    fn score_dxgi_adapter(
        vendor_id: u32,
        dedicated_vram: usize,
        flags: u32,
        is_uma: Option<bool>,
    ) -> Option<(u8, usize)> {
        if vendor_id == 0x1414 || (flags & 0x2) != 0 {
            return None;
        }
        let is_discrete = match is_uma {
            Some(uma) => !uma,
            None => dedicated_vram >= 512 * 1024 * 1024,
        };
        let rank = match (is_discrete, vendor_id) {
            (true, 0x10DE) => 50,
            (true, 0x1002) => 45,
            (true, 0x8086) => 40,
            (true, _) => 35,
            (false, 0x1002) => 20,
            (false, 0x8086) => 15,
            (false, _) => 10,
        };
        Some((rank, dedicated_vram))
    }

    fn select_best_render_adapter() -> Option<(Luid, String, usize)> {
        use ::windows::Win32::Graphics::Dxgi::{CreateDXGIFactory1, IDXGIFactory1};

        let factory: IDXGIFactory1 = unsafe { CreateDXGIFactory1().ok()? };
        let mut best: Option<((u8, usize), Luid, String, usize)> = None;
        let mut idx = 0u32;
        loop {
            let adapter = match unsafe { factory.EnumAdapters1(idx) } {
                Ok(a) => a,
                Err(_) => break,
            };
            idx += 1;
            let Ok(desc) = (unsafe { adapter.GetDesc1() }) else {
                continue;
            };
            let vram = desc.DedicatedVideoMemory;
            let luid_i64 = ((desc.AdapterLuid.HighPart as i64) << 32)
                | (desc.AdapterLuid.LowPart as u32 as i64);
            if !scrap::is_physical_render_adapter(luid_i64) {
                continue;
            }
            let is_uma = scrap::query_adapter_is_uma(luid_i64);
            let Some(score) = score_dxgi_adapter(desc.VendorId, vram, desc.Flags, is_uma) else {
                continue;
            };
            let name_len = desc
                .Description
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(desc.Description.len());
            let name = String::from_utf16_lossy(&desc.Description[..name_len]);
            let luid = Luid {
                low_part: desc.AdapterLuid.LowPart,
                high_part: desc.AdapterLuid.HighPart,
            };
            if best.as_ref().map(|b| score > b.0).unwrap_or(true) {
                best = Some((score, luid, name, vram));
            }
        }
        best.map(|(_, luid, name, vram)| (luid, name, vram))
    }

    pub fn set_best_render_adapter() {
        set_best_render_adapter_with_timeout(Duration::from_secs(3));
    }

    fn set_best_render_adapter_with_timeout(timeout: Duration) {
        let Some((adapter_luid, name, vram)) = select_best_render_adapter() else {
            log::debug!("SolunarVDD: no eligible DXGI hardware render adapter found");
            return;
        };
        let params = VirtualDisplaySetRenderAdapterParams { adapter_luid };
        let start = Instant::now();
        loop {
            match send_ioctl(
                IOCTL_SET_RENDER_ADAPTER,
                unsafe { struct_as_bytes(&params) },
                0,
            ) {
                Ok(_) => {
                    log::info!(
                        "SolunarVDD bound render adapter to '{}' ({} MB VRAM, LUID={:#x}:{:#x})",
                        name,
                        vram / (1024 * 1024),
                        adapter_luid.high_part,
                        adapter_luid.low_part
                    );
                    return;
                }
                Err(e) if is_transient_vdd_startup_error(&e) && start.elapsed() < timeout => {
                    std::thread::sleep(Duration::from_millis(150));
                    continue;
                }
                Err(e) => {
                    log::warn!(
                        "SolunarVDD IOCTL_SET_RENDER_ADAPTER for '{}' failed: {}",
                        name,
                        e
                    );
                    return;
                }
            }
        }
    }

    fn add_virtual_display(width: u32, height: u32, refresh_rate: u32) -> ResultType<u32> {
        let _op = OP_LOCK.lock().unwrap();
        let fresh_install = check_install_driver()?;
        if fresh_install {
            wait_for_driver_ready(Duration::from_secs(12));
        }
        set_best_render_adapter_with_timeout(if fresh_install {
            Duration::from_secs(12)
        } else {
            Duration::from_secs(3)
        });
        if get_monitor_count() >= VIRTUAL_DISPLAY_MAX_COUNT {
            bail!("There are already {VIRTUAL_DISPLAY_MAX_COUNT} monitors plugged in.");
        }
        let w = if width > 0 { width } else { DEFAULT_WIDTH };
        let h = if height > 0 { height } else { DEFAULT_HEIGHT };
        let hz = if refresh_rate > 0 {
            refresh_rate
        } else {
            DEFAULT_REFRESH_RATE
        };

        let before_displays = scrap::Display::all().map(|d| d.len()).unwrap_or(0);
        let before_vdd = get_monitor_count();
        let monitor_guid = uuid_to_guid(uuid::Uuid::new_v4());
        let idx = {
            let mut st = STATE.lock().unwrap();
            let idx = st.next_index;
            st.next_index = st.next_index.wrapping_add(1);
            idx
        };
        let params = VirtualDisplayAddParams {
            width: w,
            height: h,
            refresh_rate: hz,
            monitor_guid,
            device_name: fill_ascii_fixed("SolunarVDD"),
            serial_number: fill_ascii_fixed(&format!("SLN{:04}", idx % 10000)),
        };

        let start = Instant::now();
        let timeout = if fresh_install {
            Duration::from_secs(12)
        } else {
            Duration::from_secs(5)
        };
        let out_bytes = loop {
            match send_ioctl(
                IOCTL_ADD_VIRTUAL_DISPLAY,
                unsafe { struct_as_bytes(&params) },
                std::mem::size_of::<VirtualDisplayAddOut>(),
            ) {
                Ok(bytes) => break bytes,
                Err(e) if is_transient_vdd_startup_error(&e) && start.elapsed() < timeout => {
                    std::thread::sleep(Duration::from_millis(150));
                    continue;
                }
                Err(e) => return Err(e.into()),
            }
        };

        let add_out = if out_bytes.len() >= std::mem::size_of::<VirtualDisplayAddOut>() {
            unsafe { std::ptr::read_unaligned(out_bytes.as_ptr() as *const VirtualDisplayAddOut) }
        } else {
            VirtualDisplayAddOut::default()
        };

        {
            let mut st = STATE.lock().unwrap();
            st.monitors.push(TrackedMonitor {
                index: idx,
                guid: monitor_guid,
                adapter_luid: add_out.adapter_luid,
                target_id: add_out.target_id,
            });
        }
        // Start watchdog pings immediately BEFORE waiting/activating CCD so the
        // driver's 3-second watchdog cannot auto-disconnect the newly attached
        // monitor while first-time CCD activation is still running.
        ensure_watchdog_thread();
        let _ = ping_driver();

        // Wait briefly for Windows to auto-activate the newly attached virtual display.
        // If Windows leaves the first virtual monitor inactive/unextended, do not block
        // for 3s on DISPLAY_DEVICE_ACTIVE; invoke ensure_extended_topology promptly.
        let wait_start = Instant::now();
        while wait_start.elapsed() < Duration::from_millis(500) {
            if get_monitor_count() > before_vdd {
                break;
            }
            std::thread::sleep(Duration::from_millis(40));
        }
        ensure_extended_topology(before_displays, add_out.adapter_luid, add_out.target_id);

        if scrap::dxgi::hdr::HDR10_REQUESTED.load(Ordering::Relaxed) && add_out.target_id != 0 {
            let luid = add_out.adapter_luid;
            let target_id = add_out.target_id;
            std::thread::spawn(move || {
                std::thread::sleep(Duration::from_millis(300));
                try_enable_hdr_for_target(luid, target_id);
            });
        }

        log::info!(
            "SolunarVDD plugged in monitor idx={} ({}x{}@{}Hz, target_id={})",
            idx,
            w,
            h,
            hz,
            add_out.target_id
        );
        Ok(idx)
    }

    fn remove_virtual_display_guid(guid: GUID) -> ResultType<()> {
        let params = VirtualDisplayRemoveParams { monitor_guid: guid };
        send_ioctl(
            IOCTL_REMOVE_VIRTUAL_DISPLAY,
            unsafe { struct_as_bytes(&params) },
            0,
        )?;
        Ok(())
    }

    pub fn plug_in_headless() -> ResultType<()> {
        {
            let mut st = STATE.lock().unwrap();
            if let Some(tm) = st.last_headless_plug_in {
                if tm.elapsed() < Duration::from_secs(10) {
                    bail!("Plugging in too frequently.");
                }
            }
            st.last_headless_plug_in = Some(Instant::now());
        }
        add_virtual_display(DEFAULT_WIDTH, DEFAULT_HEIGHT, DEFAULT_REFRESH_RATE)?;
        Ok(())
    }

    pub fn try_self_heal_on_gdi_fallback(reason: &str) -> ResultType<bool> {
        if !is_available() || get_monitor_count() > 0 {
            return Ok(false);
        }
        {
            let mut st = STATE.lock().unwrap();
            if let Some(tm) = st.last_gdi_self_heal {
                if tm.elapsed() < Duration::from_secs(30) {
                    return Ok(false);
                }
            }
            st.last_gdi_self_heal = Some(Instant::now());
        }
        log::info!(
            "Headless host degraded to GDI ({}), attaching SolunarVDD for self-healing",
            reason
        );
        add_virtual_display(DEFAULT_WIDTH, DEFAULT_HEIGHT, DEFAULT_REFRESH_RATE)?;
        Ok(true)
    }

    pub fn plug_in_monitor(modes: Vec<virtual_display::MonitorMode>) -> ResultType<()> {
        let (w, h, hz) = modes
            .first()
            .map(|m| (m.width, m.height, m.sync))
            .unwrap_or((DEFAULT_WIDTH, DEFAULT_HEIGHT, DEFAULT_REFRESH_RATE));
        add_virtual_display(w, h, hz)?;
        Ok(())
    }

    pub fn plug_in_peer_request(
        modes: Vec<Vec<virtual_display::MonitorMode>>,
    ) -> ResultType<Vec<u32>> {
        let mut indices = Vec::new();
        if modes.is_empty() {
            indices.push(add_virtual_display(
                DEFAULT_WIDTH,
                DEFAULT_HEIGHT,
                DEFAULT_REFRESH_RATE,
            )?);
            return Ok(indices);
        }
        for m in modes.iter() {
            let (w, h, hz) = m
                .first()
                .map(|mode| (mode.width, mode.height, mode.sync))
                .unwrap_or((DEFAULT_WIDTH, DEFAULT_HEIGHT, DEFAULT_REFRESH_RATE));
            indices.push(add_virtual_display(w, h, hz)?);
        }
        Ok(indices)
    }

    pub fn plug_out_monitor(index: i32, force_all: bool, _force_one: bool) -> ResultType<()> {
        let _op = OP_LOCK.lock().unwrap();
        let all_count = windows::get_device_names(None).len();
        // On lock screen / Winlogon / display power-off, GDI may report 0 displays.
        // When `force_all` is set (e.g. session disconnect cleanup), we must still
        // unplug all tracked monitors and stop the watchdog.
        if all_count == 0 && !force_all {
            return Ok(());
        }
        let plug_out_all = index == super::IDD_PLUG_OUT_ALL_INDEX;
        let to_remove: Vec<TrackedMonitor> = {
            let mut st = STATE.lock().unwrap();
            if st.monitors.is_empty() {
                if force_all {
                    WATCHDOG_ACTIVE.store(false, Ordering::SeqCst);
                }
                return Ok(());
            }
            if all_count == 1 && !force_all {
                bail!("This only virtual display cannot be plugged out.");
            }
            if plug_out_all {
                let max_remove = if all_count <= st.monitors.len() && !force_all {
                    st.monitors.len().saturating_sub(1)
                } else {
                    st.monitors.len()
                };
                let split_at = st.monitors.len().saturating_sub(max_remove);
                st.monitors.split_off(split_at)
            } else if let Some(pos) = st.monitors.iter().position(|m| m.index == index as u32) {
                vec![st.monitors.remove(pos)]
            } else {
                st.monitors.pop().into_iter().collect()
            }
        };

        for m in to_remove {
            let mut removed = false;
            for attempt in 1..=5 {
                match remove_virtual_display_guid(m.guid) {
                    Ok(()) => {
                        removed = true;
                        break;
                    }
                    Err(e) => {
                        // ERROR_NOT_FOUND (1168) means the monitor was already unplugged/cleaned up.
                        if e.to_string().contains("1168") {
                            log::debug!("SolunarVDD monitor idx={} already removed ({})", m.index, e);
                            removed = true;
                            break;
                        }
                        log::warn!(
                            "SolunarVDD remove monitor idx={} attempt {}/5 failed: {}",
                            m.index,
                            attempt,
                            e
                        );
                        if attempt < 5 {
                            std::thread::sleep(Duration::from_millis(150));
                        }
                    }
                }
            }
            if !removed {
                log::error!(
                    "SolunarVDD monitor idx={} failed to remove after 5 attempts; stopping watchdog so driver reclaims it",
                    m.index
                );
            }
        }
        if force_all || STATE.lock().unwrap().monitors.is_empty() {
            WATCHDOG_ACTIVE.store(false, Ordering::SeqCst);
        }
        Ok(())
    }

    pub fn plug_out_indices(indices: &[u32], force_all: bool, force_one: bool) -> ResultType<()> {
        for &idx in indices {
            plug_out_monitor(idx as i32, force_all, force_one)?;
        }
        Ok(())
    }

    pub fn reset_all() -> ResultType<()> {
        let _ = crate::privacy_mode::turn_off_privacy(0, None);
        let _ = plug_out_monitor(super::IDD_PLUG_OUT_ALL_INDEX, true, false);
        // Unconditionally stop watchdog pings on full reset so even any untracked
        // virtual monitor will be reclaimed by the driver's orphan watchdog.
        WATCHDOG_ACTIVE.store(false, Ordering::SeqCst);
        let mut st = STATE.lock().unwrap();
        st.last_headless_plug_in = None;
        st.last_gdi_self_heal = None;
        Ok(())
    }

    pub fn cleanup_stale_on_connect() {
        if crate::privacy_mode::is_in_privacy_mode() {
            return;
        }
        let tracked = STATE.lock().unwrap().monitors.len();
        let active = get_monitor_count();
        if tracked == 0 && active > 0 {
            log::info!(
                "Detected {} untracked SolunarVDD display(s) on connect; driver watchdog will reclaim if orphaned",
                active
            );
        }
    }

    #[inline]
    pub fn get_monitor_count() -> usize {
        windows::get_device_names(Some(super::SOLUNAR_VDD_DEVICE_STRING)).len()
    }

    #[inline]
    pub fn is_my_display(name: &str) -> bool {
        windows::get_device_names(Some(super::SOLUNAR_VDD_DEVICE_STRING))
            .iter()
            .any(|s| windows::is_device_name(s, name))
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        const fn ctl_code(device_type: u32, function: u32, method: u32, access: u32) -> u32 {
            (device_type << 16) | (access << 14) | (function << 2) | method
        }

        #[test]
        fn solunar_vdd_ioctl_struct_sizes_match_c_abi() {
            assert_eq!(std::mem::size_of::<Luid>(), 8);
            assert_eq!(std::mem::size_of::<VirtualDisplayAddParams>(), 56);
            assert_eq!(std::mem::size_of::<VirtualDisplayRemoveParams>(), 16);
            assert_eq!(std::mem::size_of::<VirtualDisplayAddOut>(), 12);
            assert_eq!(std::mem::size_of::<VirtualDisplaySetRenderAdapterParams>(), 8);
            assert_eq!(std::mem::size_of::<VirtualDisplayGetWatchdogOut>(), 8);
            assert_eq!(std::mem::size_of::<ProtocolVersion>(), 4);
        }

        #[test]
        fn solunar_vdd_ioctl_codes_match_c_header() {
            assert_eq!(IOCTL_ADD_VIRTUAL_DISPLAY, ctl_code(0x22, 0x800, 0, 0));
            assert_eq!(IOCTL_REMOVE_VIRTUAL_DISPLAY, ctl_code(0x22, 0x801, 0, 0));
            assert_eq!(IOCTL_SET_RENDER_ADAPTER, ctl_code(0x22, 0x802, 0, 0));
            assert_eq!(IOCTL_GET_WATCHDOG, ctl_code(0x22, 0x803, 0, 0));
            assert_eq!(IOCTL_DRIVER_PING, ctl_code(0x22, 0x888, 0, 0));
            assert_eq!(IOCTL_GET_PROTOCOL_VERSION, ctl_code(0x22, 0x8FF, 0, 0));
        }

        #[test]
        fn dxgi_adapter_scoring_prefers_discrete_and_skips_warp() {
            const GB: usize = 1024 * 1024 * 1024;
            const MB: usize = 1024 * 1024;
            assert_eq!(score_dxgi_adapter(0x1414, 0, 0, None), None);
            assert_eq!(score_dxgi_adapter(0x10DE, 8 * GB, 0x2, Some(false)), None);

            let nv_4090 = score_dxgi_adapter(0x10DE, 24 * GB, 0, Some(false)).unwrap();
            let nv_4060 = score_dxgi_adapter(0x10DE, 8 * GB, 0, Some(false)).unwrap();
            let amd_dgpu = score_dxgi_adapter(0x1002, 16 * GB, 0, Some(false)).unwrap();
            let intel_arc = score_dxgi_adapter(0x8086, 8 * GB, 0, Some(false)).unwrap();
            // Modern UMA iGPU with 4GB carved VRAM must still rank below discrete GPUs.
            let amd_uma_4gb = score_dxgi_adapter(0x1002, 4 * GB, 0, Some(true)).unwrap();
            let intel_uma_4gb = score_dxgi_adapter(0x8086, 4 * GB, 0, Some(true)).unwrap();
            let amd_igpu_fallback = score_dxgi_adapter(0x1002, 256 * MB, 0, None).unwrap();
            let intel_igpu_fallback = score_dxgi_adapter(0x8086, 128 * MB, 0, None).unwrap();

            assert!(nv_4090 > nv_4060);
            assert!(nv_4060 > amd_dgpu);
            assert!(amd_dgpu > intel_arc);
            assert!(intel_arc > amd_uma_4gb);
            assert!(amd_uma_4gb > intel_uma_4gb);
            assert!(intel_arc > amd_igpu_fallback);
            assert!(amd_igpu_fallback > intel_igpu_fallback);
        }

        #[test]
        fn indirect_and_virtual_output_technologies_classified_correctly() {
            assert!(windows::is_indirect_or_virtual_output_technology(16));
            assert!(windows::is_indirect_or_virtual_output_technology(17));
            for physical in [0u32, 5, 10, 11] {
                assert!(!windows::is_indirect_or_virtual_output_technology(physical));
            }
        }
    }
}

mod windows {
    use std::ptr::null_mut;
    use winapi::{
        shared::{
            devguid::GUID_DEVCLASS_DISPLAY,
            minwindef::{DWORD, FALSE},
            ntdef::ULONG,
        },
        um::{
            cfgmgr32::{CM_Get_DevNode_Status, CR_SUCCESS},
            cguid::GUID_NULL,
            setupapi::{
                SetupDiEnumDeviceInfo, SetupDiGetClassDevsW, SetupDiGetDeviceRegistryPropertyW,
                SP_DEVINFO_DATA,
            },
            wingdi::{
                DEVMODEW, DISPLAY_DEVICEW, DISPLAY_DEVICE_ACTIVE, DISPLAY_DEVICE_MIRRORING_DRIVER,
            },
            winnt::HANDLE,
            winuser::{EnumDisplayDevicesW, EnumDisplaySettingsExW, ENUM_CURRENT_SETTINGS},
        },
    };

    const DIGCF_PRESENT: DWORD = 0x00000002;
    const SPDRP_DEVICEDESC: DWORD = 0x00000000;
    const INVALID_HANDLE_VALUE: HANDLE = -1isize as HANDLE;

    #[inline]
    pub(super) fn is_device_name(device_name: &str, name: &str) -> bool {
        if name.len() == device_name.len() {
            name == device_name
        } else if name.len() > device_name.len() {
            false
        } else {
            &device_name[..name.len()] == name && device_name.as_bytes()[name.len() as usize] == 0
        }
    }

    pub(super) fn set_display_topology_extend() -> i32 {
        const SDC_TOPOLOGY_EXTEND: u32 = 0x0000_0004;
        const SDC_APPLY: u32 = 0x0000_0080;
        #[link(name = "user32")]
        extern "system" {
            fn SetDisplayConfig(
                num_path_array_elements: u32,
                path_array: *mut std::ffi::c_void,
                num_mode_info_array_elements: u32,
                mode_info_array: *mut std::ffi::c_void,
                flags: u32,
            ) -> i32;
        }
        // Note: SDC_TOPOLOGY_EXTEND (numPathArrayElements == 0) MUST NOT be combined with
        // SDC_ALLOW_CHANGES, or SetDisplayConfig fails with ERROR_INVALID_PARAMETER (87).
        unsafe { SetDisplayConfig(0, null_mut(), 0, null_mut(), SDC_TOPOLOGY_EXTEND | SDC_APPLY) }
    }

    /// Explicitly activates a newly arrived display target `(adapter_low, adapter_high, target_id)`
    /// in Windows CCD using `QDC_ALL_PATHS` + `SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES
    /// | SDC_APPLY | SDC_SAVE_TO_DATABASE` so first-time virtual displays extend in a single click.
    pub(super) fn activate_display_target(
        adapter_low: u32,
        adapter_high: i32,
        target_id: u32,
    ) -> i32 {
        const QDC_ALL_PATHS: u32 = 0x0000_0001;
        const DISPLAYCONFIG_PATH_ACTIVE: u32 = 0x0000_0001;
        const DISPLAYCONFIG_PATH_MODE_IDX_INVALID: u32 = 0xFFFF_FFFF;
        const SDC_APPLY: u32 = 0x0000_0080;
        const SDC_USE_SUPPLIED_DISPLAY_CONFIG: u32 = 0x0000_0020;
        const SDC_SAVE_TO_DATABASE: u32 = 0x0000_0200;
        const SDC_ALLOW_CHANGES: u32 = 0x0000_0400;
        const ERROR_INSUFFICIENT_BUFFER: i32 = 122;
        const ERROR_NOT_FOUND: i32 = 1168;

        #[repr(C)]
        #[derive(Clone, Copy, Default, PartialEq, Eq, Hash)]
        struct CcdLuid {
            low_part: u32,
            high_part: i32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdRational {
            numerator: u32,
            denominator: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdPathSourceInfo {
            adapter_id: CcdLuid,
            id: u32,
            mode_info_idx: u32,
            status_flags: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdPathTargetInfo {
            adapter_id: CcdLuid,
            id: u32,
            mode_info_idx: u32,
            output_technology: u32,
            rotation: u32,
            scaling: u32,
            refresh_rate: CcdRational,
            scan_line_ordering: u32,
            target_available: i32,
            status_flags: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdPathInfo {
            source_info: CcdPathSourceInfo,
            target_info: CcdPathTargetInfo,
            flags: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy)]
        struct CcdModeInfo {
            _raw: [u8; 64],
        }
        const _: () = assert!(std::mem::size_of::<CcdPathInfo>() == 72);
        const _: () = assert!(std::mem::size_of::<CcdModeInfo>() == 64);

        #[link(name = "user32")]
        extern "system" {
            fn GetDisplayConfigBufferSizes(
                flags: u32,
                num_path_array_elements: *mut u32,
                num_mode_info_array_elements: *mut u32,
            ) -> i32;
            fn QueryDisplayConfig(
                flags: u32,
                num_path_array_elements: *mut u32,
                path_array: *mut CcdPathInfo,
                num_mode_info_array_elements: *mut u32,
                mode_info_array: *mut CcdModeInfo,
                current_topology_id: *mut u32,
            ) -> i32;
            fn SetDisplayConfig(
                num_path_array_elements: u32,
                path_array: *mut CcdPathInfo,
                num_mode_info_array_elements: u32,
                mode_info_array: *mut CcdModeInfo,
                flags: u32,
            ) -> i32;
        }

        let target_luid = CcdLuid {
            low_part: adapter_low,
            high_part: adapter_high,
        };
        let mut paths: Vec<CcdPathInfo> = Vec::new();
        let mut modes: Vec<CcdModeInfo> = Vec::new();
        for _ in 0..3 {
            let mut num_paths = 0u32;
            let mut num_modes = 0u32;
            let rc = unsafe { GetDisplayConfigBufferSizes(QDC_ALL_PATHS, &mut num_paths, &mut num_modes) };
            if rc != 0 {
                return rc;
            }
            paths.resize(num_paths as usize, CcdPathInfo::default());
            modes.resize(num_modes as usize, CcdModeInfo { _raw: [0u8; 64] });
            let rc = unsafe {
                QueryDisplayConfig(
                    QDC_ALL_PATHS,
                    &mut num_paths,
                    paths.as_mut_ptr(),
                    &mut num_modes,
                    modes.as_mut_ptr(),
                    null_mut(),
                )
            };
            if rc == ERROR_INSUFFICIENT_BUFFER {
                continue;
            }
            if rc != 0 {
                return rc;
            }
            paths.truncate(num_paths as usize);
            break;
        }

        // Already active in CCD.
        if paths.iter().any(|p| {
            (p.flags & DISPLAYCONFIG_PATH_ACTIVE) != 0
                && p.target_info.adapter_id == target_luid
                && p.target_info.id == target_id
        }) {
            return 0;
        }

        let mut used_sources = std::collections::HashSet::new();
        let mut active_paths: Vec<CcdPathInfo> = Vec::new();
        for p in paths.iter() {
            if (p.flags & DISPLAYCONFIG_PATH_ACTIVE) != 0 {
                used_sources.insert((p.source_info.adapter_id, p.source_info.id));
                let mut keep = *p;
                keep.source_info.mode_info_idx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                keep.target_info.mode_info_idx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                active_paths.push(keep);
            }
        }

        let candidate = paths
            .iter()
            .find(|p| {
                p.target_info.adapter_id == target_luid
                    && p.target_info.id == target_id
                    && p.target_info.target_available != 0
                    && !used_sources.contains(&(p.source_info.adapter_id, p.source_info.id))
            })
            .or_else(|| {
                paths.iter().find(|p| {
                    p.target_info.adapter_id == target_luid
                        && p.target_info.id == target_id
                        && !used_sources.contains(&(p.source_info.adapter_id, p.source_info.id))
                })
            });

        let Some(cand) = candidate else {
            return ERROR_NOT_FOUND;
        };

        let mut new_path = *cand;
        new_path.flags |= DISPLAYCONFIG_PATH_ACTIVE;
        new_path.source_info.mode_info_idx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        new_path.target_info.mode_info_idx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        active_paths.push(new_path);

        unsafe {
            SetDisplayConfig(
                active_paths.len() as u32,
                active_paths.as_mut_ptr(),
                0,
                null_mut(),
                SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_ALLOW_CHANGES | SDC_SAVE_TO_DATABASE,
            )
        }
    }

    /// DISPLAYCONFIG_OUTPUT_TECHNOLOGY_INDIRECT_WIRED (16) and INDIRECT_VIRTUAL (17).
    #[inline]
    pub(super) fn is_indirect_or_virtual_output_technology(tech: u32) -> bool {
        matches!(tech, 16 | 17)
    }

    /// Returns `true` if Windows CCD reports at least one active non-IDD (physical) display path.
    /// Fails safe to `true` on API errors so physical hosts are never misclassified as headless.
    pub(super) fn has_any_physical_display() -> bool {
        const QDC_ONLY_ACTIVE_PATHS: u32 = 0x0000_0002;
        const ERROR_INSUFFICIENT_BUFFER: i32 = 122;

        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdLuid {
            low_part: u32,
            high_part: i32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdRational {
            numerator: u32,
            denominator: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdPathSourceInfo {
            adapter_id: CcdLuid,
            id: u32,
            mode_info_idx: u32,
            status_flags: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdPathTargetInfo {
            adapter_id: CcdLuid,
            id: u32,
            mode_info_idx: u32,
            output_technology: u32,
            rotation: u32,
            scaling: u32,
            refresh_rate: CcdRational,
            scan_line_ordering: u32,
            target_available: i32,
            status_flags: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy, Default)]
        struct CcdPathInfo {
            source_info: CcdPathSourceInfo,
            target_info: CcdPathTargetInfo,
            flags: u32,
        }
        #[repr(C)]
        #[derive(Clone, Copy)]
        struct CcdModeInfo {
            _raw: [u8; 64],
        }
        const _: () = assert!(std::mem::size_of::<CcdPathInfo>() == 72);
        const _: () = assert!(std::mem::size_of::<CcdModeInfo>() == 64);

        #[link(name = "user32")]
        extern "system" {
            fn GetDisplayConfigBufferSizes(
                flags: u32,
                num_path_array_elements: *mut u32,
                num_mode_info_array_elements: *mut u32,
            ) -> i32;
            fn QueryDisplayConfig(
                flags: u32,
                num_path_array_elements: *mut u32,
                path_array: *mut CcdPathInfo,
                num_mode_info_array_elements: *mut u32,
                mode_info_array: *mut CcdModeInfo,
                current_topology_id: *mut u32,
            ) -> i32;
        }

        let mut paths: Vec<CcdPathInfo> = Vec::new();
        let mut modes: Vec<CcdModeInfo> = Vec::new();
        for _ in 0..3 {
            let mut num_paths = 0u32;
            let mut num_modes = 0u32;
            let rc = unsafe {
                GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, &mut num_paths, &mut num_modes)
            };
            if rc != 0 {
                return true;
            }
            if num_paths == 0 {
                return false;
            }
            paths.resize(num_paths as usize, CcdPathInfo::default());
            modes.resize(num_modes as usize, CcdModeInfo { _raw: [0u8; 64] });
            let rc = unsafe {
                QueryDisplayConfig(
                    QDC_ONLY_ACTIVE_PATHS,
                    &mut num_paths,
                    paths.as_mut_ptr(),
                    &mut num_modes,
                    modes.as_mut_ptr(),
                    null_mut(),
                )
            };
            if rc == ERROR_INSUFFICIENT_BUFFER {
                continue;
            }
            if rc != 0 {
                return true;
            }
            paths.truncate(num_paths as usize);
            return paths
                .iter()
                .any(|p| !is_indirect_or_virtual_output_technology(p.target_info.output_technology));
        }
        true
    }

    pub(super) fn get_device_names(device_string: Option<&str>) -> Vec<String> {
        let mut device_names = Vec::new();
        let mut dd: DISPLAY_DEVICEW = unsafe { std::mem::zeroed() };
        dd.cb = std::mem::size_of::<DISPLAY_DEVICEW>() as DWORD;
        let mut i_dev_num = 0;
        loop {
            let result = unsafe { EnumDisplayDevicesW(null_mut(), i_dev_num, &mut dd, 0) };
            if result == 0 {
                break;
            }
            i_dev_num += 1;

            if 0 == (dd.StateFlags & DISPLAY_DEVICE_ACTIVE)
                || (dd.StateFlags & DISPLAY_DEVICE_MIRRORING_DRIVER) > 0
            {
                continue;
            }

            let mut dm: DEVMODEW = unsafe { std::mem::zeroed() };
            dm.dmSize = std::mem::size_of::<DEVMODEW>() as _;
            dm.dmDriverExtra = 0;
            let ok = unsafe {
                EnumDisplaySettingsExW(
                    dd.DeviceName.as_ptr(),
                    ENUM_CURRENT_SETTINGS,
                    &mut dm as _,
                    0,
                )
            };
            if ok == FALSE {
                continue;
            }
            if dm.dmPelsHeight == 0 || dm.dmPelsWidth == 0 {
                continue;
            }

            if let (Ok(device_name), Ok(ds)) = (
                String::from_utf16(&dd.DeviceName),
                String::from_utf16(&dd.DeviceString),
            ) {
                if let Some(s) = device_string {
                    if ds.len() >= s.len() && &ds[..s.len()] == s {
                        device_names.push(device_name);
                    }
                } else {
                    device_names.push(device_name);
                }
            }
        }
        device_names
    }

    pub(super) fn get_display_drivers() -> Vec<(String, u32)> {
        let mut display_drivers: Vec<(String, u32)> = Vec::new();

        let device_info_set = unsafe {
            SetupDiGetClassDevsW(
                &GUID_DEVCLASS_DISPLAY,
                null_mut(),
                null_mut(),
                DIGCF_PRESENT,
            )
        };

        if device_info_set == INVALID_HANDLE_VALUE {
            println!(
                "Failed to get device information set. Error: {}",
                std::io::Error::last_os_error()
            );
            return display_drivers;
        }

        let mut device_info_data = SP_DEVINFO_DATA {
            cbSize: std::mem::size_of::<SP_DEVINFO_DATA>() as u32,
            ClassGuid: GUID_NULL,
            DevInst: 0,
            Reserved: 0,
        };

        let mut device_index = 0;
        loop {
            let result = unsafe {
                SetupDiEnumDeviceInfo(device_info_set, device_index, &mut device_info_data)
            };
            if result == 0 {
                break;
            }

            let mut data_type: DWORD = 0;
            let mut required_size: DWORD = 0;

            // Get the required buffer size for the driver description
            let mut buffer;
            unsafe {
                SetupDiGetDeviceRegistryPropertyW(
                    device_info_set,
                    &mut device_info_data,
                    SPDRP_DEVICEDESC,
                    &mut data_type,
                    null_mut(),
                    0,
                    &mut required_size,
                );

                buffer = vec![0; required_size as usize / 2];
                SetupDiGetDeviceRegistryPropertyW(
                    device_info_set,
                    &mut device_info_data,
                    SPDRP_DEVICEDESC,
                    &mut data_type,
                    buffer.as_mut_ptr() as *mut u8,
                    required_size,
                    null_mut(),
                );
            }

            let Ok(driver_description) = String::from_utf16(&buffer) else {
                println!("Failed to convert driver description to string");
                device_index += 1;
                continue;
            };

            let mut status: ULONG = 0;
            let mut problem_number: ULONG = 0;
            // Get the device status and problem number
            let config_ret = unsafe {
                CM_Get_DevNode_Status(
                    &mut status,
                    &mut problem_number,
                    device_info_data.DevInst,
                    0,
                )
            };
            if config_ret != CR_SUCCESS {
                println!(
                    "Failed to get device status. Error: {}",
                    std::io::Error::last_os_error()
                );
                device_index += 1;
                continue;
            }
            display_drivers.push((driver_description, problem_number));
            device_index += 1;
        }

        display_drivers
    }
}
